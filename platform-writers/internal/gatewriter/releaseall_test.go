package gatewriter

import (
	"context"
	"errors"
	"strings"
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"
)

func setReleases(t *testing.T, cs *fake.Clientset, data map[string]string) {
	t.Helper()
	ctx := context.Background()
	rel, err := cs.CoreV1().ConfigMaps(ownNS).Get(ctx, ReleasesName, metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	rel.Data = data
	if _, err := cs.CoreV1().ConfigMaps(ownNS).Update(ctx, rel, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
}

func isEmpty(t *testing.T, cs *fake.Clientset, i int) bool {
	t.Helper()
	v, err := cs.AdmissionregistrationV1().ValidatingAdmissionPolicies().Get(context.Background(), SlotName(i), metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	return v.Annotations[AnnOwner] == "" && Print(v.Spec) == Print(EmptySpec())
}

func twoGates() map[string]map[string]string {
	return map[string]map[string]string{"alpha": approval(gateJSON(capJSON("a", "urn:krateo:loa:2"), capJSON("b", "urn:krateo:loa:2")))}
}

func TestReleaseAllEmptiesEverySlotAndWritesNoneUntilTheKeyIsGone(t *testing.T) {
	ctx := context.Background()
	cs, w := cluster(t, 3, twoGates())
	w.Reconcile(ctx)
	if slotOwner(t, cs, 1) == "" || slotOwner(t, cs, 2) == "" {
		t.Fatal("the gates were not written first")
	}
	setReleases(t, cs, map[string]string{ReleaseAllKey: "maintenance"})
	rd := w.Reconcile(ctx)
	if rd.Cleared != 2 || rd.Abstained != "" || !hasReason(rd.Findings, AllReleased) {
		t.Fatalf("%+v", rd)
	}
	for r := 0; r < 2; r++ {
		if rd = w.Reconcile(ctx); rd.Wrote != 0 || rd.Cleared != 0 {
			t.Fatalf("a later round changed something: %+v", rd)
		}
	}
	for i := 1; i <= 3; i++ {
		if !isEmpty(t, cs, i) {
			t.Fatalf("slot %d is not empty", i)
		}
	}
	if st := statusOf(t, cs); st["allReleased"] != "maintenance" || st["used"] != float64(0) {
		t.Fatalf("status: %v", st)
	}
	setReleases(t, cs, nil)
	if rd = w.Reconcile(ctx); rd.Wrote != 2 {
		t.Fatalf("the approved gates must come back: %+v", rd)
	}
	if st := statusOf(t, cs); st["allReleased"] != "" {
		t.Fatalf("status: %v", st)
	}
}

func TestReleaseAllWithoutAReasonReleasesNothingAndIsReported(t *testing.T) {
	ctx := context.Background()
	cs, w := cluster(t, 3, twoGates())
	w.Reconcile(ctx)
	for _, v := range []string{"", " \n"} {
		setReleases(t, cs, map[string]string{ReleaseAllKey: v})
		rd := w.Reconcile(ctx)
		if rd.Cleared != 0 || rd.AllReleased != "" || !hasReason(rd.Findings, AllNoReason) || slotOwner(t, cs, 1) == "" {
			t.Fatalf("%q: %+v", v, rd)
		}
	}
	// a key that only looks like it is no release of every gate
	for _, k := range []string{"All", "ALL", "all.gates"} {
		setReleases(t, cs, map[string]string{k: "x"})
		if rd := w.Reconcile(ctx); rd.Cleared != 0 || rd.AllReleased != "" {
			t.Fatalf("%q: %+v", k, rd)
		}
	}
}

func TestReleaseAllWorksWhileTheRecordsCannotBeRead(t *testing.T) {
	ctx := context.Background()
	cs, w := cluster(t, 3, twoGates())
	w.Reconcile(ctx)
	setReleases(t, cs, map[string]string{ReleaseAllKey: "maintenance"})
	cs.PrependReactor("list", "configmaps", func(k8stesting.Action) (bool, runtime.Object, error) { return true, nil, errors.New("no") })
	if rd := w.Reconcile(ctx); rd.Cleared != 2 || rd.Abstained != "" {
		t.Fatalf("%+v", rd)
	}
}

func TestPlanReleaseAllEmptiesForeignAndHandMadeRulesAndLeavesMissingSlots(t *testing.T) {
	s := slotsOf("alpha/a", "", "", "")
	s[0].WrittenFrom = "another-uid"
	s[1].Print = "a rule made by hand"
	s[2].Missing = "policy"
	s[3].BindingChanged = true
	acts, finds := PlanReleaseAll(s, "r")
	if kinds(acts) != "clear:krateo-bp-gate-slot-01:alpha/a,clear:krateo-bp-gate-slot-02:,bind:krateo-bp-gate-slot-04:" {
		t.Fatalf("%s", kinds(acts))
	}
	if !hasReason(finds, SlotMissing) || !hasReason(finds, BindingDrift) || !hasReason(finds, AllReleased) {
		t.Fatalf("%+v", finds)
	}
}

func TestReleaseOfAGateWhoseRecordNameHasADot(t *testing.T) {
	ctx := context.Background()
	cs, w := cluster(t, 2, map[string]map[string]string{"alpha.v2": approval(gateJSON(capJSON("a", "urn:krateo:loa:2")))})
	w.Reconcile(ctx)
	if slotOwner(t, cs, 1) != "alpha.v2/a" {
		t.Fatalf("owner %q", slotOwner(t, cs, 1))
	}
	setReleases(t, cs, map[string]string{"alpha.v2.a": "retired"})
	if rd := w.Reconcile(ctx); rd.Cleared != 1 || slotOwner(t, cs, 1) != "" {
		t.Fatalf("%+v", rd)
	}
}

func TestTheReasonIsOneLine(t *testing.T) {
	for in, want := range map[string]string{" a\nb\r\n\tc ": "a b c", "a\x00b\u2028c": "a b c", "\n\u2029": ""} {
		if got := cleanReason(in); got != want {
			t.Fatalf("%q: %q", in, got)
		}
	}
}

func TestTheStatusSaysSinceWhenEveryGateIsReleased(t *testing.T) {
	ctx := context.Background()
	cs, w := cluster(t, 1, nil)
	setReleases(t, cs, map[string]string{ReleaseAllKey: "r"})
	w.Reconcile(ctx)
	if s, _ := statusOf(t, cs)["allReleasedSince"].(string); s == "" {
		t.Fatal("no time")
	}
	// an earlier start is kept, by a new program too
	cm, _ := cs.CoreV1().ConfigMaps(ownNS).Get(ctx, StatusName, metav1.GetOptions{})
	cm.Data["status"] = `{"allReleasedSince":"2026-01-01T00:00:00Z"}`
	_, _ = cs.CoreV1().ConfigMaps(ownNS).Update(ctx, cm, metav1.UpdateOptions{})
	w.Reconcile(ctx)
	if s := statusOf(t, cs)["allReleasedSince"]; s != "2026-01-01T00:00:00Z" {
		t.Fatalf("%v", s)
	}
	setReleases(t, cs, nil)
	w.Reconcile(ctx)
	if s := statusOf(t, cs)["allReleasedSince"]; s != "" {
		t.Fatalf("%v", s)
	}
}

func TestALongReasonIsCutToWholeCharacters(t *testing.T) {
	ctx := context.Background()
	cs, w := cluster(t, 1, nil)
	setReleases(t, cs, map[string]string{ReleaseAllKey: strings.Repeat("é", 500)})
	if rd := w.Reconcile(ctx); rd.AllReleased != strings.Repeat("é", maxReason) {
		t.Fatalf("%d characters", len([]rune(rd.AllReleased)))
	}
}

// A slot emptied by hand while its gate is released stays empty; without the release the program puts the rule back.
func TestASlotEmptiedByHandStaysEmptyOnlyWithARelease(t *testing.T) {
	ctx := context.Background()
	for _, released := range []bool{true, false} {
		cs, w := cluster(t, 1, map[string]map[string]string{"alpha": approval(gateJSON(capJSON("a", "urn:krateo:loa:2")))})
		w.Reconcile(ctx)
		if released {
			setReleases(t, cs, map[string]string{"alpha.a": "wrong rule"})
		}
		api := cs.AdmissionregistrationV1().ValidatingAdmissionPolicies()
		v, _ := api.Get(ctx, SlotName(1), metav1.GetOptions{})
		v.Spec.MatchConstraints.ResourceRules = EmptySpec().MatchConstraints.ResourceRules
		_, _ = api.Update(ctx, v, metav1.UpdateOptions{})
		w.Reconcile(ctx)
		w.Reconcile(ctx)
		if isEmpty(t, cs, 1) != released {
			t.Fatalf("released=%v: owner %q", released, slotOwner(t, cs, 1))
		}
	}
}
