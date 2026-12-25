package namespacetags

import (
	"context"
	"errors"
	"reflect"
	"regexp"
	"sort"
	"strings"
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

var reserved = []string{"kubernetes.io/", "k8s.io/", "krateo.io/"}

const tl = "krateo.io/tenant"

func req(ns, key, val string) Request {
	return Request{Name: RequestName(ns, key), Namespace: ns, Key: key, Value: val}
}

func tenants(m ...Namespace) map[string]Namespace {
	out := map[string]Namespace{}
	for _, n := range m {
		if n.Labels == nil {
			n.Labels = map[string]string{}
		}
		if n.Owned == nil {
			n.Owned = map[string]bool{}
		}
		out[n.Name] = n
	}
	return out
}

func TestRequestNameIsUnambiguous(t *testing.T) {
	// The pair that would meet if "/" became ".".
	if RequestName("t", "a.b/c") == RequestName("t", "a/b.c") {
		t.Fatal("a.b/c and a/b.c give one name")
	}
	if got := RequestName("t", "a.b/c"); got != "t.a-1b-2c" {
		t.Fatalf("%q", got)
	}
	// Every valid key over a small alphabet: no two give the same name, and every name is a DNS subdomain.
	alpha := []string{"a", "b", "1", "-", ".", "/"}
	seen := map[string]string{}
	dns := regexp.MustCompile(`^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$`)
	var gen func(prefix string, n int)
	count := 0
	gen = func(prefix string, n int) {
		if prefix != "" && keyRe.MatchString(prefix) {
			count++
			name := RequestName("ns", prefix)
			if o, dup := seen[name]; dup {
				t.Fatalf("keys %q and %q give the same name %q", o, prefix, name)
			}
			seen[name] = prefix
			if !dns.MatchString(name) {
				t.Fatalf("key %q gives %q, which is not a DNS name", prefix, name)
			}
		}
		if n == 0 {
			return
		}
		for _, c := range alpha {
			gen(prefix+c, n-1)
		}
	}
	gen("", 7)
	if count < 1000 {
		t.Fatalf("only %d keys tried", count)
	}
	longKey := strings.Repeat("a-", 31) + "a" // 63 characters, many escapes
	long := RequestName(strings.Repeat("n", 63), longKey)
	if len(long) > 253 {
		t.Fatalf("a name can exceed 253: %d", len(long))
	}
}

func TestValidate(t *testing.T) {
	cases := []struct {
		r    Request
		bad  bool
		name string
	}{
		{req("t", "team", "blue"), false, "plain"},
		{req("t", "example.com/team", "blue"), false, "prefixed"},
		{req("t", "krateo.io/tenant", "x"), true, "tenant label"},
		{req("t", "kubernetes.io/metadata.name", "x"), true, "kubernetes.io"},
		{req("t", "foo.k8s.io/x", "x"), true, "k8s.io"},
		{req("t", "other.krateo.io/x", "x"), true, "krateo.io"},
		{req("t", "Team", "x"), true, "uppercase key"},
		{req("t", "team", "a b"), true, "bad value"},
		{Request{Name: "wrong", Namespace: "t", Key: "team", Value: "x"}, true, "wrong name"},
		{req("T", "team", "x"), true, "bad namespace"},
		{req("t", "a/b/c", "x"), true, "two slashes"},
	}
	for _, c := range cases {
		got := Validate(c.r, reserved, tl) != ""
		if got != c.bad {
			t.Errorf("%s: refused=%v want %v", c.name, got, c.bad)
		}
	}
}

func TestPlanSetsAccumulatesAndReleases(t *testing.T) {
	ts := tenants(Namespace{Name: "acme", Owned: map[string]bool{"old": true}, Labels: map[string]string{"old": "1", "foreign": "z", tl: "true"}})
	r := Plan([]Request{req("acme", "team", "blue"), req("acme", "env", "prod")}, ts, reserved, tl, 10)
	if len(r.Actions) != 1 {
		t.Fatalf("actions %v", r.Actions)
	}
	a := r.Actions[0]
	if !reflect.DeepEqual(a.Labels, map[string]string{"team": "blue", "env": "prod"}) {
		t.Fatalf("labels %v", a.Labels)
	}
	if !reflect.DeepEqual(a.Releases, []string{"old"}) {
		t.Fatalf("releases %v (the foreign label must never be named)", a.Releases)
	}
	if _, ok := a.Labels["foreign"]; ok {
		t.Fatal("foreign label named")
	}
}

func TestPlanNothingToDoWhenSettled(t *testing.T) {
	ts := tenants(Namespace{Name: "acme", Owned: map[string]bool{"team": true}, Labels: map[string]string{"team": "blue"}})
	if r := Plan([]Request{req("acme", "team", "blue")}, ts, reserved, tl, 10); len(r.Actions) != 0 {
		t.Fatalf("%v", r.Actions)
	}
}

func TestPlanValueChangeAndForeignSameKey(t *testing.T) {
	// someone else set team=blue, we are not an owner yet: apply to co-own
	ts := tenants(Namespace{Name: "acme", Labels: map[string]string{"team": "blue"}})
	if r := Plan([]Request{req("acme", "team", "blue")}, ts, reserved, tl, 10); len(r.Actions) != 1 {
		t.Fatalf("%v", r.Actions)
	}
}

func TestPlanRefusals(t *testing.T) {
	ts := tenants(Namespace{Name: "acme"})
	r := Plan([]Request{req("nottenant", "team", "x"), req("acme", "krateo.io/x", "x"), {Name: "bad", Namespace: "acme", Key: "team", Value: "x"}}, ts, reserved, tl, 10)
	if len(r.Actions) != 0 || len(r.Verdicts) != 3 {
		t.Fatalf("%v %v", r.Actions, r.Verdicts)
	}
}

func TestPlanDuplicateKeyNamesNeither(t *testing.T) {
	ts := tenants(Namespace{Name: "acme"})
	a, b := req("acme", "team", "x"), req("acme", "team", "y")
	r := Plan([]Request{a, b}, ts, reserved, tl, 10)
	if len(r.Actions) != 0 || len(r.Verdicts) != 2 {
		t.Fatalf("%v %v", r.Actions, r.Verdicts)
	}
}

func TestPlanBreaker(t *testing.T) {
	owned := map[string]bool{}
	for _, k := range []string{"a", "b", "c"} {
		owned[k] = true
	}
	ts := tenants(Namespace{Name: "acme", Owned: owned})
	r := Plan(nil, ts, reserved, tl, 2)
	if r.Tripped == "" || len(r.Actions) != 0 {
		t.Fatalf("%+v", r)
	}
	if r := Plan(nil, ts, reserved, tl, 3); len(r.Actions) != 1 || len(r.Actions[0].Releases) != 3 {
		t.Fatalf("%+v", r)
	}
}

// ---- reconciler with fakes ----

type fake struct {
	reqs      []Request
	reqErr    error
	nss       map[string]Namespace
	nsErr     error
	applied   map[string]map[string]string
	conflicts map[string][]string
	status    map[string]string
	applyErr  error
}

func (f *fake) ListRequests(context.Context) ([]Request, error) { return f.reqs, f.reqErr }
func (f *fake) ListTenantNamespaces(context.Context) (map[string]Namespace, error) {
	return f.nss, f.nsErr
}
func (f *fake) ApplyLabels(_ context.Context, ns string, l map[string]string) ([]string, error) {
	if f.applyErr != nil {
		return nil, f.applyErr
	}
	if c := f.conflicts[ns]; len(c) > 0 {
		for _, k := range c {
			if _, ok := l[k]; ok {
				return c, errors.New("conflict")
			}
		}
	}
	if f.applied == nil {
		f.applied = map[string]map[string]string{}
	}
	f.applied[ns] = l
	return nil, nil
}
func (f *fake) SetStatus(_ context.Context, r, p, m string) error {
	if f.status == nil {
		f.status = map[string]string{}
	}
	f.status[r] = p
	return nil
}

func newRec(f *fake) *Reconciler {
	return &Reconciler{R: f, W: f, Reserved: reserved, TenantLabel: tl, MaxReleases: 50}
}

func TestEmptyBecauseFailedNeverReleases(t *testing.T) {
	// the namespace owns a label; the list of requests fails: an empty answer must not clear it
	f := &fake{reqErr: errors.New("boom"), nss: tenants(Namespace{Name: "acme", Owned: map[string]bool{"team": true}, Labels: map[string]string{"team": "blue"}})}
	if err := newRec(f).Pass(context.Background()); err == nil {
		t.Fatal("expected error")
	}
	if len(f.applied) != 0 {
		t.Fatalf("applied %v", f.applied)
	}
	f = &fake{nsErr: errors.New("boom"), reqs: nil}
	if err := newRec(f).Pass(context.Background()); err == nil || len(f.applied) != 0 {
		t.Fatalf("err %v applied %v", err, f.applied)
	}
}

func TestRequestDeletedWhileDownIsCleanedOnReturn(t *testing.T) {
	// the setter was down when "team" was deleted: on the first pass after its return the label is released
	f := &fake{nss: tenants(Namespace{Name: "acme", Owned: map[string]bool{"team": true, "env": true}, Labels: map[string]string{"team": "blue", "env": "prod", "foreign": "1"}}), reqs: []Request{req("acme", "env", "prod")}}
	if err := newRec(f).Pass(context.Background()); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(f.applied["acme"], map[string]string{"env": "prod"}) {
		t.Fatalf("%v", f.applied)
	}
}

func TestConflictKeepsForeignValueAndAppliesTheRest(t *testing.T) {
	f := &fake{nss: tenants(Namespace{Name: "acme", Labels: map[string]string{"team": "red"}}), reqs: []Request{req("acme", "team", "blue"), req("acme", "env", "prod")}, conflicts: map[string][]string{"acme": {"team"}}}
	if err := newRec(f).Pass(context.Background()); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(f.applied["acme"], map[string]string{"env": "prod"}) {
		t.Fatalf("%v", f.applied)
	}
	if f.status[RequestName("acme", "team")] != "Refused" || f.status[RequestName("acme", "env")] != "Applied" {
		t.Fatalf("%v", f.status)
	}
}

func TestStatusForRefusedAndApplied(t *testing.T) {
	f := &fake{nss: tenants(Namespace{Name: "acme"}), reqs: []Request{req("acme", "team", "blue"), req("nottenant", "x", "y")}}
	_ = newRec(f).Pass(context.Background())
	var got []string
	for k, v := range f.status {
		got = append(got, k+"="+v)
	}
	sort.Strings(got)
	want := []string{"acme.team=Applied", "nottenant.x=Refused"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("%v", got)
	}
}

func TestOwnedLabelKeys(t *testing.T) {
	raw := []byte(`{"f:metadata":{"f:labels":{"f:team":{},"f:example.com/env":{}}}}`)
	mf := []metav1.ManagedFieldsEntry{
		{Manager: "krateo-tag-setter", Operation: metav1.ManagedFieldsOperationApply, FieldsV1: &metav1.FieldsV1{Raw: raw}},
		{Manager: "krateo-tag-setter", Operation: metav1.ManagedFieldsOperationUpdate, FieldsV1: &metav1.FieldsV1{Raw: []byte(`{"f:metadata":{"f:labels":{"f:upd":{}}}}`)}},
		{Manager: "someone", Operation: metav1.ManagedFieldsOperationApply, FieldsV1: &metav1.FieldsV1{Raw: []byte(`{"f:metadata":{"f:labels":{"f:other":{}}}}`)}},
	}
	got := OwnedLabelKeys(mf, "krateo-tag-setter")
	if !reflect.DeepEqual(got, map[string]bool{"team": true, "example.com/env": true}) {
		t.Fatalf("%v", got)
	}
}
