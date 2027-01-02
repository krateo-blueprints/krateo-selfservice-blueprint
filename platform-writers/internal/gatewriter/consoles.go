package gatewriter

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"sort"
	"strings"
	"time"

	admv1 "k8s.io/api/admissionregistration/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/record"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/serve"
)

// The level at which a blueprint's console asks for a second factor, and whether this platform shows it to be in force (docs/gate-writer.md, The levels of
// the consoles). The chart creates the ConfigMap; the program updates it. `mark` comes from the approved record alone and `enforced` from the console reports,
// the rule for who may write one, and the list of the customers that have the console. `applies` says whether the selfservice chart acts on the mark.
const (
	LevelsName        = "blueprint-console-levels"
	ReportsPolicyName = "krateo-console-reports-writers"

	EnforcedYes         = "yes"
	EnforcedNo          = "no"
	EnforcedPending     = "pending"
	EnforcedNotVerified = "notVerified"

	// MarkNone says that the approval of exactly the named version took the level away. A record that never had one has no mark at all.
	MarkNone = "none"

	// The setting whether approvals apply. Left out (empty) it decides nothing: what is applied stays applied, and nothing else is.
	ApplyAlways = "always"
	ApplyNever  = "never"

	AppliesYes    = "yes"
	AppliesNo     = "no"     // written only for ApplyNever: the selfservice chart takes an approved level away at it
	AppliesNotSet = "notSet" // nobody decided; the selfservice chart changes nothing

	renewAfter = 5 * time.Minute // checkedAt is written again when it is this old, not on every round
	ruleSettle = time.Minute     // the time an API server may need to know a new policy
	maxNames   = 20              // customers named per record in the status
)

// ConsoleWriter is one entry of consoleReports.writers: whose reports they are, and where the list of the customers that have the console comes from.
type ConsoleWriter struct {
	Blueprint string        `json:"blueprint"`
	Consoles  []string      `json:"consoles"`
	Customers *CustomerList `json:"customers,omitempty"`
	Reports   []string      `json:"reports,omitempty"`
}

// CustomerList names one key of one ConfigMap: a comma-separated list of <owner>.<instance>.
type CustomerList struct {
	Namespace string `json:"namespace"`
	ConfigMap string `json:"configMap"`
	Key       string `json:"key"`
}

// Consoles is the setting of the levels; nil on the Writer switches them off.
type Consoles struct {
	Namespace        string // where blueprint-console-levels is
	ReportsNamespace string
	Writers          []ConsoleWriter
	Rule             *admv1.ValidatingAdmissionPolicySpec // the rule for who may write a report, as the chart renders it; nil: there is none
	Apply            string                               // whether an approved mark is applied to every customer of the console: ApplyAlways, ApplyNever or empty
	Now              func() time.Time
}

// ParseConsoles reads the settings the chart passes. An empty namespace means off (nil).
func ParseConsoles(ns, reportsNS, writers, rule, apply string) (*Consoles, error) {
	if ns == "" {
		return nil, nil
	}
	c := &Consoles{Namespace: ns, ReportsNamespace: reportsNS, Now: time.Now}
	switch apply {
	case "", ApplyAlways, ApplyNever:
		c.Apply = apply
	default:
		return nil, errors.New("console levels: apply is always, never or empty")
	}
	if writers != "" {
		if err := json.Unmarshal([]byte(writers), &c.Writers); err != nil {
			return nil, fmt.Errorf("console writers: %w", err)
		}
	}
	if rule != "" {
		c.Rule = &admv1.ValidatingAdmissionPolicySpec{}
		if err := json.Unmarshal([]byte(rule), c.Rule); err != nil {
			return nil, fmt.Errorf("reports policy: %w", err)
		}
	}
	return c, nil
}

// ConsoleLevel is the value of one key of the ConfigMap, the key being the record's name. Submitters read it: `why` is a word, never a number or a customer.
type ConsoleLevel struct {
	ClientID  string `json:"clientId"`
	Mark      string `json:"mark,omitempty"`
	Version   string `json:"version,omitempty"`
	Digest    string `json:"digest,omitempty"`
	Applies   string `json:"applies"`
	Enforced  string `json:"enforced"`
	Why       string `json:"why,omitempty"`
	Level     string `json:"level,omitempty"` // with why platformLevel: the level every customer's console is confirmed at instead
	CheckedAt string `json:"checkedAt"`
}

// ConsoleDetail is what the program's status says about one record, for administrators.
type ConsoleDetail struct {
	Record    string   `json:"record"`
	Enforced  string   `json:"enforced"`
	Why       string   `json:"why,omitempty"`
	Level     string   `json:"level,omitempty"`
	Apply     string   `json:"apply,omitempty"` // notSet: there is a mark and consoleLevels.apply decides nothing
	Customers int      `json:"customers"`
	Missing   []string `json:"missing,omitempty"`
	Client    []string `json:"client,omitempty"`
	Open      []string `json:"open,omitempty"`
}

type consoleReport struct {
	object, customer, blueprint, console string
	found, written, confirmed            string
	created                              time.Time
}

// consoles judges every record that has an approved mark, a writer entry or a key already, and updates the ConfigMap when something changed or a time is due.
// A key is touched only when its record was judged in this round, so the time of any other one ages.
func (w *Writer) consoles(ctx context.Context) ([]ConsoleDetail, error) {
	c := w.Consoles
	rs, err := w.Records.List(ctx)
	if err != nil {
		return nil, err
	}
	api := w.Core.CoreV1().ConfigMaps(c.Namespace)
	cm, err := api.Get(ctx, LevelsName, metav1.GetOptions{})
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", LevelsName, err)
	}
	since := w.ruleSince(ctx)
	reports, reportsErr := w.consoleReports(ctx)
	now := c.Now().UTC().Truncate(time.Second)
	sort.Slice(rs, func(i, j int) bool { return rs[i].Name < rs[j].Name })
	var details []ConsoleDetail
	changed := false
	for _, r := range rs {
		raw, had := cm.Data[r.Name]
		var prev ConsoleLevel
		if json.Unmarshal([]byte(raw), &prev) != nil {
			prev = ConsoleLevel{}
		}
		next, fault := c.mark(r, prev, w.Levels)
		if next.Mark == "" && fault == "" && !had && len(c.consolesOf(r.Name)) == 0 {
			continue // nothing to say about this record
		}
		d := ConsoleDetail{Record: r.Name}
		entry := c.entry(r.Name, next.ClientID)
		switch {
		case fault != "":
			d.Enforced, d.Why = EnforcedNotVerified, fault
		case next.ClientID == "" && len(c.consolesOf(r.Name)) > 1:
			d.Enforced, d.Why = EnforcedNotVerified, "consoles"
		case entry == nil:
			d.Enforced, d.Why = EnforcedNo, "noWriter"
		case since == nil:
			d.Enforced, d.Why = EnforcedNotVerified, "rule"
		case reportsErr != nil:
			d.Enforced, d.Why = EnforcedNotVerified, "reports"
		default:
			w.judge(ctx, entry, next, reports, *since, &d)
		}
		next.Enforced, next.Why, next.Level = d.Enforced, d.Why, d.Level
		next.Applies = c.applies(prev.Applies)
		if c.Apply == "" && next.Mark != "" {
			d.Apply = AppliesNotSet
			serve.Log("warn", "consoleLevels.apply is not set: what approvals switched on stays, nothing else is applied; set it to always or never", "record", r.Name)
		}
		next.CheckedAt = checkedAt(prev, next, now)
		b, _ := json.Marshal(next)
		if string(b) != raw {
			if cm.Data == nil {
				cm.Data = map[string]string{}
			}
			cm.Data[r.Name] = string(b)
			changed = true
		}
		details = append(details, d)
	}
	if changed {
		if _, err := api.Update(ctx, cm, metav1.UpdateOptions{}); err != nil {
			return details, fmt.Errorf("update %s: %w", LevelsName, err)
		}
	}
	return details, reportsErr
}

// checkedAt keeps the time while nothing else changed and it is less than renewAfter old; a time that is missing, no time or ahead of now is written anew.
func checkedAt(prev, next ConsoleLevel, now time.Time) string {
	at, err := time.Parse(time.RFC3339, prev.CheckedAt)
	next.CheckedAt = prev.CheckedAt
	if err == nil && next == prev && !at.After(now) && now.Sub(at) < renewAfter {
		return prev.CheckedAt
	}
	return now.Format(time.RFC3339)
}

// mark is what the approved record says. A fault means that the last mark stays: `mark`, the approval carries one this platform cannot use; `approval`, it sets
// or takes away a mark and the record does not show that somebody else submitted the version.
func (c *Consoles) mark(r *record.Record, prev ConsoleLevel, levels Levels) (next ConsoleLevel, fault string) {
	next = ConsoleLevel{ClientID: prev.ClientID, Mark: prev.Mark, Version: prev.Version, Digest: prev.Digest}
	if own := c.consolesOf(r.Name); next.Mark == "" {
		next.ClientID = ""
		if len(own) == 1 {
			next.ClientID = own[0]
		}
	}
	if !r.IsApproved() {
		return next, ""
	}
	if raw := strings.TrimSpace(r.Approved.Console); raw != "" && raw != "null" {
		var m struct {
			ClientID    string `json:"clientId"`
			RequiresACR string `json:"requiresAcr"`
		}
		if json.Unmarshal([]byte(raw), &m) != nil || m.ClientID == "" || levels[m.RequiresACR].ACR == "" {
			return next, "mark"
		}
		if m.ClientID == "horizon" { // the former name of `keystone`, accepted for one version only, as in the chart's files/evaluate.jq
			m.ClientID = "keystone"
		}
		if !secondPerson(r) {
			return next, "approval"
		}
		return ConsoleLevel{ClientID: m.ClientID, Mark: levels[m.RequiresACR].ACR, Version: r.Approved.Version, Digest: r.Approved.Digest}, ""
	}
	if next.Mark != "" && next.Mark != MarkNone {
		if !secondPerson(r) {
			return next, "approval"
		}
		next.Mark, next.Version, next.Digest = MarkNone, r.Approved.Version, r.Approved.Digest
	}
	return next, ""
}

// applies is the word for the selfservice chart. Going from yes to no takes the level away at every customer, so it needs the explicit setting.
func (c *Consoles) applies(prev string) string {
	switch {
	case c.Apply == ApplyAlways:
		return AppliesYes
	case c.Apply == ApplyNever:
		return AppliesNo
	case prev == AppliesYes:
		return AppliesYes
	}
	return AppliesNotSet
}

// secondPerson: the record names who submitted the approved version, and it is not the approver. A record that does not name them does not count.
func secondPerson(r *record.Record) bool {
	s := r.Submitter()
	return s != "" && s != r.Approved.By
}

func (c *Consoles) consolesOf(blueprint string) []string {
	var out []string
	for _, w := range c.Writers {
		if w.Blueprint == blueprint {
			out = append(out, w.Consoles...)
		}
	}
	return out
}

func (c *Consoles) entry(blueprint, console string) *ConsoleWriter {
	for i, w := range c.Writers {
		if w.Blueprint == blueprint && slices.Contains(w.Consoles, console) {
			return &c.Writers[i]
		}
	}
	return nil
}

// judge fills in the verdict for one console from its reports. The first case that fits counts.
func (w *Writer) judge(ctx context.Context, e *ConsoleWriter, l ConsoleLevel, all []consoleReport, since time.Time, d *ConsoleDetail) {
	expected, err := w.customers(ctx, e)
	if err != nil {
		d.Enforced, d.Why = EnforcedNotVerified, "customers"
		return
	}
	// every customer on the list, and every one that has a report although the list does not name it
	have := map[string][]consoleReport{}
	for _, name := range expected {
		have[name] = nil
	}
	for _, r := range all {
		if r.blueprint != d.Record || r.console != l.ClientID {
			continue
		}
		key := r.customer
		if e.Customers == nil {
			key = r.object
		}
		have[key] = append(have[key], r)
	}
	names := make([]string, 0, len(have))
	for n := range have {
		names = append(names, n)
	}
	sort.Strings(names)
	var missing, client, open []string
	at := map[string]bool{} // the levels the clients are confirmed at; "" stands for one that is not confirmed
	for _, n := range names {
		if len(have[n]) == 0 {
			missing = append(missing, n)
			continue
		}
		used := false
		for _, r := range have[n] {
			if r.found == "yes" {
				confirmed := ""
				if r.written == r.confirmed {
					confirmed = r.confirmed
				}
				at[confirmed] = true
			}
			switch {
			case !r.created.After(since.Add(ruleSettle)):
				missing = append(missing, n)
			case r.found == "unused":
			case r.found != "yes":
				client = append(client, n)
				used = true
			case r.written != l.Mark || r.confirmed != l.Mark:
				open = append(open, n)
				used = true
			default:
				used = true
			}
		}
		if used {
			d.Customers++
		}
	}
	marked := l.Mark != "" && l.Mark != MarkNone
	d.Missing, d.Client = names20(missing), names20(client)
	if marked {
		d.Open = names20(open)
	}
	switch {
	case len(missing) > 0:
		d.Enforced, d.Why = EnforcedNotVerified, "missing"
	case len(client) > 0:
		d.Enforced, d.Why = EnforcedNotVerified, "client"
	case d.Customers == 0:
		d.Enforced, d.Why = EnforcedNo, "noCustomer"
	case marked && len(open) > 0 && otherLevel(at) != "":
		d.Enforced, d.Why, d.Level = EnforcedNo, "platformLevel", otherLevel(at)
	case marked && len(open) > 0:
		d.Enforced, d.Why = EnforcedPending, "open"
	default:
		d.Enforced, d.Why = EnforcedYes, ""
	}
}

var levelName = regexp.MustCompile(`^[A-Za-z0-9._-]{1,64}$`)

// otherLevel is the one level every client is confirmed at; "" when they differ, when one is not confirmed, and when they ask for none.
func otherLevel(at map[string]bool) string {
	for l := range at {
		if len(at) == 1 && l != "off" && levelName.MatchString(l) {
			return l
		}
	}
	return ""
}

func names20(in []string) []string {
	in = slices.Compact(in)
	if len(in) > maxNames {
		return append(in[:maxNames:maxNames], fmt.Sprintf("and %d more", len(in)-maxNames))
	}
	return in
}

var listEntry = regexp.MustCompile(`^([a-z0-9](?:[-a-z0-9]*[a-z0-9])?)\.([a-z0-9](?:[-a-z0-9]*[a-z0-9])?)$`)

// customers is the list of those that have the console, from a place the reports do not come from. No list, or one that cannot be read whole, is an error.
func (w *Writer) customers(ctx context.Context, e *ConsoleWriter) ([]string, error) {
	if e.Customers == nil {
		if len(e.Reports) == 0 {
			return nil, errors.New("no list of customers is set")
		}
		return e.Reports, nil
	}
	cm, err := w.Core.CoreV1().ConfigMaps(e.Customers.Namespace).Get(ctx, e.Customers.ConfigMap, metav1.GetOptions{})
	if err != nil {
		return nil, err
	}
	raw, ok := cm.Data[e.Customers.Key]
	if !ok {
		return nil, fmt.Errorf("%s has no key %s", e.Customers.ConfigMap, e.Customers.Key)
	}
	var out []string
	if strings.TrimSpace(raw) == "" {
		return out, nil
	}
	for _, s := range strings.Split(raw, ",") {
		m := listEntry.FindStringSubmatch(strings.TrimSpace(s))
		if m == nil {
			return nil, fmt.Errorf("%s: an entry is not <owner>.<instance>", e.Customers.Key)
		}
		out = append(out, "tenant-"+m[1]+"/"+m[2])
	}
	return out, nil
}

// ruleSince is the time from which every report was written under the rule for who may write one; nil when the rule is not in force as the chart renders it.
func (w *Writer) ruleSince(ctx context.Context) *time.Time {
	if w.Consoles.Rule == nil {
		return nil
	}
	p, err := w.Core.AdmissionregistrationV1().ValidatingAdmissionPolicies().Get(ctx, ReportsPolicyName, metav1.GetOptions{})
	if err != nil || p.DeletionTimestamp != nil {
		return nil
	}
	b, err := w.Core.AdmissionregistrationV1().ValidatingAdmissionPolicyBindings().Get(ctx, ReportsPolicyName, metav1.GetOptions{})
	if err != nil || b.DeletionTimestamp != nil {
		return nil
	}
	if bindingChanged(b) {
		return nil
	}
	if !sameSpec(p.Spec, *w.Consoles.Rule) {
		return nil
	}
	t := p.CreationTimestamp.Time
	if b.CreationTimestamp.Time.After(t) {
		t = b.CreationTimestamp.Time
	}
	return &t
}

func sameSpec(a, b admv1.ValidatingAdmissionPolicySpec) bool {
	x, errX := json.Marshal(Canonical(a))
	y, errY := json.Marshal(Canonical(b))
	return errX == nil && errY == nil && bytes.Equal(x, y)
}

func (w *Writer) consoleReports(ctx context.Context) ([]consoleReport, error) {
	var out []consoleReport
	opts := metav1.ListOptions{LabelSelector: "krateo.io/purpose=console-state", Limit: 500}
	for {
		l, err := w.Core.CoreV1().ConfigMaps(w.Consoles.ReportsNamespace).List(ctx, opts)
		if err != nil {
			return nil, fmt.Errorf("list the console reports: %w", err)
		}
		for i := range l.Items {
			out = append(out, parseReport(&l.Items[i]))
		}
		if l.Continue == "" {
			return out, nil
		}
		opts.Continue = l.Continue
	}
}

func parseReport(cm *corev1.ConfigMap) consoleReport {
	return consoleReport{
		object:    cm.Name,
		customer:  cm.Labels["selfservice.krateo.io/customer-namespace"] + "/" + cm.Labels["selfservice.krateo.io/cluster"],
		blueprint: cm.Data["blueprint"], console: cm.Data["console"],
		found: cm.Data["found"], written: cm.Data["written"], confirmed: cm.Data["confirmed"],
		created: cm.CreationTimestamp.Time,
	}
}
