package gatewriter

import (
	"context"
	"encoding/json"
	"fmt"
	"regexp"
	"sort"
	"strings"
	"time"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/dynamic"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/record"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/serve"
)

// The report for approvers (docs/gate-writer.md, The report for approvers): one object that says which critical actions are in force. The gate-writer-crd chart
// ships the kind and the approvers' right to read it; the gate-writer chart creates the object; the program writes its status after every round and nothing else.
const (
	ReportName      = "critical-actions"
	ReportNamespace = "krateo-system"

	// what an approval declares
	DeclUsable      = "Usable"
	DeclUnusable    = "Unusable"    // approved, and the declaration cannot be used
	DeclNotApproved = "NotApproved" // no approval, and a slot still holds a rule of this record
	DeclRecordGone  = "RecordGone"  // no record, and a slot still holds a rule of it

	// only ActInForce means that the platform refuses the action
	ActInForce   = "InForce"       // this round read the slot: it holds exactly the rule of this approval, and the fixed binding
	ActPending   = "Pending"       // written or put right in this round; the next one reads it
	ActReleased  = "Released"      // an administrator released it
	ActSlotsFull = "SlotsFull"     // there is no free slot
	ActForeign   = "ForeignObject" // the slot holds the rule of another record with this name
	ActEarlier   = "EarlierRule"   // a rule from an earlier approval, and no usable approval behind it
	ActUnknown   = "Unknown"

	maxReportRecords = 500 // as in the kind's schema; a list that is longer is cut, and the report is then not complete
	maxReportActions = 100
)

// ReportResource is the kind's resource.
var ReportResource = schema.GroupVersionResource{Group: "blueprints.krateo.io", Version: "v1alpha1", Resource: "criticalactionreports"}

// Report is the setting of the report; nil on the Writer switches it off.
type Report struct {
	Client dynamic.Interface
	Now    func() time.Time
}

// ReportStatus is the object's status. It holds no text a person typed, no person, no group, no level and no slot.
type ReportStatus struct {
	StartedAt   string         `json:"startedAt"`
	EndedAt     string         `json:"endedAt"`
	Complete    bool           `json:"complete"`
	AllReleased bool           `json:"allReleased"`
	Records     []ReportRecord `json:"records"`
}

// ReportRecord is one blueprint record.
type ReportRecord struct {
	Name           string         `json:"name"`
	ApprovedDigest string         `json:"approvedDigest,omitempty"`
	Declaration    string         `json:"declaration"`
	Actions        []ReportAction `json:"actions"`
}

// ReportAction is one critical action.
type ReportAction struct {
	Name  string `json:"name"`
	State string `json:"state"`
}

// seen is what a round read and decided, kept for the report.
type seen struct {
	slots    []Slot
	records  []Record
	listed   bool // the records were read
	released Releases
	acts     []Action
	finds    []Finding
}

var (
	reportNameRe = regexp.MustCompile(`^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$`)
	digestRe     = regexp.MustCompile(`^sha256:[0-9a-f]{64}$`)
)

// buildReport says what this round knows. complete is false when the round did not read and write everything it had to, and then no action has a state but Unknown:
// nothing of an earlier round is repeated.
func buildReport(s seen, levels Levels, complete bool) ([]ReportRecord, bool) {
	out := []ReportRecord{}
	if !s.listed {
		return out, false
	}
	known := map[string]Record{}
	for _, r := range s.records {
		known[r.Name] = r
	}
	// the actions a slot names, by record: they are listed for a record that has no usable approval
	held := map[string]map[string]bool{}
	for _, sl := range s.slots {
		if sl.Missing != "" || sl.Owner == "" {
			continue
		}
		rec, action, _ := strings.Cut(sl.Owner, "/")
		if !validName(rec, 253) || !capRe.MatchString(action) || len(action) > maxNameBytes {
			complete = false // an owner nobody can have written but by hand; it is not repeated here
			continue
		}
		if held[rec] == nil {
			held[rec] = map[string]bool{}
		}
		held[rec][action] = true
	}
	names := map[string]bool{}
	for n := range held {
		names[n] = true
	}
	for n := range known {
		names[n] = true
	}
	for _, n := range sortedKeys(names) {
		r, ok := known[n]
		rr := ReportRecord{Name: n, Actions: []ReportAction{}}
		switch {
		case !ok:
			rr.Declaration = DeclRecordGone
		case r.State == StateApproved:
			rr.Declaration = DeclUsable
		case r.State == StateInvalid:
			rr.Declaration = DeclUnusable
		case len(held[n]) == 0:
			continue // a submission that waits is nobody's business here
		default:
			rr.Declaration = DeclNotApproved
		}
		if !validName(n, 253) {
			complete = false
			continue
		}
		if ok && r.State != StateUnapproved && digestRe.MatchString(r.Digest) {
			rr.ApprovedDigest = r.Digest
		}
		if rr.Declaration == DeclUsable {
			caps := append([]Capability(nil), r.Caps...)
			sort.Slice(caps, func(i, j int) bool { return caps[i].Capability < caps[j].Capability })
			for i := range caps {
				rr.Actions = append(rr.Actions, ReportAction{caps[i].Capability, s.state(Owner(n, caps[i].Capability), r, ok, &caps[i], levels)})
			}
		} else {
			for _, a := range sortedKeys(held[n]) {
				rr.Actions = append(rr.Actions, ReportAction{a, s.state(Owner(n, a), r, ok, nil, levels)})
			}
		}
		if len(rr.Actions) > maxReportActions {
			rr.Actions, complete = rr.Actions[:maxReportActions], false
		}
		out = append(out, rr)
	}
	if len(out) > maxReportRecords {
		out, complete = out[:maxReportRecords], false
	}
	if !complete {
		for i := range out {
			for j := range out[i].Actions {
				out[i].Actions[j].State = ActUnknown
			}
		}
	}
	return out, complete
}

// state is the state of one action. want is its approved declaration; nil: there is no usable one.
func (s seen) state(owner string, r Record, known bool, want *Capability, levels Levels) string {
	if s.released.All != "" || s.released.Gates[owner] {
		return ActReleased
	}
	changed := map[string]bool{} // the slots this round wrote to: what it read there no longer counts
	written := false
	for _, a := range s.acts {
		changed[a.Slot] = true
		written = written || a.Kind == Write && a.Owner == owner
	}
	state := ""
	for _, sl := range s.slots {
		if sl.Missing != "" || sl.Owner != owner {
			continue
		}
		now := ActUnknown
		switch {
		case known && record.CheckOwnership(map[string]string{record.WrittenFrom: sl.WrittenFrom}, &record.Record{UID: r.UID}) == record.ReasonForeignObject:
			now = ActForeign
		case changed[sl.Name]:
			now = ActPending
		case want != nil && sl.Print == Print(SpecFor(levels[want.ACR], *want)):
			return ActInForce
		case want == nil && sl.Want != "" && sl.Print == sl.Want:
			now = ActEarlier
		}
		if state == "" {
			state = now
		}
	}
	switch {
	case state != "":
		return state
	case written:
		return ActPending
	}
	for _, f := range s.finds {
		if f.Reason == SlotsFull && f.Owner == owner {
			return ActSlotsFull
		}
	}
	return ActUnknown
}

func validName(s string, most int) bool { return len(s) <= most && reportNameRe.MatchString(s) }

func sortedKeys(m map[string]bool) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

// writeReport writes the status of the report, in every round, also when nothing changed. The object is the chart's: one that is missing is not created.
func (w *Writer) writeReport(ctx context.Context, started, ended time.Time, rd Round) error {
	records, complete := buildReport(rd.seen, w.Levels, rd.Abstained == "")
	b, err := json.Marshal(ReportStatus{StartedAt: started.UTC().Format(time.RFC3339), EndedAt: ended.UTC().Format(time.RFC3339),
		Complete: complete, AllReleased: rd.AllReleased != "", Records: records})
	if err != nil {
		return err
	}
	var status map[string]any
	if err := json.Unmarshal(b, &status); err != nil {
		return err
	}
	api := w.Report.Client.Resource(ReportResource).Namespace(ReportNamespace)
	obj, err := api.Get(ctx, ReportName, metav1.GetOptions{})
	if err != nil {
		return fmt.Errorf("read the report: %w", err)
	}
	obj.Object["status"] = status
	// Strict: a field the kind does not know is refused, not dropped
	if _, err := api.UpdateStatus(ctx, obj, metav1.UpdateOptions{FieldValidation: metav1.FieldValidationStrict}); err != nil {
		return fmt.Errorf("write the report: %w", err)
	}
	return nil
}

// reportRound writes the report and keeps a failure for the next status. It never changes a gate.
func (w *Writer) reportRound(ctx context.Context, started, ended time.Time, rd Round) {
	w.lastReportError = ""
	if err := w.writeReport(ctx, started, ended, rd); err != nil {
		w.lastReportError = err.Error()
		serve.Log("warn", "the report for approvers was not written", "why", w.lastReportError)
	}
}
