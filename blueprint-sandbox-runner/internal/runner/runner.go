// Package runner is the sandbox runner's logic, step by step (design 3.4). Run returns nil (exit 0), a
// *reason.Error (the pod is annotated with the token, exit 1) or any other error (exit 2, no reason).
package runner

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/redact"
	"log/slog"
	"sort"
	"time"

	"helm.sh/helm/v3/pkg/chartutil"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/contract"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/chart"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/classify"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/config"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/descriptor"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/helmx"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/images"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/pull"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/ready"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/reason"
)

const (
	// CollectorRelease is the Helm release (and, through fullnameOverride, the Deployment and Service) of the
	// per-run collector. The gateway's NetworkPolicy selects its pods by this release name.
	CollectorRelease = "sandbox-collector"

	// PollInterval paces the readiness polls.
	PollInterval = 5 * time.Second
	// HoldTick is how often the hold re-checks readiness.
	HoldTick = 10 * time.Second
	// UnreadyFailAfter is how long a workload may stay unready, continuously, while the run holds.
	UnreadyFailAfter = 60 * time.Second
)

// Clock is time, replaceable in tests.
type Clock interface {
	Now() time.Time
	Sleep(ctx context.Context, d time.Duration) error
}

// The phases a run records on its own pod (see Phaser). Closed set: the platform's reason guard admits no other value.
const (
	PhaseInstalling = "installing" // from the start: pull and verify, render, the collector, the blueprint, until ready
	PhaseTesting    = "testing"    // the blueprint is ready and the run holds to the deadline, watching health and telemetry
)

// Phaser records the phase the run is in and when it began, so that the platform can show where a run is. Display only:
// the verdict never reads it, and a failure to record it is logged and never fails the run.
type Phaser interface {
	SetPhase(ctx context.Context, phase string, at time.Time) error
}

// Cluster is what the runner reads from the API server before it writes anything.
type Cluster interface {
	Capabilities(ctx context.Context) (*chartutil.Capabilities, error)
	Scoper(ctx context.Context) (classify.Scoper, error)
	Render() chart.Renderer
}

// Ready checks release objects. ready.Checker implements it.
type Ready interface {
	Check(ctx context.Context, refs []ready.Ref) ([]ready.Status, error)
	ImageIDs(ctx context.Context) ([]string, error)
}

// The run's own copy of the typed values (see Config.TypedValues), and the annotation the runner sets on its own pod with
// the sha256 of the chart's own sandbox-values.yaml (the literal "absent" when the chart has none). The platform
// records it beside the hash of the typed values; the runner, the only party that opened the chart, is its only source.
const (
	TypedValuesConfigMap    = "sandbox-typed-values"
	TypedValuesKey          = "values.yaml"
	ChartFileHashAnnotation = "krateo.io/sandbox-values-chart-sha256"
)

// TypedReader reads the run's copy of the typed values from the run namespace. found is false when the ConfigMap or
// its key does not exist.
type TypedReader interface {
	Typed(ctx context.Context, namespace string) (data []byte, found bool, err error)
}

// Annotator sets one annotation on the runner's own pod. Best effort: see Env.annotate.
type Annotator interface {
	SetAnnotation(ctx context.Context, key, value string) error
}

// Env is everything Run touches.
type Env struct {
	Cfg        config.Config
	Puller     pull.Puller
	Cluster    Cluster
	Installer  helmx.Installer
	Ready      Ready
	Descriptor descriptor.Writer
	// Contract lists the blueprint's own descriptor ConfigMaps in the run namespace. Used only when Cfg.ContractVersion is v2.
	Contract descriptor.Lister
	Probe    images.Prober
	Clock    Clock
	Log      *slog.Logger
	// Secrets is the set the logger redacts through: the typed values are registered in it as soon as the copy is read.
	Secrets *redact.Set
	// Phase is optional: nil records nothing.
	Phase Phaser
	// Typed reads the run's copy of the typed values. Used only when Cfg.TypedValues is set.
	Typed TypedReader
	// Annotate is optional: nil records nothing.
	Annotate Annotator
}

// annotate records a fact on the runner's own pod. Best effort, like the phase: a failure is logged, never fails the run.
func (e *Env) annotate(ctx context.Context, key, value string) {
	if e.Annotate == nil {
		return
	}
	if err := e.Annotate.SetAnnotation(ctx, key, value); err != nil {
		e.Log.Warn("could not record an annotation on the pod", "annotation", key, "error", err.Error())
	}
}

// typedValues reads the run's copy ONCE, at the start, and returns its bytes. The run works on these bytes: a later change to
// the source cannot reach a running test. nil when the run was not stamped as having typed values. A stamped run whose
// copy is absent or holds no values is preflight:sandbox-values:typed-missing, never a silent run without them.
func (e *Env) typedValues(ctx context.Context) ([]byte, error) {
	if !e.Cfg.TypedValues {
		return nil, nil
	}
	if e.Typed == nil {
		return nil, reason.Values(reason.ValuesTypedMissing, errors.New("no reader for the copy"))
	}
	data, found, err := e.Typed.Typed(ctx, e.Cfg.RunNamespace)
	if err != nil {
		return nil, fmt.Errorf("read the typed values copy: %w", err)
	}
	if !found {
		return nil, reason.Values(reason.ValuesTypedMissing, errors.New("the copy does not exist"))
	}
	m, perr := chart.ParseTyped(data)
	if e.Secrets != nil {
		e.Secrets.Add(data, m) // before anything can fail on them: the logger now hides every one of them
	}
	if perr == nil && len(m) == 0 {
		return nil, reason.Values(reason.ValuesTypedMissing, errors.New("the copy holds no values"))
	}
	return data, nil // a copy that does not parse is refused by chart.UserValuesTyped with its own reason
}

// setPhase records a phase change. Best effort by design: see Phaser.
func (e *Env) setPhase(ctx context.Context, phase string) {
	if e.Phase == nil {
		return
	}
	if err := e.Phase.SetPhase(ctx, phase, e.Clock.Now()); err != nil {
		e.Log.Warn("could not record the phase on the pod (display only)", "phase", phase, "error", err.Error())
	}
}

// Run executes steps 1 to 7.
func Run(ctx context.Context, e *Env) error {
	cfg := e.Cfg
	started := e.Clock.Now()
	e.setPhase(ctx, PhaseInstalling)

	caps, err := e.Cluster.Capabilities(ctx)
	if err != nil {
		return fmt.Errorf("capabilities: %w", err)
	}
	scoper, err := e.Cluster.Scoper(ctx)
	if err != nil {
		return fmt.Errorf("discovery: %w", err)
	}

	// Steps 1 and 2: the blueprint, by digest, identity, values, render, classification. No cluster write.
	bp, err := e.prepare(ctx, prepareArgs{
		url: cfg.ChartURL, version: cfg.ChartVersion, digest: cfg.ChartDigest,
		release: cfg.Blueprint, sandboxValues: true,
	}, caps, scoper)
	if err != nil {
		return err
	}
	probes := e.Probe(ctx, images.Collect(bp.manifests))
	for _, p := range probes {
		if p.Error != "" {
			e.Log.Warn("image not resolved anonymously (advisory)", "image", p.Ref, "error", p.Error)
		}
	}

	// Step 3: the per-run collector, installed first so the adapter's endpoint exists when it starts.
	if err := e.installCollector(ctx, caps, scoper); err != nil {
		return err
	}

	// Step 4: the blueprint.
	installed, err := e.installBlueprint(ctx, bp)
	if err != nil {
		return err
	}

	// Step 5: the descriptor.
	readyAt := e.Clock.Now()
	if err := e.writeDescriptor(ctx, bp, probes, installed, started, readyAt); err != nil {
		return err
	}

	// Step 6: hold to the deadline plus the settle, failing on a workload that stays unready.
	// Step 7 is the return.
	e.setPhase(ctx, PhaseTesting)
	return e.hold(ctx, bp.refs)
}

type prepareArgs struct {
	url, version, digest, release string
	// sandboxValues: read the chart's sandbox-values.yaml (the blueprint). The collector's values are the platform's.
	sandboxValues bool
	values        map[string]any
}

type prepared struct {
	pull                  *pull.Result
	archive               []byte
	values                *chart.Values
	manifests             []chart.Manifest
	cls                   classify.Result
	refs                  []ready.Ref
	sandboxFile           bool
	url, version, release string
}

// prepare is steps 1 and 2 for one chart: pull and verify, identity, values, render, classify.
func (e *Env) prepare(ctx context.Context, a prepareArgs, caps *chartutil.Capabilities, scoper classify.Scoper) (*prepared, error) {
	cfg := e.Cfg
	pctx, cancel := context.WithTimeout(ctx, cfg.PullTimeout)
	res, err := e.Puller.Pull(pctx, a.url, a.version, a.digest)
	cancel()
	if err != nil {
		return nil, err
	}
	e.Log.Info("pulled", "chart", a.url, "version", a.version, "manifest", res.ManifestDigest, "layer", res.LayerDigest, "archive", res.ArchiveDigest, "tag", res.TagResolvedTo)

	c, err := chart.Load(res.Archive)
	if err != nil {
		return nil, err
	}
	if err := chart.CheckIdentity(c, a.url, a.version); err != nil {
		return nil, err
	}
	user := a.values
	hasSandboxFile := false
	var typed []byte
	if a.sandboxValues {
		if typed, err = e.typedValues(ctx); err != nil {
			return nil, err
		}
		e.annotate(ctx, ChartFileHashAnnotation, chart.SandboxFileSha256(c))
		for _, f := range c.Files {
			if f.Name == chart.SandboxValuesFile {
				hasSandboxFile = true
			}
		}
		if user, err = chart.UserValuesTyped(c, cfg.RunID, typed); err != nil {
			return nil, err
		}
	}
	vals, err := chart.BuildValues(c, user, a.release, cfg.RunNamespace, caps)
	if err != nil {
		var re *reason.Error
		if len(typed) > 0 && errors.As(err, &re) && re.Token == contract.SandboxValuesRule.ReasonPrefix+reason.ValuesSchema {
			return nil, reason.Values(reason.ValuesTypedSchema, re.Cause) // the merged values fail the schema and typed values were present
		}
		return nil, err
	}
	ms, err := chart.Render(c, vals.Render, caps, e.Cluster.Render())
	if err != nil {
		return nil, reason.Helm(fmt.Errorf("render: %w", err))
	}
	cls := classify.Classify(ms, cfg.RunNamespace, scoper)
	if cls.Refusal != nil {
		return nil, cls.Refusal
	}
	if len(cls.UnknownKinds) > 0 {
		e.Log.Warn("kinds the cluster does not serve (the server dry run reports them)", "kinds", cls.UnknownKinds)
	}
	p := &prepared{pull: res, archive: res.Archive, values: vals, manifests: ms, cls: cls, sandboxFile: hasSandboxFile,
		url: a.url, version: a.version, release: a.release}
	for _, o := range cls.Objects {
		if o.Hook || o.CRD {
			continue
		}
		p.refs = append(p.refs, ready.Ref{APIVersion: o.APIVersion, Kind: o.Kind, Name: o.Name})
	}
	return p, nil
}

// installCollector is step 3.
func (e *Env) installCollector(ctx context.Context, caps *chartutil.Capabilities, scoper classify.Scoper) error {
	cfg := e.Cfg
	col, err := e.prepare(ctx, prepareArgs{
		url: cfg.CollectorChart, version: cfg.CollectorVersion, digest: cfg.CollectorDigest,
		release: CollectorRelease, values: CollectorValues(cfg),
	}, caps, scoper)
	if err != nil {
		return err
	}
	cctx, cancel := context.WithTimeout(ctx, cfg.CollectorTimeout)
	defer cancel()
	c, err := chart.Load(col.archive)
	if err != nil {
		return err
	}
	if err := e.Installer.Install(cctx, helmx.InstallRequest{
		Chart: c, Release: CollectorRelease, Namespace: cfg.RunNamespace, Values: col.values.User, Timeout: cfg.CollectorTimeout,
	}); err != nil {
		return reason.Helm(fmt.Errorf("install %s: %w", CollectorRelease, err))
	}
	ref := ready.Ref{APIVersion: "apps/v1", Kind: "Deployment", Name: CollectorRelease}
	if _, err := e.waitReady(cctx, []ready.Ref{ref}); err != nil {
		var re *reason.Error
		if errors.As(err, &re) {
			return reason.NotReady("deployment", CollectorRelease)
		}
		return err
	}
	e.Log.Info("collector ready", "release", CollectorRelease)
	return nil
}

// CollectorValues are the platform's values for the per-run collector: forward only, no cluster-scoped object, no
// Secret read. The two presets and the ClusterRole are switched off explicitly, and extraEnvs is emptied (its
// defaults read Secret otel-clickhouse-credentials), whatever the pinned chart's own guards do.
func CollectorValues(cfg config.Config) map[string]any {
	off := map[string]any{"enabled": false}
	return map[string]any{
		"opentelemetry-collector": map[string]any{
			"mode":              "deployment",
			"priorityClassName": "",
			// From collector 0.1.56 the chart refuses to render in deployment mode without tolerations.
			"tolerations":      []any{},
			"fullnameOverride": CollectorRelease,
			"presets": map[string]any{
				"logsCollection":       off,
				"hostMetrics":          off,
				"kubeletMetrics":       off,
				"kubernetesAttributes": off,
			},
			"clusterRole": map[string]any{"create": false},
			"extraEnvs":   []any{},
			"config": map[string]any{
				"krateoGateway": map[string]any{
					"endpoint":    cfg.GatewayEndpoint,
					"runId":       cfg.RunID,
					"forwardOnly": true,
				},
			},
		},
	}
}

// installBlueprint is step 4: the server dry run, the install, then readiness.
func (e *Env) installBlueprint(ctx context.Context, bp *prepared) (*installed, error) {
	cfg := e.Cfg
	ictx, cancel := context.WithTimeout(ctx, cfg.InstallTimeout)
	defer cancel()
	c, err := chart.Load(bp.archive)
	if err != nil {
		return nil, err
	}
	req := helmx.InstallRequest{Chart: c, Release: cfg.Blueprint, Namespace: cfg.RunNamespace, Values: bp.values.User, Timeout: cfg.InstallTimeout}
	if err := e.Installer.DryRun(ictx, req); err != nil {
		return nil, e.installFailure(fmt.Errorf("server dry run: %w", err))
	}
	if c, err = chart.Load(bp.archive); err != nil { // the dry run processed the chart's dependencies in place
		return nil, err
	}
	req.Chart = c
	if err := e.Installer.Install(ictx, req); err != nil {
		return nil, e.installFailure(fmt.Errorf("install: %w", err))
	}
	if err := e.checkContract(ictx); err != nil {
		return nil, err
	}
	statuses, err := e.waitReady(ictx, bp.refs)
	if err != nil {
		return nil, err
	}
	out := &installed{unwaited: unwaited(statuses)}
	now := e.Clock.Now()
	for _, s := range statuses {
		if s.Unwaited {
			continue
		}
		switch s.Ref.Kind {
		case "Deployment", "StatefulSet", "DaemonSet", "Job", "Pod":
			out.workloads = append(out.workloads, descriptor.Workload{Kind: s.Ref.Kind, Name: s.Ref.Name, ReadyAt: now})
		}
	}
	return out, nil
}

// installFailure is the reason of a refused install: install:contract:<id> when the run is under the contract check and the
// sandbox policy of the blueprint-contract chart refused the descriptor, install:helm-failed otherwise.
func (e *Env) installFailure(err error) *reason.Error {
	if e.Cfg.ContractVersion != "" {
		if r := reason.ContractDenial(err); r != nil {
			return r
		}
	}
	return reason.Helm(err)
}

// checkContract asserts, for a run under the contract check, that the installed chart rendered its descriptor: exactly
// one ConfigMap labelled krateo.io/blueprint-descriptor=true in the run namespace, and that the one named
// <release>-blueprint-descriptor (the release is the blueprint's name). More than one labelled ConfigMap is
// install:contract:descriptor-count, none by that name is install:contract:descriptor-missing. A chart that renders a
// descriptor the sandbox policy refuses never gets here: the install itself fails (installFailure).
func (e *Env) checkContract(ctx context.Context) error {
	if e.Cfg.ContractVersion == "" {
		return nil
	}
	if e.Contract == nil {
		return errors.New("contract check requested and no descriptor lister configured")
	}
	names, err := e.Contract.Descriptors(ctx, e.Cfg.RunNamespace)
	if err != nil {
		return err
	}
	want := descriptor.ExpectedName(e.Cfg.Blueprint)
	found := false
	for _, n := range names {
		if n == want {
			found = true
		}
	}
	switch {
	case len(names) > 1:
		return reason.New(reason.ContractDescriptorCount, fmt.Errorf("%d descriptor ConfigMaps in %s: %v", len(names), e.Cfg.RunNamespace, names))
	case !found:
		return reason.New(reason.ContractDescriptorMissing, fmt.Errorf("no ConfigMap %s labelled %s=true in %s (found %v)", want, descriptor.ContractLabel, e.Cfg.RunNamespace, names))
	}
	e.Log.Info("contract descriptor found", "configmap", want)
	return nil
}

type installed struct {
	workloads []descriptor.Workload
	unwaited  []string
}

// waitReady polls until every ref is ready, or fails with the first one that is not: at once for a fatal one, and
// at the context's deadline for the first unready one in sorted order.
func (e *Env) waitReady(ctx context.Context, refs []ready.Ref) ([]ready.Status, error) {
	var last *ready.Status
	for {
		st, err := e.Ready.Check(ctx, refs)
		switch {
		case err != nil && ctx.Err() == nil:
			return nil, fmt.Errorf("readiness: %w", err)
		case err == nil:
			var unready *ready.Status
			for i := range st {
				if st[i].Ready {
					continue
				}
				if st[i].Fatal {
					return nil, notReady(st[i])
				}
				if unready == nil {
					unready = &st[i]
				}
			}
			if unready == nil {
				return st, nil
			}
			last = unready
		}
		if serr := e.Clock.Sleep(ctx, PollInterval); serr != nil {
			if !errors.Is(context.Cause(ctx), context.DeadlineExceeded) {
				return nil, serr // the run was cancelled, which says nothing about the workload
			}
			if last == nil && len(refs) > 0 {
				last = &ready.Status{Ref: refs[0], Why: "no status before the timeout"}
			}
			if last == nil {
				return nil, serr
			}
			return nil, notReady(*last)
		}
	}
}

func notReady(s ready.Status) *reason.Error {
	r := reason.NotReady(s.Ref.Kind, s.Ref.Name)
	r.Cause = errors.New(s.Why)
	return r
}

func unwaited(st []ready.Status) []string {
	var out []string
	for _, s := range st {
		if s.Unwaited {
			out = append(out, s.Ref.Key())
		}
	}
	sort.Strings(out)
	return out
}

// hold is step 6: sleep in ticks until the deadline plus the settle, re-checking readiness every tick. A workload
// unready for over UnreadyFailAfter, continuously, fails the run: a blueprint that installs and then crash-loops
// fails on its own readiness. The telemetry check still covers health that readiness cannot see.
func (e *Env) hold(ctx context.Context, refs []ready.Ref) error {
	until := e.Cfg.Deadline.Add(e.Cfg.Settle)
	since := map[string]time.Time{}
	for e.Clock.Now().Before(until) {
		st, err := e.Ready.Check(ctx, refs)
		switch {
		case err != nil && ctx.Err() != nil:
			return ctx.Err()
		case err != nil:
			e.Log.Warn("readiness check failed while holding (will retry)", "error", err.Error())
		default:
			now := e.Clock.Now()
			for _, s := range st {
				k := s.Ref.Key()
				if s.Ready {
					delete(since, k)
					continue
				}
				if s.Fatal {
					return notReady(s)
				}
				if _, ok := since[k]; !ok {
					since[k] = now
				}
				if now.Sub(since[k]) > UnreadyFailAfter {
					return notReady(s)
				}
			}
		}
		wait := until.Sub(e.Clock.Now())
		if wait > HoldTick {
			wait = HoldTick
		}
		if wait <= 0 {
			break
		}
		if err := e.Clock.Sleep(ctx, wait); err != nil {
			return err
		}
	}
	return nil
}

// writeDescriptor is step 5.
func (e *Env) writeDescriptor(ctx context.Context, bp *prepared, probes []images.Probe, in *installed, started, readyAt time.Time) error {
	cfg := e.Cfg
	d := descriptor.Descriptor{
		Schema: descriptor.Schema, RunID: cfg.RunID, Blueprint: cfg.Blueprint,
		Chart: descriptor.Chart{URL: cfg.ChartURL, Version: cfg.ChartVersion, Digest: cfg.ChartDigest, Shape: config.Shape(cfg.ChartURL), ArchiveDigest: bp.pull.ArchiveDigest,
			PulledManifestDigest: bp.pull.ManifestDigest, LayerDigest: bp.pull.LayerDigest, TagResolvedTo: bp.pull.TagResolvedTo},
		Collector: descriptor.Collector{Chart: cfg.CollectorChart, Version: cfg.CollectorVersion, Digest: cfg.CollectorDigest},
		Values:    descriptor.Values{SandboxValuesPresent: bp.sandboxFile, MergedSha256: bp.values.Sha256},
		Metering:  cfg.Metering, Declared: cfg.Declared,
		Unwaited: in.unwaited, Workloads: in.workloads, Images: descriptor.FromProbes(probes),
		UnknownKinds: bp.cls.UnknownKinds, StartedAt: started.UTC(), ReadyAt: readyAt.UTC(),
	}
	if d.Unwaited == nil {
		d.Unwaited = []string{}
	}
	if d.Workloads == nil {
		d.Workloads = []descriptor.Workload{}
	}
	d.Objects = []descriptor.Object{}
	for _, o := range bp.cls.Objects {
		d.Objects = append(d.Objects, descriptor.Object{Kind: o.Kind, Name: o.Name, Namespace: o.Namespace, Hook: o.Hook})
	}
	ids, err := e.Ready.ImageIDs(ctx)
	if err != nil {
		e.Log.Warn("could not list running image ids", "error", err.Error())
	}
	if ids == nil {
		ids = []string{}
	}
	full := descriptor.Full{Descriptor: d, RunningImageIDs: ids}
	// The log line first: it survives a failed write.
	if b, err := json.Marshal(full); err == nil {
		e.Log.Info("DESCRIPTOR " + string(b))
	}
	if err := e.Descriptor.Write(ctx, cfg.RunNamespace, full); err != nil {
		return err
	}
	return nil
}
