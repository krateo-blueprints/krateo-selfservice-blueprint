package runner

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	helmchart "helm.sh/helm/v3/pkg/chart"
	"helm.sh/helm/v3/pkg/chartutil"
	"helm.sh/helm/v3/pkg/engine"
	"k8s.io/apimachinery/pkg/runtime/schema"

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
	runNS     = "bp-sbx-r0123456789ab"
	bpURL     = "oci://registry.test/charts/web"
	colURL    = "oci://registry.test/platform/otel-collector-daemonset"
	bpDigest  = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	colDigest = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
)

var t0 = time.Date(2026, 12, 5, 10, 0, 0, 0, time.UTC)

// ---- test doubles ----

type fakeClock struct {
	mu  sync.Mutex
	now time.Time
}

func (c *fakeClock) Now() time.Time { c.mu.Lock(); defer c.mu.Unlock(); return c.now }

// Sleep advances virtual time by d and really waits 1 ms, so a context with a real (tiny) timeout can expire.
func (c *fakeClock) Sleep(ctx context.Context, d time.Duration) error {
	select {
	case <-ctx.Done():
		return context.Cause(ctx)
	case <-time.After(time.Millisecond):
	}
	c.mu.Lock()
	c.now = c.now.Add(d)
	c.mu.Unlock()
	return nil
}

type fakePuller struct {
	charts map[string][]byte // url -> archive
	errs   map[string]error
	calls  []string
}

func (p *fakePuller) Pull(_ context.Context, url, version, digest string) (*pull.Result, error) {
	p.calls = append(p.calls, url+"@"+digest)
	if err := p.errs[url]; err != nil {
		return nil, err
	}
	a, ok := p.charts[url]
	if !ok {
		return nil, reason.NotFound(nil)
	}
	return &pull.Result{Archive: a, ManifestDigest: digest, LayerDigest: pull.Sum(a), TagResolvedTo: digest}, nil
}

type fakeCluster struct {
	capsErr, scopeErr error
}

func (f fakeCluster) Capabilities(context.Context) (*chartutil.Capabilities, error) {
	return chartutil.DefaultCapabilities, f.capsErr
}

var scopes = map[string]bool{"/v1/ConfigMap": true, "/v1/Service": true, "/v1/Namespace": false, "apps/v1/Deployment": true,
	"batch/v1/Job": true, "rbac.authorization.k8s.io/v1/ClusterRole": false, "rbac.authorization.k8s.io/v1/ClusterRoleBinding": false,
	"networking.k8s.io/v1/NetworkPolicy": true, "/v1/ServiceAccount": true}

type mapScoper map[string]bool

func (m mapScoper) Scope(gvk schema.GroupVersionKind) (bool, bool) {
	n, ok := m[gvk.Group+"/"+gvk.Version+"/"+gvk.Kind]
	return ok, n
}

func (f fakeCluster) Scoper(context.Context) (classify.Scoper, error) {
	return mapScoper(scopes), f.scopeErr
}

func (fakeCluster) Render() chart.Renderer {
	return func(c *helmchart.Chart, v chartutil.Values) (map[string]string, error) {
		return engine.Engine{}.Render(c, v)
	}
}

type installCall struct {
	op      string // dry-run | install
	release string
	ns      string
	values  map[string]any
}

type fakeInstaller struct {
	calls      []installCall
	dryErr     map[string]error
	installErr map[string]error
	order      *[]string
}

func (f *fakeInstaller) rec(op string, r helmx.InstallRequest) {
	f.calls = append(f.calls, installCall{op, r.Release, r.Namespace, r.Values})
	if f.order != nil {
		*f.order = append(*f.order, op+":"+r.Release)
	}
}
func (f *fakeInstaller) DryRun(_ context.Context, r helmx.InstallRequest) error {
	f.rec("dry-run", r)
	return f.dryErr[r.Release]
}
func (f *fakeInstaller) Install(_ context.Context, r helmx.InstallRequest) error {
	f.rec("install", r)
	return f.installErr[r.Release]
}
func (f *fakeInstaller) installed() []string {
	var out []string
	for _, c := range f.calls {
		if c.op == "install" {
			out = append(out, c.release)
		}
	}
	return out
}

type fakeReady struct {
	// script returns the statuses for a check; calls counts checks of that set of refs so far.
	script func(refs []ready.Ref, call int) []ready.Status
	calls  map[string]int
	ids    []string
	err    func(call int) error
	total  int
	order  *[]string
}

func (f *fakeReady) Check(_ context.Context, refs []ready.Ref) ([]ready.Status, error) {
	f.total++
	if f.err != nil {
		if err := f.err(f.total); err != nil {
			return nil, err
		}
	}
	if f.calls == nil {
		f.calls = map[string]int{}
	}
	k := refs[0].Key()
	f.calls[k]++
	if f.order != nil && f.calls[k] == 1 {
		*f.order = append(*f.order, "ready:"+k)
	}
	if f.script != nil {
		return f.script(refs, f.calls[k]), nil
	}
	return allReady(refs), nil
}
func (f *fakeReady) ImageIDs(context.Context) ([]string, error) { return f.ids, nil }

func allReady(refs []ready.Ref) []ready.Status {
	var out []ready.Status
	for _, r := range refs {
		out = append(out, ready.Status{Ref: r, Ready: true})
	}
	return out
}

type fakeDescriptor struct {
	got   []descriptor.Full
	err   error
	order *[]string
}

func (f *fakeDescriptor) Write(_ context.Context, ns string, d descriptor.Full) error {
	if f.order != nil {
		*f.order = append(*f.order, "descriptor")
	}
	f.got = append(f.got, d)
	return f.err
}

// ---- chart builders ----

type chartSpec struct {
	name, version string
	templates     map[string]string
	values        string
	schema        string
	sandboxValues string
	hasSandbox    bool
	crd           string
	typ           string
}

func build(t *testing.T, s chartSpec) []byte {
	t.Helper()
	if s.typ == "" {
		s.typ = "application"
	}
	c := &helmchart.Chart{
		Metadata: &helmchart.Metadata{APIVersion: "v2", Name: s.name, Version: s.version, Type: s.typ},
	}
	if s.values != "" {
		v, err := chartutil.ReadValues([]byte(s.values))
		require.NoError(t, err)
		c.Values = v
		c.Raw = append(c.Raw, &helmchart.File{Name: "values.yaml", Data: []byte(s.values)}) // Save writes Raw, not Values
	}
	for n, d := range s.templates {
		c.Templates = append(c.Templates, &helmchart.File{Name: "templates/" + n, Data: []byte(d)})
	}
	if s.schema != "" {
		c.Schema = []byte(s.schema)
	}
	if s.hasSandbox {
		c.Files = append(c.Files, &helmchart.File{Name: "sandbox-values.yaml", Data: []byte(s.sandboxValues)})
	}
	if s.crd != "" {
		c.Files = append(c.Files, &helmchart.File{Name: "crds/foo.yaml", Data: []byte(s.crd)})
	}
	dir := t.TempDir()
	p, err := chartutil.Save(c, dir)
	require.NoError(t, err)
	b, err := os.ReadFile(filepath.Clean(p))
	require.NoError(t, err)
	return b
}

const deployTpl = `apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
spec:
  replicas: 1
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      containers: [{name: web, image: "nginx:1.27"}]
`

func okBlueprint(t *testing.T) []byte {
	return build(t, chartSpec{name: "web", version: "1.4.2", templates: map[string]string{"deploy.yaml": deployTpl,
		"cm.yaml": "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cfg\ndata:\n  run: {{ .Values.global.compositionId | quote }}\n"}})
}

func okCollector(t *testing.T) []byte {
	return build(t, chartSpec{name: "otel-collector-daemonset", version: "0.1.48", templates: map[string]string{"deploy.yaml": strings.ReplaceAll(deployTpl, "name: web", "name: sandbox-collector")}})
}

// ---- harness ----

type harness struct {
	t       *testing.T
	env     *Env
	puller  *fakePuller
	inst    *fakeInstaller
	rdy     *fakeReady
	desc    *fakeDescriptor
	clock   *fakeClock
	order   []string
	cluster fakeCluster
}

func newHarness(t *testing.T, bp []byte) *harness {
	h := &harness{t: t}
	h.puller = &fakePuller{charts: map[string][]byte{bpURL: bp, colURL: okCollector(t)}, errs: map[string]error{}}
	h.inst = &fakeInstaller{dryErr: map[string]error{}, installErr: map[string]error{}, order: &h.order}
	h.rdy = &fakeReady{order: &h.order, ids: []string{"docker.io/library/nginx@sha256:1"}}
	h.desc = &fakeDescriptor{order: &h.order}
	deadline := t0.Add(15 * time.Minute)
	h.clock = &fakeClock{now: t0}
	cfg := config.Config{
		RunID: "r0123456789ab", RunNamespace: runNS, Blueprint: "web",
		ChartURL: bpURL, ChartVersion: "1.4.2", ChartDigest: bpDigest,
		Pod: "sandbox-runner-r0123456789ab-x7k2p", PodNamespace: "krateo-sandbox",
		CollectorChart: colURL, CollectorVersion: "0.1.48", CollectorDigest: colDigest,
		GatewayEndpoint: "krateo-otel-gateway.krateo-system.svc:4317",
		Deadline:        deadline, Settle: 2 * time.Minute,
		InstallTimeout: 80 * time.Millisecond, CollectorTimeout: 80 * time.Millisecond, PullTimeout: time.Second,
	}
	h.env = &Env{Cfg: cfg, Puller: h.puller, Installer: h.inst, Ready: h.rdy, Descriptor: h.desc, Clock: h.clock,
		Log: slog.New(slog.NewTextHandler(io.Discard, nil)),
		Probe: func(_ context.Context, refs []string) []images.Probe {
			var out []images.Probe
			for _, r := range refs {
				out = append(out, images.Probe{Ref: r, Digest: "sha256:cccc"})
			}
			return out
		}}
	h.env.Cluster = &h.cluster
	return h
}

func (h *harness) run() error { return Run(context.Background(), h.env) }

func (h *harness) wantReason(err error, token string) {
	h.t.Helper()
	var re *reason.Error
	require.True(h.t, errors.As(err, &re), "err = %v, want reason %q", err, token)
	require.Equal(h.t, token, re.Token)
	require.True(h.t, reason.Pattern.MatchString(re.Token))
}

// ---- tests ----

func TestHappyPath(t *testing.T) {
	h := newHarness(t, okBlueprint(t))
	require.NoError(t, h.run())

	// Order: the collector is installed and ready before the blueprint is installed; the descriptor is after.
	require.Equal(t, []string{"install:sandbox-collector", "ready:deployment/sandbox-collector", "dry-run:web", "install:web", "ready:configmap/cfg", "descriptor"}, h.order)
	require.Equal(t, []string{bpURL + "@" + bpDigest, colURL + "@" + colDigest}, h.puller.calls)
	for _, c := range h.inst.calls {
		require.Equal(t, runNS, c.ns)
	}

	// The collector's values are the platform's, exactly.
	var col map[string]any
	for _, c := range h.inst.calls {
		if c.release == "sandbox-collector" {
			col = c.values
		}
	}
	oc := col["opentelemetry-collector"].(map[string]any)
	require.Equal(t, "", oc["priorityClassName"])
	require.Equal(t, []any{}, oc["tolerations"], "an empty tolerations list, which collector 0.1.56 and later require in deployment mode")
	require.Equal(t, "sandbox-collector", oc["fullnameOverride"])
	require.Equal(t, []any{}, oc["extraEnvs"], "extraEnvs must be an empty list, not absent")
	require.Equal(t, map[string]any{"create": false}, oc["clusterRole"])
	require.Equal(t, map[string]any{"enabled": false}, oc["presets"].(map[string]any)["kubernetesAttributes"])
	require.Equal(t, map[string]any{"endpoint": "krateo-otel-gateway.krateo-system.svc:4317", "runId": "r0123456789ab", "forwardOnly": true},
		oc["config"].(map[string]any)["krateoGateway"])

	// The blueprint gets the platform key and nothing else it did not ask for.
	var bp map[string]any
	for _, c := range h.inst.calls {
		if c.release == "web" && c.op == "install" {
			bp = c.values
		}
	}
	require.Equal(t, map[string]any{"global": map[string]any{"compositionId": "r0123456789ab"}}, bp)

	// Step 6: the run held until the deadline plus the settle.
	require.False(t, h.clock.Now().Before(h.env.Cfg.Deadline.Add(h.env.Cfg.Settle)), "returned at %v", h.clock.Now())

	// Step 5: the descriptor.
	require.Len(t, h.desc.got, 1)
	d := h.desc.got[0]
	require.Equal(t, 1, d.Schema)
	require.Equal(t, "r0123456789ab", d.RunID)
	require.Equal(t, bpDigest, d.Chart.PulledManifestDigest)
	require.Equal(t, colDigest, d.Collector.Digest)
	require.False(t, d.Values.SandboxValuesPresent)
	require.Len(t, d.Values.MergedSha256, 64)
	require.Equal(t, []string{"docker.io/library/nginx@sha256:1"}, d.RunningImageIDs)
	require.Equal(t, []descriptor.Image{{Ref: "nginx:1.27", ResolvedDigest: "sha256:cccc"}}, d.Images)
	require.Equal(t, "Deployment", d.Workloads[0].Kind)
	require.Equal(t, []descriptor.Object{{Kind: "ConfigMap", Name: "cfg"}, {Kind: "Deployment", Name: "web"}}, d.Objects)
}

func TestPreflightRefusalsInstallNothing(t *testing.T) {
	cr := "apiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRole\nmetadata:\n  name: Greedy\nrules: []\n"
	cases := []struct {
		name string
		spec chartSpec
		want string
	}{
		{"cluster-scoped object", chartSpec{templates: map[string]string{"a.yaml": cr}}, "preflight:cluster-scoped:clusterrole/greedy"},
		{"crds directory", chartSpec{templates: map[string]string{"d.yaml": deployTpl}, crd: "apiVersion: apiextensions.k8s.io/v1\nkind: CustomResourceDefinition\nmetadata:\n  name: foos.example.io\n"},
			"preflight:cluster-scoped:customresourcedefinition/foos.example.io"},
		{"foreign namespace", chartSpec{templates: map[string]string{"a.yaml": "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: x\n  namespace: kube-system\n"}},
			"preflight:foreign-namespace:configmap/kube-system/x"},
		{"foreign namespace in a hook", chartSpec{templates: map[string]string{"a.yaml": "apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: h\n  namespace: other\n  annotations: {helm.sh/hook: pre-install}\n"}},
			"preflight:foreign-namespace:job/other/h"},
		{"network policy", chartSpec{templates: map[string]string{"a.yaml": "apiVersion: networking.k8s.io/v1\nkind: NetworkPolicy\nmetadata:\n  name: allow-all\nspec: {podSelector: {}}\n"}},
			"preflight:networkpolicy:allow-all"},
		{"a List kind is expanded", chartSpec{templates: map[string]string{"a.yaml": "apiVersion: v1\nkind: List\nitems:\n- apiVersion: v1\n  kind: ConfigMap\n  metadata: {name: ok}\n- apiVersion: v1\n  kind: Namespace\n  metadata: {name: sneaky}\n"}},
			"preflight:cluster-scoped:namespace/sneaky"},
		{"name differs from the URL", chartSpec{name: "other", templates: map[string]string{"d.yaml": deployTpl}}, "preflight:name-mismatch"},
		{"version differs from the record", chartSpec{version: "9.9.9", templates: map[string]string{"d.yaml": deployTpl}}, "preflight:name-mismatch"},
		{"library chart", chartSpec{typ: "library", templates: map[string]string{"d.yaml": deployTpl}}, "preflight:not-a-chart"},
		{"values not yaml", chartSpec{templates: map[string]string{"d.yaml": deployTpl}, hasSandbox: true, sandboxValues: "a: [1, 2\n"}, "preflight:sandbox-values:not-yaml"},
		{"values not a map", chartSpec{templates: map[string]string{"d.yaml": deployTpl}, hasSandbox: true, sandboxValues: "- a\n- b\n"}, "preflight:sandbox-values:not-a-map"},
		{"values a scalar", chartSpec{templates: map[string]string{"d.yaml": deployTpl}, hasSandbox: true, sandboxValues: "just text\n"}, "preflight:sandbox-values:not-a-map"},
		{"values oversize", chartSpec{templates: map[string]string{"d.yaml": deployTpl}, hasSandbox: true, sandboxValues: "a: " + strings.Repeat("x", chart.MaxSandboxValuesBytes) + "\n"}, "preflight:sandbox-values:oversize"},
		{"values violate the schema", chartSpec{templates: map[string]string{"d.yaml": deployTpl}, values: "replicas: 1\n",
			schema: `{"type":"object","properties":{"replicas":{"type":"integer","minimum":1}}}`, hasSandbox: true, sandboxValues: "replicas: 0\n"}, "preflight:sandbox-values:schema"},
		{"defaults violate the schema with no sandbox values", chartSpec{templates: map[string]string{"d.yaml": deployTpl}, values: "replicas: 0\n",
			schema: `{"type":"object","properties":{"replicas":{"type":"integer","minimum":1}}}`}, "preflight:sandbox-values:schema"},
		{"template error", chartSpec{templates: map[string]string{"d.yaml": "{{ fail \"boom\" }}"}}, "install:helm-failed"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if c.spec.name == "" {
				c.spec.name = "web"
			}
			if c.spec.version == "" {
				c.spec.version = "1.4.2"
			}
			h := newHarness(t, build(t, c.spec))
			err := h.run()
			h.wantReason(err, c.want)
			require.Empty(t, h.inst.calls, "nothing may be installed, not even a dry run or the collector")
			require.Empty(t, h.desc.got)
			require.Equal(t, []string{bpURL + "@" + bpDigest}, h.puller.calls, "the collector is not even pulled")
		})
	}
}

func TestSandboxValuesAreUsedAndTheDescriptorSaysSo(t *testing.T) {
	h := newHarness(t, build(t, chartSpec{name: "web", version: "1.4.2", values: "replicas: 3\n", hasSandbox: true,
		sandboxValues: "replicas: 1\nglobal:\n  compositionId: attacker\n  other: kept\n",
		templates:     map[string]string{"d.yaml": deployTpl}}))
	require.NoError(t, h.run())
	var bp map[string]any
	for _, c := range h.inst.calls {
		if c.release == "web" && c.op == "install" {
			bp = c.values
		}
	}
	require.Equal(t, map[string]any{"replicas": float64(1), "global": map[string]any{"compositionId": "r0123456789ab", "other": "kept"}}, bp,
		"the chart may not choose global.compositionId")
	require.True(t, h.desc.got[0].Values.SandboxValuesPresent)
}

func TestPullFailures(t *testing.T) {
	cases := []struct {
		name  string
		setup func(h *harness)
		want  string
		plain bool
	}{
		{"blueprint digest not found", func(h *harness) { h.puller.errs[bpURL] = reason.NotFound(nil) }, "preflight:pull:digest-not-found", false},
		{"blueprint digest moved", func(h *harness) { h.puller.errs[bpURL] = reason.Moved(nil) }, "preflight:digest-moved", false},
		{"blueprint is not a chart", func(h *harness) { h.puller.charts[bpURL] = []byte("not a gzip") }, "preflight:not-a-chart", false},
		{"collector digest moved", func(h *harness) { h.puller.errs[colURL] = reason.Moved(nil) }, "preflight:digest-moved", false},
		{"collector digest not found", func(h *harness) { h.puller.errs[colURL] = reason.NotFound(nil) }, "preflight:pull:digest-not-found", false},
		{"transient registry fault is not a reason", func(h *harness) { h.puller.errs[bpURL] = errors.New("registry 503") }, "", true},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			h := newHarness(t, okBlueprint(t))
			c.setup(h)
			err := h.run()
			if c.plain {
				var re *reason.Error
				require.Error(t, err)
				require.False(t, errors.As(err, &re), "a transient fault must exit 2, not report a reason")
			} else {
				h.wantReason(err, c.want)
			}
			for _, r := range h.inst.installed() {
				require.NotEqual(t, "web", r)
			}
		})
	}
}

func TestCollectorFailures(t *testing.T) {
	t.Run("collector chart that renders a ClusterRole is refused by name", func(t *testing.T) {
		h := newHarness(t, okBlueprint(t))
		h.puller.charts[colURL] = build(t, chartSpec{name: "otel-collector-daemonset", version: "0.1.48", templates: map[string]string{
			"cr.yaml": "apiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRole\nmetadata:\n  name: sandbox-collector\nrules: []\n"}})
		h.wantReason(h.run(), "preflight:cluster-scoped:clusterrole/sandbox-collector")
		require.Empty(t, h.inst.calls)
	})
	t.Run("collector is not the chart the pin names", func(t *testing.T) {
		h := newHarness(t, okBlueprint(t))
		h.puller.charts[colURL] = build(t, chartSpec{name: "otel-collector-daemonset", version: "0.1.47", templates: map[string]string{"d.yaml": deployTpl}})
		h.wantReason(h.run(), "preflight:name-mismatch")
	})
	t.Run("collector install fails", func(t *testing.T) {
		h := newHarness(t, okBlueprint(t))
		h.inst.installErr["sandbox-collector"] = errors.New("forbidden")
		h.wantReason(h.run(), "install:helm-failed")
		require.Equal(t, []string{"sandbox-collector"}, h.inst.installed())
	})
	t.Run("collector never becomes available", func(t *testing.T) {
		h := newHarness(t, okBlueprint(t))
		h.rdy.script = func(refs []ready.Ref, _ int) []ready.Status {
			return []ready.Status{{Ref: refs[0], Why: "0/1 replicas available"}}
		}
		h.wantReason(h.run(), "install:not-ready:deployment/sandbox-collector")
		require.Equal(t, []string{"sandbox-collector"}, h.inst.installed(), "the blueprint is never installed")
	})
	t.Run("collector becomes available on the third poll", func(t *testing.T) {
		h := newHarness(t, okBlueprint(t))
		h.env.Cfg.CollectorTimeout = 5 * time.Second
		h.rdy.script = func(refs []ready.Ref, call int) []ready.Status {
			if refs[0].Name == "sandbox-collector" && call < 3 {
				return []ready.Status{{Ref: refs[0], Why: "starting"}}
			}
			return allReady(refs)
		}
		require.NoError(t, h.run())
		require.Equal(t, []string{"sandbox-collector", "web"}, h.inst.installed())
	})
}

func TestBlueprintInstallFailures(t *testing.T) {
	t.Run("server dry run refuses (a kind whose CRD is absent)", func(t *testing.T) {
		h := newHarness(t, okBlueprint(t))
		h.inst.dryErr["web"] = errors.New(`no matches for kind "Foo"`)
		h.wantReason(h.run(), "install:helm-failed")
		require.Equal(t, []string{"sandbox-collector"}, h.inst.installed(), "the blueprint is not installed after a failed dry run")
	})
	t.Run("helm install fails", func(t *testing.T) {
		h := newHarness(t, okBlueprint(t))
		h.inst.installErr["web"] = errors.New("pods \"x\" is forbidden: violates PodSecurity")
		h.wantReason(h.run(), "install:helm-failed")
		require.Empty(t, h.desc.got)
	})
	t.Run("a workload never becomes ready: the first unready, sorted", func(t *testing.T) {
		h := newHarness(t, build(t, chartSpec{name: "web", version: "1.4.2", templates: map[string]string{
			"a.yaml": deployTpl,
			"b.yaml": strings.ReplaceAll(deployTpl, "name: web", "name: Api"),
		}}))
		h.rdy.script = func(refs []ready.Ref, _ int) []ready.Status {
			if refs[0].Name == "sandbox-collector" {
				return allReady(refs)
			}
			var out []ready.Status
			for _, r := range refs {
				out = append(out, ready.Status{Ref: r, Why: "0/1 replicas available"})
			}
			return out
		}
		h.wantReason(h.run(), "install:not-ready:deployment/api")
		require.Empty(t, h.desc.got)
	})
	t.Run("a fatal workload fails at once, before the timeout", func(t *testing.T) {
		h := newHarness(t, okBlueprint(t))
		h.env.Cfg.InstallTimeout = time.Hour
		h.rdy.script = func(refs []ready.Ref, _ int) []ready.Status {
			if refs[0].Name == "sandbox-collector" {
				return allReady(refs)
			}
			var out []ready.Status
			for _, r := range refs {
				s := ready.Status{Ref: r, Ready: true}
				if r.Kind == "Deployment" {
					s = ready.Status{Ref: r, Fatal: true, Why: "pod x: ImagePullBackOff"}
				}
				out = append(out, s)
			}
			return out
		}
		h.wantReason(h.run(), "install:not-ready:deployment/web")
	})
	t.Run("a readiness check that errors for a reason other than the clock is an internal error", func(t *testing.T) {
		h := newHarness(t, okBlueprint(t))
		h.rdy.err = func(call int) error {
			if call > 1 { // the collector's first check passes
				return errors.New("apiserver down")
			}
			return nil
		}
		err := h.run()
		var re *reason.Error
		require.Error(t, err)
		require.False(t, errors.As(err, &re))
	})
}

func TestHold(t *testing.T) {
	// After install the hold re-checks every tick. holdScript decides the Deployment's readiness by its check number
	// during the hold (the first check of web is the install's).
	run := func(t *testing.T, web func(call int) ready.Status) (*harness, error) {
		h := newHarness(t, okBlueprint(t))
		h.rdy.script = func(refs []ready.Ref, call int) []ready.Status {
			if refs[0].Name == "sandbox-collector" {
				return allReady(refs)
			}
			var out []ready.Status
			for _, r := range refs {
				if r.Kind == "Deployment" {
					s := web(call)
					s.Ref = r
					out = append(out, s)
				} else {
					out = append(out, ready.Status{Ref: r, Ready: true})
				}
			}
			return out
		}
		return h, h.run()
	}
	t.Run("stays ready", func(t *testing.T) {
		_, err := run(t, func(int) ready.Status { return ready.Status{Ready: true} })
		require.NoError(t, err)
	})
	t.Run("unready for under a minute then ready again is fine", func(t *testing.T) {
		_, err := run(t, func(call int) ready.Status {
			if call >= 3 && call <= 6 { // 4 ticks of 10 s = 30 s
				return ready.Status{Why: "restarting"}
			}
			return ready.Status{Ready: true}
		})
		require.NoError(t, err)
	})
	t.Run("unready past a minute fails the run", func(t *testing.T) {
		h, err := run(t, func(call int) ready.Status {
			if call >= 3 {
				return ready.Status{Why: "CrashLoopBackOff"}
			}
			return ready.Status{Ready: true}
		})
		h.wantReason(err, "install:not-ready:deployment/web")
		require.Len(t, h.desc.got, 1, "the descriptor was written before the hold")
	})
	t.Run("a fatal status while holding fails at once", func(t *testing.T) {
		h, err := run(t, func(call int) ready.Status {
			if call >= 3 {
				return ready.Status{Fatal: true, Why: "progress deadline exceeded"}
			}
			return ready.Status{Ready: true}
		})
		h.wantReason(err, "install:not-ready:deployment/web")
	})
	t.Run("a transient check error while holding is tolerated", func(t *testing.T) {
		h := newHarness(t, okBlueprint(t))
		h.rdy.err = func(call int) error {
			if call == 5 {
				return errors.New("etcd leader changed")
			}
			return nil
		}
		require.NoError(t, h.run())
	})
	t.Run("a deadline already past holds only for the settle", func(t *testing.T) {
		h := newHarness(t, okBlueprint(t))
		h.env.Cfg.Deadline = t0.Add(-time.Hour)
		require.NoError(t, h.run())
		require.True(t, h.clock.Now().Sub(t0) < time.Minute, "no hold needed: the window is over (%v)", h.clock.Now())
	})
	t.Run("cancelling the run while holding is an internal error, not a reason", func(t *testing.T) {
		h := newHarness(t, okBlueprint(t))
		ctx, cancel := context.WithCancel(context.Background())
		h.rdy.err = func(call int) error {
			if call == 4 {
				cancel()
			}
			return nil
		}
		err := Run(ctx, h.env)
		var re *reason.Error
		require.Error(t, err)
		require.False(t, errors.As(err, &re))
	})
}

func TestInternalErrors(t *testing.T) {
	t.Run("no capabilities", func(t *testing.T) {
		h := newHarness(t, okBlueprint(t))
		h.cluster.capsErr = errors.New("apiserver unreachable")
		var re *reason.Error
		err := h.run()
		require.Error(t, err)
		require.False(t, errors.As(err, &re))
	})
	t.Run("no discovery", func(t *testing.T) {
		h := newHarness(t, okBlueprint(t))
		h.cluster.scopeErr = errors.New("apiserver unreachable")
		var re *reason.Error
		err := h.run()
		require.Error(t, err)
		require.False(t, errors.As(err, &re))
	})
	t.Run("descriptor cannot be written", func(t *testing.T) {
		h := newHarness(t, okBlueprint(t))
		h.desc.err = fmt.Errorf("quota exceeded")
		var re *reason.Error
		err := h.run()
		require.Error(t, err)
		require.False(t, errors.As(err, &re))
	})
}

func TestEveryReasonTheRunnerCanEmitMatchesTheGrammar(t *testing.T) {
	hostile := []string{"Greedy;Role", "with space", "ÜNICODE", "a\nb", strings.Repeat("x", 400), "", "-dash", ":colon"}
	for _, name := range hostile {
		for _, e := range []*reason.Error{
			reason.ClusterScoped("ClusterRole", name), reason.ForeignNamespace("ConfigMap", name, name),
			reason.NetworkPolicy(name), reason.NotReady("Deployment", name),
		} {
			require.True(t, reason.Pattern.MatchString(e.Token), "%q", e.Token)
		}
	}
}

func TestCollectorValuesAreSerializable(t *testing.T) {
	v := CollectorValues(config.Config{GatewayEndpoint: "g:4317", RunID: "r0123456789ab"})
	oc := v["opentelemetry-collector"].(map[string]any)
	require.Contains(t, oc, "extraEnvs")
	require.Contains(t, oc, "priorityClassName")
	require.Equal(t, false, oc["clusterRole"].(map[string]any)["create"])
	for _, p := range []string{"logsCollection", "hostMetrics", "kubeletMetrics", "kubernetesAttributes"} {
		require.Equal(t, false, oc["presets"].(map[string]any)[p].(map[string]any)["enabled"], p)
	}
}

// fakePhaser records the phases in the same order list as the cluster calls; err makes every record fail.
type fakePhaser struct {
	h   *harness
	err error
	at  []time.Time
}

func (p *fakePhaser) SetPhase(_ context.Context, phase string, at time.Time) error {
	p.h.order = append(p.h.order, "phase:"+phase)
	p.at = append(p.at, at)
	return p.err
}

func TestPhasesAreRecordedInOrder(t *testing.T) {
	h := newHarness(t, okBlueprint(t))
	ph := &fakePhaser{h: h}
	h.env.Phase = ph
	require.NoError(t, h.run())
	// installing before anything is pulled or installed; testing only once the blueprint is ready and its descriptor written.
	require.Equal(t, []string{"phase:installing", "install:sandbox-collector", "ready:deployment/sandbox-collector", "dry-run:web", "install:web", "ready:configmap/cfg", "descriptor", "phase:testing"}, h.order)
	require.Len(t, ph.at, 2)
	require.False(t, ph.at[1].Before(ph.at[0]))
}

func TestAFailedInstallNeverReachesTesting(t *testing.T) {
	h := newHarness(t, okBlueprint(t))
	ph := &fakePhaser{h: h}
	h.env.Phase = ph
	h.inst.installErr = map[string]error{"web": errors.New("boom")}
	require.Error(t, h.run())
	require.Contains(t, h.order, "phase:installing")
	require.NotContains(t, h.order, "phase:testing")
}

func TestARecordFailureNeverFailsTheRun(t *testing.T) {
	h := newHarness(t, okBlueprint(t))
	h.env.Phase = &fakePhaser{h: h, err: errors.New("forbidden")}
	require.NoError(t, h.run())
}
