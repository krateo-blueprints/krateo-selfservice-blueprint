package gatewriter

import "testing"

func TestPlanBindingChangedIsRepairedEveryRound(t *testing.T) {
	s := slotsOf("", "")
	s[1].BindingChanged = true
	acts, finds := Plan(s, nil, true, levels, nil)
	if kinds(acts) != "bind:krateo-bp-gate-slot-02:" || !hasReason(finds, "BindingChangedByHand") {
		t.Fatalf("%s %+v", kinds(acts), finds)
	}
}
