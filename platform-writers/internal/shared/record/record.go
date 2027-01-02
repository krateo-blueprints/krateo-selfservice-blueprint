// Package record reads an onboarding record (the ConfigMap blueprint-record-<name>) and the rollout ConfigMap, always live, and checks what
// the commands that act on an approved record have in common. Only approved.* and the keys named here are read; chart.* beyond the address and
// the submitter is never used to decide anything, because it may already name a newer, unapproved submission.
package record

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/kube"
)

// ErrGone is returned by Read when the record does not exist. It is not an Abstain: the caller decides what a missing record means (for the
// gate writer: the gate stays).
var ErrGone = errors.New("record does not exist")

// Approved is what an approval wrote. All fields are strings exactly as stored; HasVersion tells that an approval exists at all.
type Approved struct {
	Version, Digest, By, At string
	Gate, Groups, Resource  string
	HasGateKey              bool

	// Console is the approved mark of the blueprint's console, the JSON text as stored (absent: the approved version has none).
	Console string

	// SubmittedBy is the submitter recorded at approval time (optional; blank on records approved before it existed).
	SubmittedBy string
}

// Install is the person's decision for the definition writer (absent keys mean no decision). State is "present" or "removed". Targets is
// install.targets, compact sorted JSON parsed to a list (TargetsErr is set when the key is present and is not that). By and At are the last
// writer of any install.* key; PresentBy and PresentAt are written only with the transition to present.
type Install struct {
	State, UpgradePolicy string

	Targets    []string
	TargetsErr error

	By, At string

	PresentBy, PresentAt string
}

// Record is one onboarding record.
type Record struct {
	Name         string
	UID          string
	ChartURL     string
	ChartBy      string
	ChartVersion string
	ChartDigest  string
	Approved     Approved
	Install      Install

	// ManagedFields are the object's field owners, for FieldSetAt.
	ManagedFields []metav1.ManagedFieldsEntry
}

// IsApproved reports whether an approval was written (all of version, digest, by and at, as the record guard requires).
func (r *Record) IsApproved() bool {
	a := r.Approved
	return a.Version != "" && a.Digest != "" && a.By != "" && a.At != ""
}

// Submitter is who submitted the approved version. A record approved before approved.submittedBy existed names them in chart.by, as long as the approved version is
// still the submitted one. Empty: the record does not say.
func (r *Record) Submitter() string {
	if r.Approved.SubmittedBy == "" && r.Approved.Digest == r.ChartDigest {
		return r.ChartBy
	}
	return r.Approved.SubmittedBy
}

// Reader reads records from one namespace.
type Reader struct {
	Core      kubernetes.Interface
	Namespace string
	Prefix    string
}

func parse(cm *corev1.ConfigMap, prefix string) *Record {
	d := cm.Data
	_, hasGate := d["approved.gate"]
	in := Install{State: d["install.state"], UpgradePolicy: d["install.upgradePolicy"], By: d["install.by"], At: d["install.at"],
		PresentBy: d["install.presentBy"], PresentAt: d["install.presentAt"]}
	if raw, ok := d["install.targets"]; ok {
		in.Targets, in.TargetsErr = parseTargets(raw)
	}
	return &Record{
		Name: strings.TrimPrefix(cm.Name, prefix), UID: string(cm.UID),
		ChartURL: d["chart.url"], ChartBy: d["chart.by"], ChartVersion: d["chart.version"], ChartDigest: d["chart.digest"],
		Approved: Approved{
			Version: d["approved.version"], Digest: d["approved.digest"], By: d["approved.by"], At: d["approved.at"],
			Gate: d["approved.gate"], Groups: d["approved.groups"], Resource: d["approved.resource"], HasGateKey: hasGate,
			SubmittedBy: d["approved.submittedBy"], Console: d["approved.console"],
		},
		Install:       in,
		ManagedFields: cm.ManagedFields,
	}
}

// parseTargets reads install.targets: a compact JSON list of strings (sorted by the writer of the key; this does not re-sort or judge it).
func parseTargets(raw string) ([]string, error) {
	var out []string
	if err := json.Unmarshal([]byte(raw), &out); err != nil {
		return nil, err
	}
	return out, nil
}

// FieldSetAt returns when the field at path (for example "data.approved.by") was last set, from the object's managedFields: the latest time
// of any manager whose field set holds it. The second result is false when no manager holds the field or no time is recorded. Only paths
// under data are supported; the key after "data." may itself contain dots.
func FieldSetAt(r *Record, path string) (time.Time, bool) {
	key, ok := strings.CutPrefix(path, "data.")
	if !ok || key == "" || r == nil {
		return time.Time{}, false
	}
	var latest time.Time
	found := false
	for _, e := range r.ManagedFields {
		if e.FieldsV1 == nil || e.Time == nil {
			continue
		}
		var fs struct {
			Data map[string]json.RawMessage `json:"f:data"`
		}
		if json.Unmarshal(e.FieldsV1.Raw, &fs) != nil {
			continue
		}
		if _, held := fs.Data["f:"+key]; !held {
			continue
		}
		if !found || e.Time.Time.After(latest) {
			latest, found = e.Time.Time, true
		}
	}
	return latest, found
}

// Read fetches one record, live. A missing record is ErrGone; any other failure is an Abstain.
func (rd *Reader) Read(ctx context.Context, name string) (*Record, error) {
	cm, err := rd.Core.CoreV1().ConfigMaps(rd.Namespace).Get(ctx, rd.Prefix+name, metav1.GetOptions{})
	if apierrors.IsNotFound(err) {
		return nil, ErrGone
	}
	if err != nil {
		return nil, kube.NewAbstain("read record "+name, err)
	}
	return parse(cm, rd.Prefix), nil
}

// List fetches every record, live. A failure is an Abstain for the whole list (the caller then does nothing this round).
func (rd *Reader) List(ctx context.Context) ([]*Record, error) {
	var out []*Record
	opts := metav1.ListOptions{Limit: 500}
	for {
		l, err := rd.Core.CoreV1().ConfigMaps(rd.Namespace).List(ctx, opts)
		if err != nil {
			return nil, kube.NewAbstain("list records", err)
		}
		for i := range l.Items {
			if strings.HasPrefix(l.Items[i].Name, rd.Prefix) {
				out = append(out, parse(&l.Items[i], rd.Prefix))
			}
		}
		if l.Continue == "" {
			return out, nil
		}
		opts.Continue = l.Continue
	}
}

// UIDOf is a helper for events.
func UIDOf(r *Record) types.UID { return types.UID(r.UID) }

// Rollout is the rollout ConfigMap: per blueprint the result of the last test and the digest it ran against.
type Rollout struct {
	LastTest, TestedDigest map[string]string
}

// ReadRollout reads the rollout ConfigMap live. Missing or unreadable is an Abstain: a check that needs it must not pass without it.
func ReadRollout(ctx context.Context, core kubernetes.Interface, ns, name string) (*Rollout, error) {
	cm, err := core.CoreV1().ConfigMaps(ns).Get(ctx, name, metav1.GetOptions{})
	if err != nil {
		return nil, kube.NewAbstain("read rollout ConfigMap", err)
	}
	r := &Rollout{LastTest: map[string]string{}, TestedDigest: map[string]string{}}
	for k, v := range cm.Data {
		switch {
		case strings.HasSuffix(k, ".last-test"):
			r.LastTest[strings.TrimSuffix(k, ".last-test")] = v
		case strings.HasSuffix(k, ".tested-digest"):
			r.TestedDigest[strings.TrimSuffix(k, ".tested-digest")] = v
		}
	}
	return r, nil
}
