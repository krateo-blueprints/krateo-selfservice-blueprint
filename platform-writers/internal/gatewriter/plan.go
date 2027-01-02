package gatewriter

import (
	"sort"
	"strings"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/record"
)

// Owner is the identity of a gate in a slot: "<record>/<capability>".
func Owner(record, capability string) string { return record + "/" + capability }

// SplitOwner returns the record part of an owner.
func SplitOwner(o string) (record string) {
	if i := strings.Index(o, "/"); i >= 0 {
		return o[:i]
	}
	return o
}

// Slot is the current state of one slot as read from the API server.
type Slot struct {
	Name  string
	Owner string // empty: free
	Print string // fingerprint of the live spec (computed from the live object, not read from the annotation)
	Want  string // fingerprint the writer last wrote (the annotation); empty if free
	// WrittenFrom is the mark record.WrittenFrom: the UID of the record the slot was filled from.
	WrittenFrom string
	// BindingChanged: the slot's binding is not the fixed one (Deny, no parameters, no selector).
	BindingChanged bool
	// Missing: the slot's policy or its binding does not exist ("policy" or "binding"). The program cannot create one; the slot is lost capacity,
	// reported, never used, and a gate that was in it is written into a free slot like any gate that is not placed.
	Missing string
}

// Record is what the plan needs to know of one record.
type Record struct {
	Name string
	UID  string
	// State: Approved with a readable, valid gate (Caps is the full list, possibly empty = explicit withdrawal of every gate);
	// Invalid: an approval exists but its declaration cannot be used; keep what is there;
	// Unapproved: no approval is written; keep what is there.
	State string
	Caps  []Capability
	Err   string
	// Digest is the approved digest, only reported (report.go).
	Digest string
}

const (
	StateApproved   = "approved"
	StateInvalid    = "invalid"
	StateUnapproved = "unapproved"
)

// ActionKind says what the writer does to a slot.
type ActionKind string

const (
	Write ActionKind = "write" // fill a free slot, or rewrite a slot whose content differs from its owner's declaration
	Clear ActionKind = "clear" // empty a slot: an approval WITHOUT this capability, or an explicit release
	Bind  ActionKind = "bind"  // put the slot's binding back to the fixed one
)

// Action is one change to one slot.
type Action struct {
	Kind  ActionKind
	Slot  string
	Owner string
	Cap   Capability
	Level Level
	UID   string // the UID of the owning record, written as the mark record.WrittenFrom
}

// Finding is something to report, never to act on.
type Finding struct {
	Reason string // KeptRecordGone, KeptUnapproved, KeptInvalid, SlotsFull, SlotDrift, SlotUnknownOwner
	Owner  string
	Record string
	Detail string
}

const (
	KeptRecordGone = "RecordGone"
	KeptUnapproved = "NoApproval"
	KeptInvalid    = "InvalidGate"
	SlotsFull      = "SlotsFull"
	SlotForeign    = "ForeignObject" // the slot is filled from another record UID (or has no mark): never overwritten, never emptied
	SlotDrift      = "SlotChangedByHand"
	BindingDrift   = "BindingChangedByHand"
	SlotMissing    = "SlotMissing"             // a slot's policy or binding does not exist: only the chart creates it again (a roll or any change of its values)
	Released       = "Released"                // an administrator's release is in force for this gate
	AllReleased    = "AllReleased"             // an administrator released every gate: all slots are empty and none is filled
	AllNoReason    = "ReleaseAllWithoutReason" // the key that releases every gate has no reason: it is not followed
)

// Plan decides what to do. It is pure: the same input gives the same output, and it never lifts a gate for any reason but the two explicit ones:
// an approval of the same record without that capability, or an owner named in released (a decision of an administrator).
//
//	slots    the state of every slot, in order
//	records  every record that could be read (a record that could not be read is not in the list and is NOT treated as gone: the caller abstains)
//	listed   whether the list of records is complete; if false, nothing is cleared and nothing is reported as gone
//	released owners an administrator released explicitly
func Plan(slots []Slot, records []Record, listed bool, levels Levels, released map[string]bool) ([]Action, []Finding) {
	var acts []Action
	var finds []Finding
	byName := map[string]Record{}
	for _, r := range records {
		byName[r.Name] = r
	}
	desired := map[string]Capability{} // owner -> capability, from approved records only
	uidOf := map[string]string{}
	for _, r := range records {
		if r.State != StateApproved {
			continue
		}
		for _, c := range r.Caps {
			desired[Owner(r.Name, c.Capability)] = c
			uidOf[Owner(r.Name, c.Capability)] = r.UID
		}
	}
	placed := map[string]bool{}
	cleared := map[string]bool{}
	release := func(slot, owner string) {
		acts = append(acts, Action{Kind: Clear, Slot: slot, Owner: owner})
		cleared[slot] = true // the slot is used again only after the next read shows it free
	}
	emptyPrint := Print(EmptySpec())
	var dirty []Slot // free slots that hold a rule: emptied only after the gates that are missing have been written
	for _, s := range slots {
		if s.Missing != "" {
			finds = append(finds, Finding{Reason: SlotMissing, Detail: s.Name + " has no " + s.Missing})
			continue
		}
		if s.BindingChanged {
			finds = append(finds, Finding{Reason: BindingDrift, Detail: s.Name})
			acts = append(acts, Action{Kind: Bind, Slot: s.Name})
		}
		if s.Owner == "" {
			if s.Print != emptyPrint {
				dirty = append(dirty, s)
			}
			continue
		}
		rec := SplitOwner(s.Owner)
		r, known := byName[rec]
		c, want := desired[s.Owner]
		switch {
		case released[s.Owner]:
			finds = append(finds, Finding{Reason: Released, Owner: s.Owner, Record: rec})
			release(s.Name, s.Owner)
		case known && record.CheckOwnership(map[string]string{record.WrittenFrom: s.WrittenFrom}, &record.Record{UID: r.UID}) == record.ReasonForeignObject:
			// the ownership check runs before every write and every removal: this slot is not this record's. An owner that is wanted is
			// counted as placed, so it is not written into a second slot. An administrator's release (above) is the way out.
			placed[s.Owner] = true
			finds = append(finds, Finding{Reason: SlotForeign, Owner: s.Owner, Record: rec, Detail: s.Name + " is not marked with this record's UID"})
		case want:
			placed[s.Owner] = true
			lv := levels[c.ACR]
			if dp := Print(SpecFor(lv, c)); s.Print != dp {
				if s.Want != "" && s.Print != s.Want {
					finds = append(finds, Finding{Reason: SlotDrift, Owner: s.Owner, Record: rec, Detail: s.Name})
				}
				acts = append(acts, Action{Kind: Write, Slot: s.Name, Owner: s.Owner, Cap: c, Level: lv, UID: uidOf[s.Owner]})
			}
		case known && r.State == StateApproved:
			// an approval of this record without this capability: the explicit way a gate is lifted
			release(s.Name, s.Owner)
		case known && r.State == StateInvalid:
			finds = append(finds, Finding{Reason: KeptInvalid, Owner: s.Owner, Record: rec, Detail: r.Err})
		case known:
			finds = append(finds, Finding{Reason: KeptUnapproved, Owner: s.Owner, Record: rec})
		case listed:
			finds = append(finds, Finding{Reason: KeptRecordGone, Owner: s.Owner, Record: rec})
		}
	}
	var owners []string
	for o := range desired {
		if released[o] {
			// the gate is lifted by an administrator's decision: it is not written again, in this slot or another
			if !placed[o] {
				finds = append(finds, Finding{Reason: Released, Owner: o, Record: SplitOwner(o)})
			}
			continue
		}
		if !placed[o] {
			owners = append(owners, o)
		}
	}
	sort.Strings(owners)
	// A free slot that already holds the rule of a wanted gate gets its owner back: one write, no gap.
	var stillDirty []Slot
	for _, s := range dirty {
		taken := ""
		for _, o := range owners {
			c := desired[o]
			if s.Print == Print(SpecFor(levels[c.ACR], c)) {
				taken = o
				break
			}
		}
		if taken == "" {
			stillDirty = append(stillDirty, s)
			continue
		}
		c := desired[taken]
		acts = append(acts, Action{Kind: Write, Slot: s.Name, Owner: taken, Cap: c, Level: levels[c.ACR], UID: uidOf[taken]})
		placed[taken] = true
	}
	rest := owners[:0:0]
	for _, o := range owners {
		if !placed[o] {
			rest = append(rest, o)
		}
	}
	owners = rest
	free := []string{}
	for _, s := range slots {
		if s.Missing == "" && s.Owner == "" && !cleared[s.Name] && !isDirty(stillDirty, s.Name) && !isDirty(dirty, s.Name) {
			free = append(free, s.Name)
		}
	}
	for _, o := range owners {
		c := desired[o]
		if len(free) == 0 {
			finds = append(finds, Finding{Reason: SlotsFull, Owner: o, Record: SplitOwner(o)})
			continue
		}
		acts = append(acts, Action{Kind: Write, Slot: free[0], Owner: o, Cap: c, Level: levels[c.ACR], UID: uidOf[o]})
		free = free[1:]
	}
	// the free slots that hold a rule nobody wants are emptied last: the gates they stand beside are already written
	for _, s := range stillDirty {
		finds = append(finds, Finding{Reason: SlotDrift, Detail: s.Name + " is free but holds a rule"})
		release(s.Name, "")
	}
	return acts, finds
}

// PlanReleaseAll empties every slot and writes none: an administrator released every gate at once. It looks at no record, so it works while the records
// cannot be read. A slot that is already empty is left alone; its binding is still put back.
func PlanReleaseAll(slots []Slot, reason string) ([]Action, []Finding) {
	var acts []Action
	finds := []Finding{{Reason: AllReleased, Detail: "every gate is released: " + reason}}
	emptyPrint := Print(EmptySpec())
	for _, s := range slots {
		switch {
		case s.Missing != "":
			finds = append(finds, Finding{Reason: SlotMissing, Detail: s.Name + " has no " + s.Missing})
		case s.Owner != "" || s.Print != emptyPrint:
			acts = append(acts, Action{Kind: Clear, Slot: s.Name, Owner: s.Owner}) // puts the binding back too, after the rule is gone
		case s.BindingChanged:
			finds = append(finds, Finding{Reason: BindingDrift, Detail: s.Name})
			acts = append(acts, Action{Kind: Bind, Slot: s.Name})
		}
	}
	return acts, finds
}

func isDirty(ss []Slot, name string) bool {
	for _, s := range ss {
		if s.Name == name {
			return true
		}
	}
	return false
}
