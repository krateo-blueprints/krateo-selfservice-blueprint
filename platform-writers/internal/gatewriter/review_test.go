package gatewriter

import (
	"context"
	"encoding/json"
	"errors"
	"testing"

	admv1 "k8s.io/api/admissionregistration/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"
	"k8s.io/utils/ptr"
)

// 1. A gate that is released while its record is still approved stays released: it is not written into another free slot in the same round, nor later.
func TestPlanReleasedGateOfAnApprovedRecordIsNotWrittenElsewhere(t *testing.T) {
	c := capJSON("a", "urn:krateo:loa:2")
	acts, finds := Plan(slotsOf("alpha/a", ""), []Record{approved("alpha", c)}, true, levels, map[string]bool{"alpha/a": true})
	if kinds(acts) != "clear:krateo-bp-gate-slot-01:alpha/a" {
		t.Fatalf("the release must only clear: %s", kinds(acts))
	}
	if !hasReason(finds, "Released") {
		t.Fatalf("a release must be reported: %+v", finds)
	}
	// and when the slot is already empty and the record still approves the gate, nothing is written
	acts, _ = Plan(slotsOf("", ""), []Record{approved("alpha", c)}, true, levels, map[string]bool{"alpha/a": true})
	if kinds(acts) != "" {
		t.Fatalf("a released gate was written again: %s", kinds(acts))
	}
}

func TestReconcileReleaseOfAnApprovedGateTakesEffect(t *testing.T) {
	ctx := context.Background()
	cs, w := cluster(t, 3, map[string]map[string]string{"alpha": approval(gateJSON(capJSON("a", "urn:krateo:loa:2")))})
	w.Reconcile(ctx)
	rel, _ := cs.CoreV1().ConfigMaps(ownNS).Get(ctx, ReleasesName, metav1.GetOptions{})
	rel.Data = map[string]string{"alpha.a": "released"}
	_, _ = cs.CoreV1().ConfigMaps(ownNS).Update(ctx, rel, metav1.UpdateOptions{})
	for i := 0; i < 3; i++ {
		w.Reconcile(ctx)
		for s := 1; s <= 3; s++ {
			if o := slotOwner(t, cs, s); o != "" {
				t.Fatalf("round %d: slot %d holds %q although the gate was released", i, s, o)
			}
		}
	}
}

// 2. The status is written on every path, with the time since which rounds abstain.
func statusOf(t *testing.T, cs *fake.Clientset) map[string]any {
	t.Helper()
	cm, err := cs.CoreV1().ConfigMaps(ownNS).Get(context.Background(), StatusName, metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	if err := json.Unmarshal([]byte(cm.Data["status"]), &m); err != nil {
		t.Fatalf("no status written: %v", err)
	}
	return m
}

func TestStatusIsWrittenWhenARoundAbstains(t *testing.T) {
	cs, w := cluster(t, 2, map[string]map[string]string{"alpha": approval(gateJSON(capJSON("a", "urn:krateo:loa:2")))})
	w.Reconcile(context.Background())
	if m := statusOf(t, cs); m["abstained"] != "" || m["abstainingSince"] != nil && m["abstainingSince"] != "" {
		t.Fatalf("a good round: %+v", m)
	}
	cs.PrependReactor("list", "configmaps", func(k8stesting.Action) (bool, runtime.Object, error) { return true, nil, errors.New("boom") })
	w.Reconcile(context.Background())
	m := statusOf(t, cs)
	since, _ := m["abstainingSince"].(string)
	if m["abstained"] == "" || since == "" {
		t.Fatalf("an abstaining round must be in the status with its start: %+v", m)
	}
	w.Reconcile(context.Background())
	if m2 := statusOf(t, cs); m2["abstainingSince"] != since {
		t.Fatalf("the start of the abstaining moved: %v then %v", since, m2["abstainingSince"])
	}
}

// 3. The binding is compared every round, put back and reported.
func TestBindingChangedByHandIsPutBackAndReported(t *testing.T) {
	ctx := context.Background()
	cs, w := cluster(t, 2, map[string]map[string]string{"alpha": approval(gateJSON(capJSON("a", "urn:krateo:loa:2")))})
	w.Reconcile(ctx)
	for name, edit := range map[string]func(b *admv1.ValidatingAdmissionPolicyBinding){
		"audit only": func(b *admv1.ValidatingAdmissionPolicyBinding) {
			b.Spec.ValidationActions = []admv1.ValidationAction{admv1.Audit}
		},
		"a namespace selector": func(b *admv1.ValidatingAdmissionPolicyBinding) {
			b.Spec.MatchResources = &admv1.MatchResources{NamespaceSelector: &metav1.LabelSelector{MatchLabels: map[string]string{"x": "y"}}}
		},
		"a param ref": func(b *admv1.ValidatingAdmissionPolicyBinding) {
			b.Spec.ParamRef = &admv1.ParamRef{Name: "p", ParameterNotFoundAction: ptr.To(admv1.AllowAction)}
		},
	} {
		b, _ := cs.AdmissionregistrationV1().ValidatingAdmissionPolicyBindings().Get(ctx, SlotName(1), metav1.GetOptions{})
		edit(b)
		_, _ = cs.AdmissionregistrationV1().ValidatingAdmissionPolicyBindings().Update(ctx, b, metav1.UpdateOptions{})
		rd := w.Reconcile(ctx)
		b, _ = cs.AdmissionregistrationV1().ValidatingAdmissionPolicyBindings().Get(ctx, SlotName(1), metav1.GetOptions{})
		if len(b.Spec.ValidationActions) != 1 || b.Spec.ValidationActions[0] != admv1.Deny || b.Spec.MatchResources != nil || b.Spec.ParamRef != nil {
			t.Fatalf("%s: the binding was not put back: %+v", name, b.Spec)
		}
		if !hasReason(rd.Findings, "BindingChangedByHand") {
			t.Fatalf("%s: not reported: %+v", name, rd.Findings)
		}
		if rd2 := w.Reconcile(ctx); hasReason(rd2.Findings, "BindingChangedByHand") || rd2.Wrote != 0 {
			t.Fatalf("%s: not idempotent: %+v", name, rd2)
		}
	}
}

// 4. A free slot that holds a rule is not emptied before the gate it should hold is written.
func TestPlanFreeSlotHoldingAWantedGateGetsItsOwnerBack(t *testing.T) {
	c := capJSON("a", "urn:krateo:loa:2")
	s := slotsOf("", "")
	s[0].Print = Print(SpecFor(levels[c.ACR], c))
	acts, _ := Plan(s, []Record{approved("alpha", c)}, true, levels, nil)
	if kinds(acts) != "write:krateo-bp-gate-slot-01:alpha/a" {
		t.Fatalf("the owner should be put back on the slot that already holds its rule: %s", kinds(acts))
	}
}

func TestPlanFreeSlotHoldingARuleIsEmptiedAfterTheMissingGateIsWritten(t *testing.T) {
	c := capJSON("a", "urn:krateo:loa:2")
	s := slotsOf("", "")
	s[0].Print = "something"
	acts, _ := Plan(s, []Record{approved("alpha", c)}, true, levels, nil)
	if kinds(acts) != "write:krateo-bp-gate-slot-02:alpha/a,clear:krateo-bp-gate-slot-01:" {
		t.Fatalf("write first, then empty: %s", kinds(acts))
	}
}

// A deleted slot does not stop the round: the others are read, the gate is written into a free one, the status says how many are missing.
func TestReconcileWithADeletedSlotCarriesOn(t *testing.T) {
	ctx := context.Background()
	cs, w := cluster(t, 3, map[string]map[string]string{"alpha": approval(gateJSON(capJSON("a", "urn:krateo:loa:2")))})
	w.Reconcile(ctx)
	if slotOwner(t, cs, 1) != "alpha/a" {
		t.Fatalf("setup: %q", slotOwner(t, cs, 1))
	}
	if err := cs.AdmissionregistrationV1().ValidatingAdmissionPolicies().Delete(ctx, SlotName(1), metav1.DeleteOptions{}); err != nil {
		t.Fatal(err)
	}
	rd := w.Reconcile(ctx)
	if rd.Abstained != "" || rd.Wrote != 1 {
		t.Fatalf("the round must carry on and write the gate again: %+v", rd)
	}
	if slotOwner(t, cs, 2) != "alpha/a" {
		t.Fatalf("the gate is not back: slot 2 holds %q", slotOwner(t, cs, 2))
	}
	m := statusOf(t, cs)
	if m["missing"] != float64(1) || m["abstained"] != "" {
		t.Fatalf("%+v", m)
	}
}
