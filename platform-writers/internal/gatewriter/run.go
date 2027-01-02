package gatewriter

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"sort"
	"strings"
	"time"
	"unicode"

	admv1 "k8s.io/api/admissionregistration/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/events"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/kube"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/record"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/serve"
)

// Names of the two ConfigMaps in the writer's own namespace. Both are created by the chart; the writer only reads the first and updates the second.
const (
	ReleasesName = "gate-writer-releases"
	StatusName   = "gate-writer-status"
	// ReleaseAllKey is the key of the releases ConfigMap that releases every gate. It has no dot, so it can never be the key of one gate. Its value
	// is the reason and must not be empty.
	ReleaseAllKey = "all"
	maxReason     = 200
)

// Writer is the gate writer.
type Writer struct {
	Core      kubernetes.Interface
	Records   *record.Reader
	Levels    Levels
	Slots     int
	Namespace string // the writer's own namespace
	Events    *events.Recorder
	// RoundDeadline is the longest one round may take, reads and writes together (0 = no limit). A round that runs into it stops and abstains with that reason;
	// the status is still written, with a time limit of its own, so a hung API server shows as an abstaining program, never as a silent one.
	RoundDeadline time.Duration
	// StatusTimeout bounds the write of the status after a round (0 = 10 s).
	StatusTimeout time.Duration
	// Consoles are the settings of the consoles' levels (consoles.go); nil: off. They are judged after the gates, and a fault there changes no gate.
	Consoles *Consoles
	// Report is the report for approvers (report.go); nil: off. It is written after the status, and a fault there changes no gate.
	Report *Report

	lastEvent       map[string]time.Time
	lastReportError string // why the report of the last round was not written
}

// Round is the outcome of one reconcile, for the status ConfigMap and for tests.
type Round struct {
	Wrote, Cleared int
	Findings       []Finding
	Abstained      string
	AllReleased    string        // the reason, while every gate is released
	Took           time.Duration // reads and writes of the round, without the status write
	Consoles       []ConsoleDetail
	ConsolesError  string // why the levels of the consoles were not judged, or not written, in this round

	seen seen // for the report
}

func (w *Writer) readSlots(ctx context.Context) ([]Slot, error) {
	var out []Slot
	for i := 1; i <= w.Slots; i++ {
		name := SlotName(i)
		vap, err := w.Core.AdmissionregistrationV1().ValidatingAdmissionPolicies().Get(ctx, name, metav1.GetOptions{})
		if apierrors.IsNotFound(err) {
			out = append(out, Slot{Name: name, Missing: "policy"})
			continue
		}
		if err != nil {
			return nil, kube.NewAbstain("read slot "+name, err)
		}
		b, err := w.Core.AdmissionregistrationV1().ValidatingAdmissionPolicyBindings().Get(ctx, name, metav1.GetOptions{})
		if apierrors.IsNotFound(err) {
			out = append(out, Slot{Name: name, Missing: "binding"})
			continue
		}
		if err != nil {
			return nil, kube.NewAbstain("read binding "+name, err)
		}
		out = append(out, Slot{Name: name, Owner: vap.Annotations[AnnOwner], Print: Print(vap.Spec), Want: vap.Annotations[AnnPrint], WrittenFrom: vap.Annotations[record.WrittenFrom],
			BindingChanged: bindingChanged(b)})
	}
	return out, nil
}

// bindingChanged says whether a binding is not the fixed one: Deny only, this policy, no parameters, no selector, no resource filter.
func bindingChanged(b *admv1.ValidatingAdmissionPolicyBinding) bool {
	want := BindingSpec(b.Name)
	return !reflect.DeepEqual(b.Spec.ValidationActions, want.ValidationActions) || b.Spec.PolicyName != want.PolicyName ||
		b.Spec.ParamRef != nil || b.Spec.MatchResources != nil
}

// Releases is what an administrator decided in the releases ConfigMap.
type Releases struct {
	Gates       map[string]bool // the owners of the gates released one by one
	All         string          // the reason every gate is released for; empty: not released
	AllNoReason bool            // the key is there without a reason
}

func (w *Writer) readReleases(ctx context.Context) (Releases, error) {
	cm, err := w.Core.CoreV1().ConfigMaps(w.Namespace).Get(ctx, ReleasesName, metav1.GetOptions{})
	if err != nil {
		return Releases{}, kube.NewAbstain("read releases", err)
	}
	out := Releases{Gates: map[string]bool{}}
	for k, v := range cm.Data {
		if k == ReleaseAllKey {
			out.All = cleanReason(v)
			out.AllNoReason = out.All == ""
			continue
		}
		// a capability has no dot, a record's name may have one: the last dot separates them
		if i := strings.LastIndex(k, "."); i > 0 {
			out.Gates[k[:i]+"/"+k[i+1:]] = true
		}
	}
	return out, nil
}

// cleanReason makes one short line of what a person typed: no line breaks or other control characters, at most maxReason characters.
func cleanReason(s string) string {
	s = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || r == '\u2028' || r == '\u2029' {
			return ' '
		}
		return r
	}, s)
	r := []rune(strings.Join(strings.Fields(s), " "))
	if len(r) > maxReason {
		r = r[:maxReason]
	}
	return string(r)
}

func (w *Writer) buildRecords(rs []*record.Record) []Record {
	var out []Record
	for _, r := range rs {
		rec := Record{Name: r.Name, UID: r.UID, Digest: r.Approved.Digest}
		if !r.IsApproved() {
			rec.State = StateUnapproved
			out = append(out, rec)
			continue
		}
		caps, err := Parse(r.Approved.Gate, r.Approved.Groups, r.Approved.Resource, w.Levels)
		if err != nil {
			rec.State, rec.Err = StateInvalid, err.Error()
		} else {
			rec.State, rec.Caps = StateApproved, caps
		}
		out = append(out, rec)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

// Reconcile does one round. Anything that cannot be read makes the round do nothing. The status is written on every path.
func (w *Writer) Reconcile(ctx context.Context) Round {
	rctx, cancel := ctx, context.CancelFunc(func() {})
	if w.RoundDeadline > 0 {
		rctx, cancel = context.WithTimeout(ctx, w.RoundDeadline)
	}
	start := time.Now()
	var started time.Time
	if w.Report != nil {
		started = w.Report.Now()
	}
	rd, slots := w.round(rctx)
	if w.Consoles != nil {
		d, err := w.consoles(rctx)
		rd.Consoles = d
		if err != nil {
			rd.ConsolesError = err.Error()
			serve.Log("warn", "the levels of the consoles were not judged in full", "why", rd.ConsolesError)
		}
	}
	rd.Took = time.Since(start)
	var ended time.Time
	if w.Report != nil {
		ended = w.Report.Now()
	}
	if rd.Abstained != "" && w.RoundDeadline > 0 && errors.Is(rctx.Err(), context.DeadlineExceeded) {
		rd.Abstained = fmt.Sprintf("the round ran into its deadline of %s: %s", w.RoundDeadline, rd.Abstained)
	}
	cancel()
	st := w.StatusTimeout
	if st <= 0 {
		st = 10 * time.Second
	}
	sctx, scancel := context.WithTimeout(ctx, st)
	defer scancel()
	w.status(sctx, slots, rd)
	if w.Report != nil {
		w.reportRound(sctx, started, ended, rd)
	}
	return rd
}

func (w *Writer) round(ctx context.Context) (Round, []Slot) {
	var rd Round
	slots, err := w.readSlots(ctx)
	if err != nil {
		rd.Abstained = err.Error()
		return rd, slots
	}
	released, err := w.readReleases(ctx)
	if err != nil {
		rd.Abstained = err.Error()
		return rd, slots
	}
	if released.All != "" {
		acts, finds := PlanReleaseAll(slots, released.All)
		rd.AllReleased = released.All
		rd.Findings = finds
		w.applyAll(ctx, acts, &rd)
		w.report(ctx, nil, finds)
		if w.Report != nil { // only to name the actions that are released: the gates do not wait for the records
			rs, err := w.Records.List(ctx)
			rd.seen = seen{slots: slots, records: w.buildRecords(rs), listed: err == nil, released: released}
		}
		return rd, slots
	}
	rs, err := w.Records.List(ctx)
	if err != nil {
		rd.Abstained = err.Error()
		return rd, slots
	}
	built := w.buildRecords(rs)
	acts, finds := Plan(slots, built, true, w.Levels, released.Gates)
	if released.AllNoReason {
		finds = append(finds, Finding{Reason: AllNoReason, Detail: "the key " + ReleaseAllKey + " of " + ReleasesName + " needs a reason; no gate was released by it"})
	}
	// a declaration that cannot be used is reported even when no slot holds it yet
	for _, r := range built {
		if r.State == StateInvalid && !hasFinding(finds, KeptInvalid, r.Name) {
			finds = append(finds, Finding{Reason: KeptInvalid, Record: r.Name, Owner: r.Name + "/", Detail: r.Err})
		}
	}
	w.applyAll(ctx, acts, &rd)
	rd.Findings = finds
	rd.seen = seen{slots: slots, records: built, listed: true, released: released, acts: acts, finds: finds}
	w.report(ctx, rs, finds)
	return rd, slots
}

// applyAll does the actions in order and stops at the first that fails.
func (w *Writer) applyAll(ctx context.Context, acts []Action, rd *Round) {
	for _, a := range acts {
		updated, err := w.apply(ctx, a)
		// a slot that was updated is counted even when the step after it (the binding) failed: the gate IS in force then
		if updated {
			switch a.Kind {
			case Write:
				rd.Wrote++
			case Clear:
				rd.Cleared++
			}
		}
		if err != nil {
			rd.Abstained = err.Error()
			return
		}
	}
}

func hasFinding(fs []Finding, reason, rec string) bool {
	for _, f := range fs {
		if f.Reason == reason && f.Record == rec {
			return true
		}
	}
	return false
}

// apply does one action. updated says whether the slot's policy was really written (the binding step comes after it and can fail on its own).
func (w *Writer) apply(ctx context.Context, a Action) (updated bool, err error) {
	if a.Kind == Bind {
		if err := w.fixBinding(ctx, a.Slot); err != nil {
			return false, err
		}
		serve.Log("info", "binding put back", "slot", a.Slot)
		return false, nil
	}
	api := w.Core.AdmissionregistrationV1().ValidatingAdmissionPolicies()
	vap, err := api.Get(ctx, a.Slot, metav1.GetOptions{})
	if err != nil {
		return false, kube.NewAbstain("read slot "+a.Slot, err)
	}
	if vap.Annotations == nil {
		vap.Annotations = map[string]string{}
	}
	if a.Kind == Write {
		vap.Spec = SpecFor(a.Level, a.Cap)
		vap.Annotations[AnnOwner] = a.Owner
		vap.Annotations[record.WrittenFrom] = a.UID
	} else {
		vap.Spec = EmptySpec()
		delete(vap.Annotations, AnnOwner)
		delete(vap.Annotations, record.WrittenFrom)
	}
	vap.Annotations[AnnPrint] = Print(vap.Spec)
	if _, err := api.Update(ctx, vap, metav1.UpdateOptions{}); err != nil {
		return false, fmt.Errorf("update slot %s: %w", a.Slot, err)
	}
	if err := w.fixBinding(ctx, a.Slot); err != nil {
		return true, err
	}
	serve.Log("info", "slot written", "slot", a.Slot, "kind", string(a.Kind), "owner", a.Owner)
	return true, nil
}

// fixBinding puts the slot's binding back to the fixed one, if it differs.
func (w *Writer) fixBinding(ctx context.Context, slot string) error {
	bapi := w.Core.AdmissionregistrationV1().ValidatingAdmissionPolicyBindings()
	b, err := bapi.Get(ctx, slot, metav1.GetOptions{})
	if err != nil {
		return kube.NewAbstain("read binding "+slot, err)
	}
	if bindingChanged(b) {
		b.Spec = BindingSpec(slot)
		if _, err := bapi.Update(ctx, b, metav1.UpdateOptions{}); err != nil {
			return fmt.Errorf("update binding %s: %w", slot, err)
		}
	}
	return nil
}

func (w *Writer) report(ctx context.Context, rs []*record.Record, finds []Finding) {
	uid := map[string]string{}
	for _, r := range rs {
		uid[r.Name] = r.UID
	}
	if w.lastEvent == nil {
		w.lastEvent = map[string]time.Time{}
	}
	for _, f := range finds {
		serve.Log("warn", "gate finding", "reason", f.Reason, "owner", f.Owner, "detail", f.Detail)
		key := f.Reason + "|" + f.Owner + "|" + f.Detail
		if t, ok := w.lastEvent[key]; ok && time.Since(t) < 30*time.Minute {
			continue
		}
		w.lastEvent[key] = time.Now()
		if w.Events == nil {
			continue
		}
		name, ns := w.Records.Prefix+f.Record, w.Records.Namespace
		if f.Record == "" || f.Reason == KeptRecordGone {
			name, ns = StatusName, w.Namespace
		}
		w.Events.Emit(ctx, ns, name, uid[f.Record], "Warning", f.Reason, "gate "+f.Owner+": "+f.Detail)
	}
}

func (w *Writer) status(ctx context.Context, slots []Slot, rd Round) {
	cm, err := w.Core.CoreV1().ConfigMaps(w.Namespace).Get(ctx, StatusName, metav1.GetOptions{})
	if err != nil {
		return
	}
	now := time.Now().UTC().Format(time.RFC3339)
	// the start of the abstaining, and of a release of every gate, survives a restart of the program: it is read back from the last status
	var prev struct {
		Since    string `json:"abstainingSince"`
		AllSince string `json:"allReleasedSince"`
	}
	_ = json.Unmarshal([]byte(cm.Data["status"]), &prev)
	since, allSince := "", ""
	if rd.Abstained != "" {
		if since = prev.Since; since == "" {
			since = now
		}
	}
	if rd.AllReleased != "" {
		if allSince = prev.AllSince; allSince == "" {
			allSince = now
		}
	} else if rd.Abstained != "" {
		allSince = prev.AllSince // the releases may not have been read in this round: the start is not forgotten
	}
	var used any // unknown when the slots could not be read
	missing := 0
	if slots != nil {
		n, miss := 0, 0
		for _, s := range slots {
			if s.Missing != "" {
				miss++
			} else if s.Owner != "" {
				n++
			}
		}
		used = n
		missing = miss
	}
	out := map[string]any{
		"at": now, "slots": w.Slots, "used": used, "missing": missing, "wrote": rd.Wrote, "cleared": rd.Cleared,
		"findings": rd.Findings, "abstained": rd.Abstained, "abstainingSince": since, "tookMillis": rd.Took.Milliseconds(), "allReleased": rd.AllReleased, "allReleasedSince": allSince,
	}
	if w.Consoles != nil {
		out["consoles"], out["consolesError"] = rd.Consoles, rd.ConsolesError
	}
	if w.Report != nil {
		out["reportError"] = w.lastReportError // of the round before: the report is written after the status
	}
	b, _ := json.Marshal(out)
	if cm.Data == nil {
		cm.Data = map[string]string{}
	}
	cm.Data["status"] = string(b)
	_, _ = w.Core.CoreV1().ConfigMaps(w.Namespace).Update(ctx, cm, metav1.UpdateOptions{})
}

// Run reconciles every interval until ctx ends. ready is called after the first round that did not abstain.
func (w *Writer) Run(ctx context.Context, every time.Duration, ready func()) {
	first := true
	for {
		rd := w.Reconcile(ctx)
		if rd.Abstained != "" {
			serve.Log("warn", "round abstained, nothing more changed", "why", rd.Abstained)
		} else if first {
			ready()
			first = false
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(every):
		}
	}
}
