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
	for _, s := range slots {
		if s.Owner == "" {
			if s.Print != emptyPrint {
				finds = append(finds, Finding{Reason: SlotDrift, Detail: s.Name + " is free but holds a rule"})
				release(s.Name, "")
			}
			continue
		}
		rec := SplitOwner(s.Owner)
		r, known := byName[rec]
		c, want := desired[s.Owner]
		switch {
		case released[s.Owner]:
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
		if !placed[o] {
			owners = append(owners, o)
		}
	}
	sort.Strings(owners)
	free := []string{}
	for _, s := range slots {
		if s.Owner == "" && !cleared[s.Name] {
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
	return acts, finds
}
