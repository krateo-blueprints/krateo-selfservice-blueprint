package gatewriter

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"

	admv1 "k8s.io/api/admissionregistration/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/events"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/record"
)

var levels = Levels{"urn:krateo:loa:2": {ACR: "gold", Group: "krateo:loa:2"}}

func capJSON(name, acr string) Capability {
	return Capability{Capability: name, ACR: acr, Label: "Deleting a widget",
		Operations: []Operation{{Group: "composition.krateo.io", Resource: "widgets", Verbs: []string{"delete"}}}}
}

func gateJSON(caps ...Capability) string {
	b, _ := json.Marshal(caps)
	return string(b)
}

func TestParse(t *testing.T) {
	good := gateJSON(capJSON("decommission", "urn:krateo:loa:2"))
	if caps, err := Parse(good, "", "widgets", levels); err != nil || len(caps) != 1 {
		t.Fatalf("good gate refused: %v", err)
	}
	if caps, err := Parse("", "", "", levels); err != nil || caps != nil {
		t.Fatalf("empty gate must be no capability and no error: %v %v", caps, err)
	}
	// `[]` says "no critical action" and reads like an absent gate.
	for _, resource := range []string{"", "widgets"} {
		if caps, err := Parse("[]", "", resource, levels); err != nil || len(caps) != 0 {
			t.Fatalf("an empty list must be no capability and no error: %v %v", caps, err)
		}
	}
	bad := map[string]func() (string, string, string){
		"unknown level":   func() (string, string, string) { return gateJSON(capJSON("a", "urn:krateo:loa:9")), "", "widgets" },
		"other kind":      func() (string, string, string) { return gateJSON(capJSON("a", "urn:krateo:loa:2")), "", "gadgets" },
		"no own resource": func() (string, string, string) { return gateJSON(capJSON("a", "urn:krateo:loa:2")), "", "" },
		"not json":        func() (string, string, string) { return "{", "", "widgets" },
	}
	core := capJSON("a", "urn:krateo:loa:2")
	core.Operations[0].Group = ""
	rbac := capJSON("a", "urn:krateo:loa:2")
	rbac.Operations[0].Group = "rbac.authorization.k8s.io"
	star := capJSON("a", "urn:krateo:loa:2")
	star.Operations[0].Resource = "*"
	read := capJSON("a", "urn:krateo:loa:2")
	read.Operations[0].Verbs = []string{"get"}
	semi := capJSON("a", "urn:krateo:loa:2")
	semi.Label = "a;b"
	unshipped := capJSON("a", "urn:krateo:loa:2")
	unshipped.Operations[0].Group = "x.example.test"
	unshipped.Operations[0].Resource = "things"
	for n, c := range map[string]Capability{"core group": core, "rbac": rbac, "star": star, "read verb": read, "semicolon": semi, "unshipped crd": unshipped} {
		c := c
		bad[n] = func() (string, string, string) { return gateJSON(c), "[]", "widgets" }
	}
	dup := gateJSON(capJSON("a", "urn:krateo:loa:2"), capJSON("a", "urn:krateo:loa:2"))
	bad["repeated capability"] = func() (string, string, string) { return dup, "", "widgets" }
	for n, f := range bad {
		g, gr, res := f()
		if _, err := Parse(g, gr, res, levels); err == nil {
			t.Errorf("%s: accepted", n)
		}
	}
	// a shipped CRD is allowed when approved.groups names it
	shipped := capJSON("a", "urn:krateo:loa:2")
	shipped.Operations[0].Group, shipped.Operations[0].Resource = "x.example.test", "things"
	if _, err := Parse(gateJSON(shipped), `["x.example.test/things"]`, "widgets", levels); err != nil {
		t.Errorf("shipped CRD refused: %v", err)
	}
}

func TestMessageIsTheContract(t *testing.T) {
	got := Message(levels["urn:krateo:loa:2"], capJSON("decommission", "urn:krateo:loa:2"))
	want := "krateo:step-up-required acr=gold capability=decommission; Deleting a widget"
	if got != want {
		t.Fatalf("got %q want %q", got, want)
	}
}

func TestVerbMapping(t *testing.T) {
	c := capJSON("x", "urn:krateo:loa:2")
	c.Operations = []Operation{{Group: "g.example.test", Resource: "things", Verbs: []string{"connect", "create", "delete", "deletecollection", "patch", "update"}}}
	spec := SpecFor(levels["urn:krateo:loa:2"], c)
	ops := spec.MatchConstraints.ResourceRules[0].Operations
	if len(ops) != 4 || ops[0] != admv1.Create || ops[1] != admv1.Update || ops[2] != admv1.Delete || ops[3] != admv1.Connect {
		t.Fatalf("operations %v", ops)
	}
	if !strings.Contains(spec.MatchConditions[0].Expression, "system:masters") || !strings.Contains(spec.MatchConditions[0].Expression, "startsWith('system:')") {
		t.Fatal("exemption missing")
	}
}

// The default exemption is, byte for byte, the rule this program wrote before the groups became a setting.
func TestExemptDefaultIsUnchanged(t *testing.T) {
	const before = "!(request.userInfo.username.startsWith('system:') || (has(request.userInfo.groups) && request.userInfo.groups.exists(g, g == 'system:masters')))"
	c := capJSON("x", "urn:krateo:loa:2")
	lv := levels["urn:krateo:loa:2"]
	got := SpecFor(lv, c).MatchConditions[0].Expression
	if got != before {
		t.Fatalf("no setting: got %q", got)
	}
	d, err := ParseExempt("")
	if err != nil {
		t.Fatal(err)
	}
	if got := SpecFor(levels.WithExempt(d)["urn:krateo:loa:2"], c).MatchConditions[0].Expression; got != before {
		t.Fatalf("default setting: got %q", got)
	}
	if Print(SpecFor(lv, c)) != Print(SpecFor(levels.WithExempt(d)["urn:krateo:loa:2"], c)) {
		t.Fatal("the fingerprint of a slot changed with the default setting")
	}
}

func TestExemptTwoGroups(t *testing.T) {
	g, err := ParseExempt(`["kubeadm:cluster-admins","system:masters","kubeadm:cluster-admins"]`)
	if err != nil {
		t.Fatal(err)
	}
	c := capJSON("x", "urn:krateo:loa:2")
	got := SpecFor(levels.WithExempt(g)["urn:krateo:loa:2"], c).MatchConditions[0].Expression
	want := "!(request.userInfo.username.startsWith('system:') || (has(request.userInfo.groups) && request.userInfo.groups.exists(g, g == 'kubeadm:cluster-admins' || g == 'system:masters')))"
	if got != want {
		t.Fatalf("got %q want %q", got, want)
	}
	// the same set in another order builds the same rule, and another set another fingerprint
	g2, _ := ParseExempt(`["system:masters","kubeadm:cluster-admins"]`)
	if Print(SpecFor(levels.WithExempt(g)["urn:krateo:loa:2"], c)) != Print(SpecFor(levels.WithExempt(g2)["urn:krateo:loa:2"], c)) {
		t.Fatal("order changed the fingerprint")
	}
	if Print(SpecFor(levels["urn:krateo:loa:2"], c)) == Print(SpecFor(levels.WithExempt(g)["urn:krateo:loa:2"], c)) {
		t.Fatal("a new setting must rewrite the slots")
	}
	// the denial text and the level check do not depend on the setting
	sp := SpecFor(levels.WithExempt(g)["urn:krateo:loa:2"], c)
	if sp.Validations[0].Message != Message(levels["urn:krateo:loa:2"], c) || !strings.Contains(sp.Validations[0].Expression, "g == 'krateo:loa:2'") {
		t.Fatalf("validation changed: %+v", sp.Validations[0])
	}
}

// An explicitly empty list exempts no group, and a "system:" user stays exempt; only a missing setting is the default.
func TestExemptEmptyListExemptsNoGroup(t *testing.T) {
	g, err := ParseExempt(`[]`)
	if err != nil || g == nil || len(g) != 0 {
		t.Fatalf("[] must be an empty list: %v %v", g, err)
	}
	c := capJSON("x", "urn:krateo:loa:2")
	got := SpecFor(levels.WithExempt(g)["urn:krateo:loa:2"], c).MatchConditions[0].Expression
	if want := "!(request.userInfo.username.startsWith('system:'))"; got != want {
		t.Fatalf("got %q want %q", got, want)
	}
	if strings.Contains(got, "system:masters") || strings.Contains(got, "groups") {
		t.Fatal("a group is still exempt")
	}
	if d, _ := ParseExempt("  "); len(d) != 1 || d[0] != "system:masters" {
		t.Fatalf("a missing setting is the default: %v", d)
	}
}

func TestExemptRefusesWhatCannotBeQuoted(t *testing.T) {
	for _, in := range []string{
		`["a'b"]`, `["a\"b"]`, `["a\\b"]`, `["a b"]`, `["*"]`, `["team-*"]`, `[""]`, `["a\nb"]`, `"system:masters"`, `{}`, `[1]`, `not json`,
	} {
		if g, err := ParseExempt(in); err == nil {
			t.Errorf("%s was accepted: %v", in, g)
		}
	}
	if g, err := ParseExempt(`["/platform/admins","oidc:admins"]`); err != nil || len(g) != 2 || g[0] != "/platform/admins" {
		t.Fatalf("a leading slash is fine: %v %v", g, err)
	}
}

// A person who is in no listed group is refused with the same text as before: the denial comes from the validation, which the setting does not touch.
func TestExemptDoesNotTouchTheDenial(t *testing.T) {
	c := capJSON("decommission", "urn:krateo:loa:2")
	lv := levels["urn:krateo:loa:2"]
	g, _ := ParseExempt(`["kubeadm:cluster-admins"]`)
	a, b := SpecFor(lv, c), SpecFor(lv.withExemptForTest(g), c)
	if a.Validations[0].Message != b.Validations[0].Message || a.Validations[0].Expression != b.Validations[0].Expression {
		t.Fatal("the denial changed")
	}
	if b.Validations[0].Message != "krateo:step-up-required acr=gold capability=decommission; Deleting a widget" {
		t.Fatalf("text: %q", b.Validations[0].Message)
	}
}

func (l Level) withExemptForTest(g []string) Level { l.Exempt = g; return l }

// ---- Plan

func slotsOf(owners ...string) []Slot {
	var out []Slot
	for i, o := range owners {
		s := Slot{Name: SlotName(i + 1), Owner: o}
		if o != "" {
			s.WrittenFrom = "uid-" + SplitOwner(o)
		}
		if o == "" {
			s.Print = Print(EmptySpec())
		}
		out = append(out, s)
	}
	return out
}

func approved(name string, caps ...Capability) Record {
	return Record{Name: name, UID: "uid-" + name, State: StateApproved, Caps: caps}
}

func kinds(a []Action) string {
	var s []string
	for _, x := range a {
		s = append(s, string(x.Kind)+":"+x.Slot+":"+x.Owner)
	}
	return strings.Join(s, ",")
}

func TestPlanNewGateGoesToLowestFreeSlot(t *testing.T) {
	acts, _ := Plan(slotsOf("", ""), []Record{approved("alpha", capJSON("b", "urn:krateo:loa:2"), capJSON("a", "urn:krateo:loa:2"))}, true, levels, nil)
	if kinds(acts) != "write:krateo-bp-gate-slot-01:alpha/a,write:krateo-bp-gate-slot-02:alpha/b" {
		t.Fatalf("%s", kinds(acts))
	}
}

func TestPlanRecordGoneKeepsTheGate(t *testing.T) {
	acts, f := Plan(slotsOf("alpha/a"), nil, true, levels, nil)
	if len(acts) != 0 || len(f) != 1 || f[0].Reason != KeptRecordGone {
		t.Fatalf("acts=%v finds=%v", acts, f)
	}
}

func TestPlanUnreadableListChangesNothingAndReportsNothingGone(t *testing.T) {
	acts, f := Plan(slotsOf("alpha/a"), nil, false, levels, nil)
	if len(acts) != 0 || len(f) != 0 {
		t.Fatalf("acts=%v finds=%v", acts, f)
	}
}

func TestPlanPendingOrInvalidKeepsTheGate(t *testing.T) {
	for _, st := range []string{StateUnapproved, StateInvalid} {
		acts, f := Plan(slotsOf("alpha/a"), []Record{{Name: "alpha", UID: "uid-alpha", State: st}}, true, levels, nil)
		if len(acts) != 0 || len(f) != 1 {
			t.Fatalf("%s: acts=%v finds=%v", st, acts, f)
		}
	}
}

func TestPlanApprovalWithoutTheCapabilityLiftsOnlyThatGate(t *testing.T) {
	keep := capJSON("a", "urn:krateo:loa:2")
	s := slotsOf("alpha/a", "alpha/b")
	s[0].Print = Print(SpecFor(levels[keep.ACR], keep))
	s[0].Want = s[0].Print
	acts, _ := Plan(s, []Record{approved("alpha", keep)}, true, levels, nil)
	if kinds(acts) != "clear:krateo-bp-gate-slot-02:alpha/b" {
		t.Fatalf("%s", kinds(acts))
	}
	acts, _ = Plan(s, []Record{approved("alpha")}, true, levels, nil)
	if len(acts) != 2 {
		t.Fatalf("an approval with no gate must lift both: %s", kinds(acts))
	}
}

func TestPlanSlotsFullIsReported(t *testing.T) {
	_, f := Plan(slotsOf("x/a"), []Record{approved("alpha", capJSON("a", "urn:krateo:loa:2")), approved("x", capJSON("a", "urn:krateo:loa:2"))}, true, levels, nil)
	found := false
	for _, x := range f {
		found = found || x.Reason == SlotsFull
	}
	if !found {
		t.Fatalf("no SlotsFull in %v", f)
	}
}

func TestPlanHandEditIsPutBack(t *testing.T) {
	c := capJSON("a", "urn:krateo:loa:2")
	good := Print(SpecFor(levels[c.ACR], c))
	s := slotsOf("alpha/a")
	s[0].Want, s[0].Print = good, "changed"
	acts, f := Plan(s, []Record{approved("alpha", c)}, true, levels, nil)
	if kinds(acts) != "write:krateo-bp-gate-slot-01:alpha/a" || len(f) != 1 || f[0].Reason != SlotDrift {
		t.Fatalf("acts=%v finds=%v", acts, f)
	}
	// a free slot that someone filled is emptied
	s = slotsOf("")
	s[0].Print = "something"
	acts, _ = Plan(s, nil, true, levels, nil)
	if kinds(acts) != "clear:krateo-bp-gate-slot-01:" {
		t.Fatalf("%s", kinds(acts))
	}
}

func TestPlanExplicitReleaseLiftsEvenWhenRecordIsGone(t *testing.T) {
	acts, _ := Plan(slotsOf("alpha/a"), nil, true, levels, map[string]bool{"alpha/a": true})
	if kinds(acts) != "clear:krateo-bp-gate-slot-01:alpha/a" {
		t.Fatalf("%s", kinds(acts))
	}
}

func TestPlanClearedSlotIsNotReusedInTheSameRound(t *testing.T) {
	c := capJSON("n", "urn:krateo:loa:2")
	acts, _ := Plan(slotsOf("old/a"), []Record{approved("old"), approved("new", c)}, true, levels, nil)
	if kinds(acts) != "clear:krateo-bp-gate-slot-01:old/a" {
		t.Fatalf("a slot cleared this round must wait for the next: %s", kinds(acts))
	}
}

// ---- Reconcile on a fake cluster

const recNS, recPrefix, ownNS = "krateo-blueprint-records", "blueprint-record-", "gate-writer-ns"

func cluster(t *testing.T, slots int, recs map[string]map[string]string) (*fake.Clientset, *Writer) {
	t.Helper()
	cs := fake.NewSimpleClientset()
	ctx := context.Background()
	for i := 1; i <= slots; i++ {
		n := SlotName(i)
		_, _ = cs.AdmissionregistrationV1().ValidatingAdmissionPolicies().Create(ctx, &admv1.ValidatingAdmissionPolicy{ObjectMeta: metav1.ObjectMeta{Name: n}, Spec: EmptySpec()}, metav1.CreateOptions{})
		_, _ = cs.AdmissionregistrationV1().ValidatingAdmissionPolicyBindings().Create(ctx, &admv1.ValidatingAdmissionPolicyBinding{ObjectMeta: metav1.ObjectMeta{Name: n}, Spec: BindingSpec(n)}, metav1.CreateOptions{})
	}
	for _, n := range []string{ReleasesName, StatusName} {
		_, _ = cs.CoreV1().ConfigMaps(ownNS).Create(ctx, &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: n, Namespace: ownNS}}, metav1.CreateOptions{})
	}
	for n, d := range recs {
		_, _ = cs.CoreV1().ConfigMaps(recNS).Create(ctx, &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: recPrefix + n, Namespace: recNS, UID: types.UID("uid-" + n)}, Data: d}, metav1.CreateOptions{})
	}
	return cs, &Writer{Core: cs, Levels: levels, Slots: slots, Namespace: ownNS,
		Records: &record.Reader{Core: cs, Namespace: recNS, Prefix: recPrefix}, Events: &events.Recorder{Core: cs, Component: "gate-writer"}}
}

func approval(gate string) map[string]string {
	return map[string]string{"chart.url": "oci://example.test/c/w", "approved.version": "1.0.0", "approved.digest": "sha256:" + strings.Repeat("a", 64),
		"approved.by": "b", "approved.at": "2026-01-01T00:00:00Z", "approved.gate": gate, "approved.resource": "widgets"}
}

func slotOwner(t *testing.T, cs *fake.Clientset, i int) string {
	t.Helper()
	v, err := cs.AdmissionregistrationV1().ValidatingAdmissionPolicies().Get(context.Background(), SlotName(i), metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	return v.Annotations[AnnOwner]
}

func TestReconcileLifecycle(t *testing.T) {
	ctx := context.Background()
	c := capJSON("decommission", "urn:krateo:loa:2")
	cs, w := cluster(t, 3, map[string]map[string]string{"alpha": approval(gateJSON(c))})
	if rd := w.Reconcile(ctx); rd.Wrote != 1 || rd.Abstained != "" {
		t.Fatalf("%+v", rd)
	}
	if slotOwner(t, cs, 1) != "alpha/decommission" {
		t.Fatal("not written")
	}
	// the same round again changes nothing
	if rd := w.Reconcile(ctx); rd.Wrote != 0 || rd.Cleared != 0 {
		t.Fatalf("not idempotent: %+v", rd)
	}
	// hand edit is put back
	v, _ := cs.AdmissionregistrationV1().ValidatingAdmissionPolicies().Get(ctx, SlotName(1), metav1.GetOptions{})
	v.Spec.Validations[0].Expression = "true"
	_, _ = cs.AdmissionregistrationV1().ValidatingAdmissionPolicies().Update(ctx, v, metav1.UpdateOptions{})
	if rd := w.Reconcile(ctx); rd.Wrote != 1 {
		t.Fatalf("hand edit not put back: %+v", rd)
	}
	v, _ = cs.AdmissionregistrationV1().ValidatingAdmissionPolicies().Get(ctx, SlotName(1), metav1.GetOptions{})
	if !strings.Contains(v.Spec.Validations[0].Message, "capability=decommission") {
		t.Fatal("content not restored")
	}
	// the record is deleted: the gate stays
	_ = cs.CoreV1().ConfigMaps(recNS).Delete(ctx, recPrefix+"alpha", metav1.DeleteOptions{})
	if rd := w.Reconcile(ctx); rd.Cleared != 0 || slotOwner(t, cs, 1) != "alpha/decommission" {
		t.Fatalf("a deleted record lifted the gate: %+v", rd)
	}
	// the record comes back, pending only: still kept
	_, _ = cs.CoreV1().ConfigMaps(recNS).Create(ctx, &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: recPrefix + "alpha", Namespace: recNS, UID: types.UID("uid-alpha-recreated")}, Data: map[string]string{"chart.url": "oci://example.test/c/w"}}, metav1.CreateOptions{})
	if rd := w.Reconcile(ctx); rd.Cleared != 0 {
		t.Fatalf("a record without approval lifted the gate: %+v", rd)
	}
	// an approval without the gate lifts it
	cm, _ := cs.CoreV1().ConfigMaps(recNS).Get(ctx, recPrefix+"alpha", metav1.GetOptions{})
	cm.Data = approval("")
	_, _ = cs.CoreV1().ConfigMaps(recNS).Update(ctx, cm, metav1.UpdateOptions{})
	// the record is a new object (new UID) under the old name: the slot is foreign to it, so even an approval without the gate does not lift it
	if rd := w.Reconcile(ctx); rd.Cleared != 0 || slotOwner(t, cs, 1) != "alpha/decommission" || !hasReason(rd.Findings, SlotForeign) {
		t.Fatalf("a recreated record changed a slot of the old record: %+v", rd)
	}
	// an administrator's release is the way out
	rel, _ := cs.CoreV1().ConfigMaps(ownNS).Get(ctx, ReleasesName, metav1.GetOptions{})
	rel.Data = map[string]string{"alpha.decommission": "released"}
	_, _ = cs.CoreV1().ConfigMaps(ownNS).Update(ctx, rel, metav1.UpdateOptions{})
	if rd := w.Reconcile(ctx); rd.Cleared != 1 || slotOwner(t, cs, 1) != "" {
		t.Fatalf("the release did not lift: %+v", rd)
	}
}

func TestReconcileAbstainsWhenARecordListFails(t *testing.T) {
	c := capJSON("decommission", "urn:krateo:loa:2")
	cs, w := cluster(t, 2, map[string]map[string]string{"alpha": approval(gateJSON(c))})
	w.Reconcile(context.Background())
	cs.PrependReactor("list", "configmaps", func(k8stesting.Action) (bool, runtime.Object, error) { return true, nil, errors.New("boom") })
	rd := w.Reconcile(context.Background())
	if rd.Abstained == "" || rd.Wrote+rd.Cleared != 0 || slotOwner(t, cs, 1) != "alpha/decommission" {
		t.Fatalf("%+v", rd)
	}
}

// A slot that does not exist is a known fact (lost capacity, reported); a slot that cannot be read is not: that round does nothing.
func TestReconcileADeletedSlotCarriesOnButAnUnreadableOneAbstains(t *testing.T) {
	cs, w := cluster(t, 2, map[string]map[string]string{"alpha": approval(gateJSON(capJSON("a", "urn:krateo:loa:2")))})
	_ = cs.AdmissionregistrationV1().ValidatingAdmissionPolicies().Delete(context.Background(), SlotName(2), metav1.DeleteOptions{})
	rd := w.Reconcile(context.Background())
	if rd.Abstained != "" || rd.Wrote != 1 || slotOwner(t, cs, 1) != "alpha/a" || !hasReason(rd.Findings, "SlotMissing") {
		t.Fatalf("a missing slot must be reported and the round must go on: %+v", rd)
	}
	cs2, w2 := cluster(t, 2, map[string]map[string]string{"alpha": approval(gateJSON(capJSON("a", "urn:krateo:loa:2")))})
	cs2.PrependReactor("get", "validatingadmissionpolicies", func(k8stesting.Action) (bool, runtime.Object, error) { return true, nil, errors.New("forbidden") })
	rd = w2.Reconcile(context.Background())
	if rd.Abstained == "" || rd.Wrote != 0 {
		t.Fatalf("an unreadable slot must stop the round: %+v", rd)
	}
}

func TestReconcileInvalidGateWritesNothing(t *testing.T) {
	cs, w := cluster(t, 2, map[string]map[string]string{"alpha": approval(gateJSON(capJSON("a", "urn:krateo:loa:9")))})
	rd := w.Reconcile(context.Background())
	if rd.Wrote != 0 || slotOwner(t, cs, 1) != "" {
		t.Fatalf("%+v", rd)
	}
	if len(rd.Findings) != 0 {
		// invalid with no slot held: nothing to keep, nothing to report in the plan; the event comes from the validity check
		t.Logf("findings: %v", rd.Findings)
	}
}

func TestReleasesLiftAGate(t *testing.T) {
	ctx := context.Background()
	cs, w := cluster(t, 2, map[string]map[string]string{"alpha": approval(gateJSON(capJSON("a", "urn:krateo:loa:2")))})
	w.Reconcile(ctx)
	_ = cs.CoreV1().ConfigMaps(recNS).Delete(ctx, recPrefix+"alpha", metav1.DeleteOptions{})
	rel, _ := cs.CoreV1().ConfigMaps(ownNS).Get(ctx, ReleasesName, metav1.GetOptions{})
	rel.Data = map[string]string{"alpha.a": "retired by decision"}
	_, _ = cs.CoreV1().ConfigMaps(ownNS).Update(ctx, rel, metav1.UpdateOptions{})
	if rd := w.Reconcile(ctx); rd.Cleared != 1 || slotOwner(t, cs, 1) != "" {
		t.Fatalf("%+v", rd)
	}
}

// ---- ownership: a slot filled from another record UID is never overwritten or emptied

func TestPlanForeignSlotIsNeverTouched(t *testing.T) {
	c := capJSON("a", "urn:krateo:loa:2")
	for _, mark := range []string{"uid-other", ""} { // a recreated record (new UID), and a slot with no mark at all
		s := slotsOf("alpha/a")
		s[0].WrittenFrom = mark
		s[0].Print = "something else" // even a drifted foreign slot is not rewritten
		acts, f := Plan(s, []Record{approved("alpha", c)}, true, levels, nil)
		if len(acts) != 0 {
			t.Fatalf("mark %q: a foreign slot was written: %+v", mark, acts)
		}
		if !hasReason(f, SlotForeign) {
			t.Fatalf("mark %q: no ForeignObject finding: %+v", mark, f)
		}
		// the same record without the capability would normally empty it; a foreign slot is not emptied either
		acts, _ = Plan(s, []Record{approved("alpha")}, true, levels, nil)
		if len(acts) != 0 {
			t.Fatalf("mark %q: a foreign slot was emptied: %+v", mark, acts)
		}
	}
}

func TestPlanForeignSlotDoesNotGetASecondCopy(t *testing.T) {
	s := slotsOf("alpha/a", "")
	s[0].WrittenFrom = "uid-other"
	acts, _ := Plan(s, []Record{approved("alpha", capJSON("a", "urn:krateo:loa:2"))}, true, levels, nil)
	if len(acts) != 0 {
		t.Fatalf("the wanted gate was written into a second slot: %+v", acts)
	}
}

func TestPlanReleaseStillClearsAForeignSlot(t *testing.T) {
	s := slotsOf("alpha/a")
	s[0].WrittenFrom = "uid-other"
	acts, _ := Plan(s, []Record{approved("alpha", capJSON("a", "urn:krateo:loa:2"))}, true, levels, map[string]bool{"alpha/a": true})
	if len(acts) != 1 || acts[0].Kind != Clear {
		t.Fatalf("an administrator's release must be the way out: %+v", acts)
	}
}

func TestWriteMarksTheSlotWithTheRecordUID(t *testing.T) {
	acts, _ := Plan(slotsOf(""), []Record{approved("alpha", capJSON("a", "urn:krateo:loa:2"))}, true, levels, nil)
	if len(acts) != 1 || acts[0].UID != "uid-alpha" {
		t.Fatalf("the write must carry the record UID: %+v", acts)
	}
}

func hasReason(fs []Finding, reason string) bool {
	for _, f := range fs {
		if f.Reason == reason {
			return true
		}
	}
	return false
}

// the policy update succeeds and the binding step after it fails: the gate is in force, so it is counted, and the round says why it stopped
func TestPolicyWrittenThenBindingFailsCountsTheWriteAndNamesTheBinding(t *testing.T) {
	ctx := context.Background()
	c := capJSON("decommission", "urn:krateo:loa:2")
	cs, w := cluster(t, 3, map[string]map[string]string{"alpha": approval(gateJSON(c))})
	// every read of a binding works until the policy of slot 1 carries the gate; from then on it fails, so only the step after the policy update breaks
	cs.PrependReactor("get", "validatingadmissionpolicybindings", func(k8stesting.Action) (bool, runtime.Object, error) {
		v, err := cs.Tracker().Get(admv1.SchemeGroupVersion.WithResource("validatingadmissionpolicies"), "", SlotName(1))
		if err == nil {
			if p, ok := v.(*admv1.ValidatingAdmissionPolicy); ok && p.Annotations[AnnOwner] != "" {
				return true, nil, errors.New("the binding read was refused")
			}
		}
		return false, nil, nil
	})
	rd := w.Reconcile(ctx)
	if slotOwner(t, cs, 1) != "alpha/decommission" {
		t.Fatal("the policy was not written; the test does not reach the step after it")
	}
	if rd.Wrote != 1 {
		t.Fatalf("the policy is written and in force, so wrote must be 1: %+v", rd)
	}
	if !strings.Contains(rd.Abstained, "binding") {
		t.Fatalf("the round must name the binding: %+v", rd)
	}
}
