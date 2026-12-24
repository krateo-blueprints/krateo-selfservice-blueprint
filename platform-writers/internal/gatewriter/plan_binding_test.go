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

// A slot whose policy or binding was deleted is lost capacity: reported, never written to, and a gate that was in it is written into a free slot.
func TestPlanMissingSlotIsReportedAndItsGateWrittenElsewhere(t *testing.T) {
	c := capJSON("a", "urn:krateo:loa:2")
	s := slotsOf("", "", "")
	s[0] = Slot{Name: SlotName(1), Missing: "policy"} // the slot that held alpha/a is gone
	acts, finds := Plan(s, []Record{approved("alpha", c)}, true, levels, nil)
	if kinds(acts) != "write:krateo-bp-gate-slot-02:alpha/a" || !hasReason(finds, "SlotMissing") {
		t.Fatalf("%s %+v", kinds(acts), finds)
	}
	// a slot with its policy but no binding is not in force either: not used, not counted as placed
	s = slotsOf("alpha/a", "")
	s[0].Missing = "binding"
	acts, finds = Plan(s, []Record{approved("alpha", c)}, true, levels, nil)
	if kinds(acts) != "write:krateo-bp-gate-slot-02:alpha/a" || !hasReason(finds, "SlotMissing") {
		t.Fatalf("%s %+v", kinds(acts), finds)
	}
	// only missing slots: nothing to write, reported as full
	acts, finds = Plan([]Slot{{Name: SlotName(1), Missing: "policy"}}, []Record{approved("alpha", c)}, true, levels, nil)
	if kinds(acts) != "" || !hasReason(finds, "SlotsFull") {
		t.Fatalf("%s %+v", kinds(acts), finds)
	}
}
