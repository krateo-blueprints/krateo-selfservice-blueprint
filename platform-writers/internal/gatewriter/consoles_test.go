package gatewriter

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	admv1 "k8s.io/api/admissionregistration/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/record"
)

// Every row has a planted fault in hack/test-console-levels-faults.sh: with it exactly that row fails.

var t0 = time.Date(2027, 1, 15, 8, 0, 0, 0, time.UTC)

const goldMark = `{"clientId":"keystone","requiresAcr":"urn:krateo:loa:2"}`

type world struct {
	mark      string // approved.console
	sub       string // approved.submittedBy; approved.by is b
	apply     string
	chartBy   string // chart.by; chart.digest is chartSum
	chartSum  string
	prev      string // the key as it is
	customers *string
	reports   []*corev1.ConfigMap
	writers   []ConsoleWriter
	policy    *admv1.ValidatingAdmissionPolicy
	binding   *admv1.ValidatingAdmissionPolicyBinding
	noRule    bool
	fail      map[string]bool // "list recs", "list reports", ...
}

func rule() admv1.ValidatingAdmissionPolicySpec {
	return admv1.ValidatingAdmissionPolicySpec{Validations: []admv1.Validation{{Expression: "x"}}}
}

func rep(name, owner, found, written, confirmed string) *corev1.ConfigMap {
	return &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "reports", CreationTimestamp: metav1.NewTime(t0.Add(-time.Hour)),
		Labels: map[string]string{"krateo.io/purpose": "console-state", "selfservice.krateo.io/customer-namespace": "tenant-" + owner, "selfservice.krateo.io/cluster": "dev"}},
		Data: map[string]string{"blueprint": "openstack", "console": "keystone", "found": found, "written": written, "confirmed": confirmed}}
}

func good() world {
	list := " acme.dev, other.dev"
	at := metav1.NewTime(t0.Add(-2 * time.Hour))
	return world{
		mark: goldMark, sub: "a", apply: ApplyNever, customers: &list,
		reports: []*corev1.ConfigMap{rep("a", "acme", "yes", "gold", "gold"), rep("b", "other", "yes", "gold", "gold")},
		writers: []ConsoleWriter{{Blueprint: "openstack", Consoles: []string{"keystone"}, Customers: &CustomerList{Namespace: "krateo-system", ConfigMap: "selfservice-platform", Key: "openstack-sso-tenants"}}},
		policy:  &admv1.ValidatingAdmissionPolicy{ObjectMeta: metav1.ObjectMeta{Name: ReportsPolicyName, CreationTimestamp: at}, Spec: rule()},
		binding: &admv1.ValidatingAdmissionPolicyBinding{ObjectMeta: metav1.ObjectMeta{Name: ReportsPolicyName, CreationTimestamp: at}, Spec: BindingSpec(ReportsPolicyName)},
	}
}

func (x world) writer() (*Writer, *fake.Clientset) {
	d := map[string]string{"approved.version": "1.4.0", "approved.digest": "sha256:d", "approved.by": "b", "approved.at": "t"}
	if x.sub != "" {
		d["approved.submittedBy"] = x.sub
	}
	if x.chartBy != "" {
		d["chart.by"], d["chart.digest"] = x.chartBy, x.chartSum
	}
	if x.mark != "" {
		d["approved.console"] = x.mark
	}
	levelsCM := &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: LevelsName, Namespace: "krateo-system"}}
	if x.prev != "" {
		levelsCM.Data = map[string]string{"openstack": x.prev}
	}
	platform := &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: "selfservice-platform", Namespace: "krateo-system"}, Data: map[string]string{}}
	if x.customers != nil {
		platform.Data["openstack-sso-tenants"] = *x.customers
	}
	objs := []runtime.Object{levelsCM, platform,
		&corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: "blueprint-record-openstack", Namespace: "recs"}, Data: d},
		&corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: ReleasesName, Namespace: "gw"}}, &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: StatusName, Namespace: "gw"}}}
	for _, r := range x.reports {
		objs = append(objs, r)
	}
	if x.policy != nil {
		objs = append(objs, x.policy)
	}
	if x.binding != nil {
		objs = append(objs, x.binding)
	}
	cs := fake.NewClientset(objs...)
	cs.PrependReactor("list", "configmaps", func(a k8stesting.Action) (bool, runtime.Object, error) {
		return x.fail["list "+a.GetNamespace()], nil, errors.New("refused")
	})
	want := rule()
	c := &Consoles{Namespace: "krateo-system", ReportsNamespace: "reports", Writers: x.writers, Rule: &want, Apply: x.apply, Now: func() time.Time { return t0 }}
	if x.noRule {
		c.Rule = nil
	}
	return &Writer{Core: cs, Levels: levels, Namespace: "gw", Consoles: c, Records: &record.Reader{Core: cs, Namespace: "recs", Prefix: "blueprint-record-"}}, cs
}

func key(t *testing.T, cs *fake.Clientset) (string, ConsoleLevel) {
	t.Helper()
	cm, err := cs.CoreV1().ConfigMaps("krateo-system").Get(context.Background(), LevelsName, metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	var l ConsoleLevel
	_ = json.Unmarshal([]byte(cm.Data["openstack"]), &l)
	return cm.Data["openstack"], l
}

func TestConsoleEnforced(t *testing.T) {
	empty, broken := "", "acme.dev,,"
	rows := []struct {
		name, want, why string
		change          func(*world)
	}{
		{"confirmed", "yes", "", func(*world) {}},
		{"former-name", "yes", "", func(x *world) { x.mark = strings.Replace(goldMark, "keystone", "horizon", 1) }},
		{"unmarked", "yes", "", func(x *world) {
			x.mark = ""
			x.reports[0].Data["written"], x.reports[0].Data["confirmed"] = "off", "off"
		}},
		{"unmarked-no-submitter", "yes", "", func(x *world) { x.mark, x.sub = "", "" }},
		{"same-person", "notVerified", "approval", func(x *world) { x.sub = "b" }},
		{"no-submitter", "notVerified", "approval", func(x *world) { x.sub = "" }},
		{"older-approval", "yes", "", func(x *world) { x.sub, x.chartBy, x.chartSum = "", "a", "sha256:d" }},
		{"older-approval-same-person", "notVerified", "approval", func(x *world) { x.sub, x.chartBy, x.chartSum = "", "b", "sha256:d" }},
		{"older-approval-other-version", "notVerified", "approval", func(x *world) { x.sub, x.chartBy, x.chartSum = "", "a", "sha256:e" }},
		{"not-confirmed", "pending", "open", func(x *world) { x.reports[1].Data["confirmed"] = "not confirmed" }},
		{"not-written", "pending", "open", func(x *world) { x.reports[1].Data["written"] = "off" }},
		{"bad-mark", "notVerified", "mark", func(x *world) { x.mark = `{"clientId":"keystone","requiresAcr":"urn:other"}` }},
		{"no-writer", "no", "noWriter", func(x *world) {
			x.writers[0].Blueprint = "web"
			x.writers = append(x.writers, ConsoleWriter{Blueprint: "openstack", Consoles: []string{"admin"}})
		}},
		{"two-consoles", "notVerified", "consoles", func(x *world) { x.mark = ""; x.writers[0].Consoles = []string{"keystone", "admin"} }},
		{"rule-not-set", "notVerified", "rule", func(x *world) { x.noRule = true }},
		{"rule-gone", "notVerified", "rule", func(x *world) { x.policy = nil }},
		{"rule-unbound", "notVerified", "rule", func(x *world) { x.binding = nil }},
		{"rule-not-denying", "notVerified", "rule", func(x *world) { x.binding.Spec.ValidationActions = []admv1.ValidationAction{admv1.Audit} }},
		{"rule-edited", "notVerified", "rule", func(x *world) { x.policy.Spec.Validations[0].Expression = "true" }},
		{"reports-unreadable", "notVerified", "reports", func(x *world) { x.fail = map[string]bool{"list reports": true} }},
		{"no-list", "notVerified", "customers", func(x *world) { x.writers[0].Customers = nil }},
		{"list-key-absent", "notVerified", "customers", func(x *world) { x.customers = nil }},
		{"list-broken", "notVerified", "customers", func(x *world) { x.customers = &broken }},
		{"list-empty", "no", "noCustomer", func(x *world) { x.customers = &empty; x.reports = nil }},
		{"listed-without-report", "notVerified", "missing", func(x *world) { x.reports = x.reports[:1] }},
		{"report-before-rule", "notVerified", "missing", func(x *world) { x.reports[1].CreationTimestamp = metav1.NewTime(t0.Add(-2*time.Hour + 30*time.Second)) }},
		{"unlisted-with-report", "pending", "open", func(x *world) { only := "acme.dev"; x.customers = &only; x.reports[1].Data["confirmed"] = "off" }},
		{"unused", "yes", "", func(x *world) {
			x.reports[1].Data = map[string]string{"blueprint": "openstack", "console": "keystone", "found": "unused"}
		}},
		{"client-missing", "notVerified", "client", func(x *world) { x.reports[1].Data["found"] = "none" }},
		{"fixed-list", "yes", "", func(x *world) { x.writers[0].Customers = nil; x.writers[0].Reports = []string{"a", "b"} }},
	}
	for _, r := range rows {
		t.Run(r.name, func(t *testing.T) {
			x := good()
			r.change(&x)
			w, cs := x.writer()
			d, _ := w.consoles(context.Background())
			_, l := key(t, cs)
			if l.Enforced != r.want || l.Why != r.why {
				t.Fatalf("got %q %q, want %q %q (%+v)", l.Enforced, l.Why, r.want, r.why, d)
			}
		})
	}
}

func TestConsoleMark(t *testing.T) {
	gold := `{"clientId":"keystone","mark":"gold","version":"1.3.0","digest":"sha256:c","enforced":"yes","checkedAt":"2027-01-15T07:58:00Z"}`
	none := strings.Replace(gold, `"gold"`, `"none"`, 1)
	rows := []struct{ name, mark, prev, want, sub string }{
		{"approved", goldMark, "", "gold/1.4.0/sha256:d", "a"},
		{"never-marked", "", "", "//", "a"},
		{"withdrawn", "", gold, "none/1.4.0/sha256:d", "a"},
		{"withdrawn-stays", "", none, "none/1.3.0/sha256:c", "a"},
		{"damaged-key", "", `{"mark":`, "//", "a"},
		{"unusable-keeps", `{"clientId":`, gold, "gold/1.3.0/sha256:c", "a"},
		{"set-same-person", goldMark, none, "none/1.3.0/sha256:c", "b"},
		{"set-no-submitter", goldMark, none, "none/1.3.0/sha256:c", ""},
		{"withdrawn-same-person", "", gold, "gold/1.3.0/sha256:c", "b"},
		{"withdrawn-no-submitter", "", gold, "gold/1.3.0/sha256:c", ""},
	}
	for _, r := range rows {
		t.Run(r.name, func(t *testing.T) {
			x := good()
			x.mark, x.prev, x.sub = r.mark, r.prev, r.sub
			w, cs := x.writer()
			_, _ = w.consoles(context.Background())
			_, l := key(t, cs)
			if got := l.Mark + "/" + l.Version + "/" + l.Digest; got != r.want {
				t.Fatalf("got %s, want %s", got, r.want)
			}
		})
	}
}

// The platform's own setting may hold every console at another level than the approved one: the answer is then never yes, and names the level that applies.
func TestConsolePlatform(t *testing.T) {
	set := func(x *world, i int, written, confirmed string) {
		x.reports[i].Data["written"], x.reports[i].Data["confirmed"] = written, confirmed
	}
	rows := []struct {
		name, want string
		change     func(*world)
	}{
		{"other-level", "no/platformLevel/silver", func(x *world) { set(x, 0, "silver", "silver"); set(x, 1, "silver", "silver") }},
		{"differs", "pending/open/", func(x *world) { set(x, 0, "silver", "silver"); set(x, 1, "bronze", "bronze") }},
		{"partly", "pending/open/", func(x *world) { set(x, 1, "silver", "silver") }},
		{"unconfirmed", "pending/open/", func(x *world) { set(x, 0, "silver", "silver"); set(x, 1, "silver", "not confirmed") }},
		{"off-everywhere", "pending/open/", func(x *world) { set(x, 0, "off", "off"); set(x, 1, "off", "off") }},
		{"new-customer", "pending/open/", func(x *world) { set(x, 1, "off", "off") }},
	}
	for _, r := range rows {
		t.Run(r.name, func(t *testing.T) {
			x := good()
			r.change(&x)
			w, cs := x.writer()
			_, _ = w.consoles(context.Background())
			_, l := key(t, cs)
			if got := l.Enforced + "/" + l.Why + "/" + l.Level; got != r.want {
				t.Fatalf("got %s, want %s", got, r.want)
			}
		})
	}
}

// What the chart reads, and after the slash what the status reports. A setting that is left out never takes a level away.
func TestConsoleApplies(t *testing.T) {
	was := func(applies string) string {
		return `{"clientId":"keystone","mark":"gold","version":"1.4.0","digest":"sha256:d","applies":"` + applies + `","enforced":"yes","checkedAt":"2027-01-15T07:58:00Z"}`
	}
	rows := []struct{ name, setting, prev, mark, want string }{
		{"on", "always", "", goldMark, "yes/"},
		{"off", "never", was("yes"), goldMark, "no/"},
		{"unset", "", "", goldMark, "notSet/notSet"},
		{"unset-stays", "", was("yes"), goldMark, "yes/notSet"},
		{"unset-after-never", "", was("no"), goldMark, "notSet/notSet"},
		{"unset-unmarked", "", "", "", "notSet/"},
		{"broken", "maybe", "", goldMark, "refused"},
	}
	for _, r := range rows {
		t.Run(r.name, func(t *testing.T) {
			got := "refused"
			if c, err := ParseConsoles("krateo-system", "reports", "", "", r.setting); err == nil {
				x := good()
				x.apply, x.prev, x.mark = c.Apply, r.prev, r.mark
				w, cs := x.writer()
				d, _ := w.consoles(context.Background())
				_, l := key(t, cs)
				got = l.Applies + "/" + d[0].Apply
			}
			if got != r.want {
				t.Fatalf("got %s, want %s", got, r.want)
			}
		})
	}
}

func TestConsoleCheckedAt(t *testing.T) {
	at := func(d time.Duration) string {
		return `{"clientId":"keystone","mark":"gold","version":"1.4.0","digest":"sha256:d","applies":"no","enforced":"yes","checkedAt":"` + t0.Add(d).Format(time.RFC3339) + `"}`
	}
	now := t0.Format(time.RFC3339)
	rows := []struct {
		name, prev, want string
		change           func(*world)
	}{
		{"fresh-is-kept", at(-4 * time.Minute), t0.Add(-4 * time.Minute).Format(time.RFC3339), nil},
		{"renewed", at(-5 * time.Minute), now, nil},
		{"ahead-is-corrected", at(3 * time.Minute), now, nil},
		{"new-answer", at(-1 * time.Minute), now, func(x *world) { x.reports = x.reports[:1] }},
		{"records-unreadable-ages", at(-40 * time.Minute), t0.Add(-40 * time.Minute).Format(time.RFC3339), func(x *world) { x.fail = map[string]bool{"list recs": true} }},
	}
	for _, r := range rows {
		t.Run(r.name, func(t *testing.T) {
			x := good()
			x.prev = r.prev
			if r.change != nil {
				r.change(&x)
			}
			w, cs := x.writer()
			_, _ = w.consoles(context.Background())
			if _, l := key(t, cs); l.CheckedAt != r.want {
				t.Fatalf("got %s, want %s", l.CheckedAt, r.want)
			}
		})
	}
}

// What submitters read carries no number and no customer; the names are in the program's status. A fault of the consoles does not make the gates abstain.
func TestConsoleNamesOnlyInStatus(t *testing.T) {
	x := good()
	x.reports = x.reports[:1]
	w, cs := x.writer()
	rd := w.Reconcile(context.Background())
	raw, l := key(t, cs)
	if l.Why != "missing" || strings.Contains(raw, "other") {
		t.Fatalf("key: %s", raw)
	}
	st, _ := cs.CoreV1().ConfigMaps("gw").Get(context.Background(), StatusName, metav1.GetOptions{})
	if !strings.Contains(st.Data["status"], `"missing":["tenant-other/dev"]`) || rd.Abstained != "" {
		t.Fatalf("status: %s", st.Data["status"])
	}
	x = good()
	x.fail = map[string]bool{"list reports": true}
	w, _ = x.writer()
	if rd := w.Reconcile(context.Background()); rd.Abstained != "" || rd.ConsolesError == "" {
		t.Fatalf("abstained %q, consoles %q", rd.Abstained, rd.ConsolesError)
	}
}
