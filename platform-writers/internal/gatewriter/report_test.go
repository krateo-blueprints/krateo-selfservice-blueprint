package gatewriter

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	admv1 "k8s.io/api/admissionregistration/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/dynamic"
	dynfake "k8s.io/client-go/dynamic/fake"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"
)

// Every row has a planted fault in hack/test-report-faults.sh: with it exactly the rows named there fail.

const gold = "urn:krateo:loa:2"

func reportClient() *dynfake.FakeDynamicClient {
	return dynfake.NewSimpleDynamicClientWithCustomListKinds(runtime.NewScheme(), map[schema.GroupVersionResource]string{ReportResource: "CriticalActionReportList"},
		&unstructured.Unstructured{Object: map[string]any{"apiVersion": "blueprints.krateo.io/v1alpha1", "kind": "CriticalActionReport",
			"metadata": map[string]any{"name": ReportName, "namespace": ReportNamespace}}})
}

func reportOf(t *testing.T, c dynamic.Interface) ReportStatus {
	t.Helper()
	obj, err := c.Resource(ReportResource).Namespace(ReportNamespace).Get(context.Background(), ReportName, metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	b, _ := json.Marshal(obj.Object["status"])
	var st ReportStatus
	if err := json.Unmarshal(b, &st); err != nil {
		t.Fatal(err)
	}
	return st
}

// line is a report in one line: complete or half, released when everything is, and per record name, declaration, the digest's first character and the actions.
func line(st ReportStatus) string {
	out := "half"
	if st.Complete {
		out = "complete"
	}
	if st.AllReleased {
		out += " released"
	}
	for _, r := range st.Records {
		d := "-"
		if r.ApprovedDigest != "" {
			d = r.ApprovedDigest[len("sha256:"):][:1]
		}
		out += " | " + r.Name + " " + r.Declaration + " " + d
		for _, a := range r.Actions {
			out += " " + a.Name + "=" + a.State
		}
	}
	return out
}

func edit(t *testing.T, cs *fake.Clientset, slot int, f func(*admv1.ValidatingAdmissionPolicy)) {
	t.Helper()
	api := cs.AdmissionregistrationV1().ValidatingAdmissionPolicies()
	p, err := api.Get(context.Background(), SlotName(slot), metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	f(p)
	if _, err := api.Update(context.Background(), p, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
}

func setRecord(t *testing.T, cs *fake.Clientset, name string, data map[string]string) {
	t.Helper()
	cm, err := cs.CoreV1().ConfigMaps(recNS).Get(context.Background(), recPrefix+name, metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	cm.Data = data
	if _, err := cs.CoreV1().ConfigMaps(recNS).Update(context.Background(), cm, metav1.UpdateOptions{}); err != nil {
		t.Fatal(err)
	}
}

func refuse(cs *fake.Clientset, verb, resource, name string) {
	cs.PrependReactor(verb, resource, func(a k8stesting.Action) (bool, runtime.Object, error) {
		n := ""
		switch x := a.(type) {
		case k8stesting.GetAction:
			n = x.GetName()
		case k8stesting.UpdateAction:
			n = x.GetObject().(metav1.Object).GetName()
		}
		if name != "" && n != name {
			return false, nil, nil
		}
		return true, nil, errors.New("refused")
	})
}

func TestReportStates(t *testing.T) {
	two := gateJSON(capJSON("a", gold), capJSON("b", gold))
	hand := func(p *admv1.ValidatingAdmissionPolicy) { p.Spec.Validations[0].Expression = "true" }
	rows := []struct {
		name   string
		slots  int
		rounds int // before the change
		change func(*testing.T, *fake.Clientset)
		want   string
	}{
		{"first-round", 3, 0, nil, "complete | alpha Usable a a=Pending b=Pending"},
		{"in-force", 3, 1, nil, "complete | alpha Usable a a=InForce b=InForce"},
		{"no-action", 3, 1, func(t *testing.T, cs *fake.Clientset) { setRecord(t, cs, "alpha", approval("[]")) }, "complete | alpha Usable a"},
		{"no-room", 1, 1, nil, "complete | alpha Usable a a=InForce b=SlotsFull"},
		{"rule-by-hand", 3, 1, func(t *testing.T, cs *fake.Clientset) { edit(t, cs, 1, hand) }, "complete | alpha Usable a a=Pending b=InForce"},
		{"binding-by-hand", 3, 1, func(t *testing.T, cs *fake.Clientset) {
			api := cs.AdmissionregistrationV1().ValidatingAdmissionPolicyBindings()
			b, _ := api.Get(context.Background(), SlotName(2), metav1.GetOptions{})
			b.Spec.ValidationActions = []admv1.ValidationAction{admv1.Audit}
			_, _ = api.Update(context.Background(), b, metav1.UpdateOptions{})
		}, "complete | alpha Usable a a=InForce b=Pending"},
		{"foreign", 3, 1, func(t *testing.T, cs *fake.Clientset) {
			edit(t, cs, 1, func(p *admv1.ValidatingAdmissionPolicy) {
				p.Annotations["blueprints.krateo.io/written-from"] = "another"
			})
		}, "complete | alpha Usable a a=ForeignObject b=InForce"},
		{"unusable", 3, 1, func(t *testing.T, cs *fake.Clientset) { setRecord(t, cs, "alpha", approval("{")) }, "complete | alpha Unusable a a=EarlierRule b=EarlierRule"},
		{"unusable-by-hand", 3, 1, func(t *testing.T, cs *fake.Clientset) {
			setRecord(t, cs, "alpha", approval("{"))
			edit(t, cs, 1, hand)
		}, "complete | alpha Unusable a a=Unknown b=EarlierRule"},
		{"not-approved", 3, 1, func(t *testing.T, cs *fake.Clientset) { setRecord(t, cs, "alpha", map[string]string{}) }, "complete | alpha NotApproved - a=EarlierRule b=EarlierRule"},
		{"waiting", 3, 0, func(t *testing.T, cs *fake.Clientset) { setRecord(t, cs, "alpha", map[string]string{}) }, "complete"},
		{"record-gone", 3, 1, func(t *testing.T, cs *fake.Clientset) {
			_ = cs.CoreV1().ConfigMaps(recNS).Delete(context.Background(), recPrefix+"alpha", metav1.DeleteOptions{})
		}, "complete | alpha RecordGone - a=EarlierRule b=EarlierRule"},
		{"one-released", 3, 1, func(t *testing.T, cs *fake.Clientset) { setReleases(t, cs, map[string]string{"alpha.a": "x"}) }, "complete | alpha Usable a a=Released b=InForce"},
		{"all-released", 3, 1, func(t *testing.T, cs *fake.Clientset) { setReleases(t, cs, map[string]string{ReleaseAllKey: "x"}) }, "complete released | alpha Usable a a=Released b=Released"},
		{"all-released-unread", 3, 1, func(t *testing.T, cs *fake.Clientset) {
			setReleases(t, cs, map[string]string{ReleaseAllKey: "x"})
			refuse(cs, "list", "configmaps", "")
		}, "half released"},
		{"records-unread", 3, 1, func(t *testing.T, cs *fake.Clientset) { refuse(cs, "list", "configmaps", "") }, "half"},
		{"slot-unread", 3, 1, func(t *testing.T, cs *fake.Clientset) { refuse(cs, "get", "validatingadmissionpolicies", SlotName(2)) }, "half"},
		{"write-fails", 3, 0, func(t *testing.T, cs *fake.Clientset) {
			refuse(cs, "update", "validatingadmissionpolicies", SlotName(2))
		}, "half | alpha Usable a a=Unknown b=Unknown"},
		{"new-digest", 3, 1, func(t *testing.T, cs *fake.Clientset) {
			d := approval(two)
			d["approved.digest"] = "sha256:" + strings.Repeat("c", 64)
			setRecord(t, cs, "alpha", d)
		}, "complete | alpha Usable c a=InForce b=InForce"},
		{"new-rule", 3, 1, func(t *testing.T, cs *fake.Clientset) {
			c := capJSON("a", gold)
			c.Label = "another label"
			setRecord(t, cs, "alpha", approval(gateJSON(c, capJSON("b", gold))))
		}, "complete | alpha Usable a a=Pending b=InForce"},
		{"digest-unusable", 3, 1, func(t *testing.T, cs *fake.Clientset) {
			d := approval(two)
			d["approved.digest"] = "typed by hand"
			setRecord(t, cs, "alpha", d)
		}, "complete | alpha Usable - a=InForce b=InForce"},
		{"owner-by-hand", 3, 1, func(t *testing.T, cs *fake.Clientset) {
			edit(t, cs, 3, func(p *admv1.ValidatingAdmissionPolicy) { p.Annotations = map[string]string{AnnOwner: "zeta/A name"} })
		}, "half | alpha Usable a a=Unknown b=Unknown"},
	}
	for _, r := range rows {
		t.Run(r.name, func(t *testing.T) {
			cs, w := cluster(t, r.slots, map[string]map[string]string{"alpha": approval(two)})
			c := reportClient()
			w.Report = &Report{Client: c, Now: time.Now}
			for i := 0; i < r.rounds; i++ {
				w.Reconcile(context.Background())
			}
			if r.change != nil {
				r.change(t, cs)
			}
			w.Reconcile(context.Background())
			if got := line(reportOf(t, c)); got != r.want {
				t.Fatalf("got  %s\nwant %s", got, r.want)
			}
		})
	}
}

func TestReportWrites(t *testing.T) {
	now := t0
	setup := func(t *testing.T) (*fake.Clientset, *Writer, *dynfake.FakeDynamicClient) {
		now = t0
		cs, w := cluster(t, 3, twoGates())
		c := reportClient()
		w.Report = &Report{Client: c, Now: func() time.Time { now = now.Add(time.Second); return now }}
		return cs, w, c
	}
	t.Run("every-round", func(t *testing.T) {
		_, w, c := setup(t)
		for i := 0; i < 3; i++ {
			w.Reconcile(context.Background())
		}
		if st := reportOf(t, c); st.StartedAt != "2027-01-15T08:00:05Z" || st.EndedAt != "2027-01-15T08:00:06Z" {
			t.Fatalf("started %s, ended %s", st.StartedAt, st.EndedAt)
		}
	})
	t.Run("only-the-status-and-strictly", func(t *testing.T) {
		_, w, c := setup(t)
		w.Reconcile(context.Background())
		n := 0
		for _, a := range c.Actions() {
			if a.GetVerb() == "get" {
				continue
			}
			u, ok := a.(k8stesting.UpdateActionImpl)
			if !ok || a.GetSubresource() != "status" || u.UpdateOptions.FieldValidation != metav1.FieldValidationStrict {
				t.Fatalf("%+v", a)
			}
			n++
		}
		if n != 1 {
			t.Fatalf("%d writes", n)
		}
	})
	t.Run("a-failure-changes-no-gate-and-is-in-the-next-status", func(t *testing.T) {
		cs, w, c := setup(t)
		c.PrependReactor("update", "criticalactionreports", func(k8stesting.Action) (bool, runtime.Object, error) { return true, nil, errors.New("refused") })
		if rd := w.Reconcile(context.Background()); rd.Wrote != 2 || rd.Abstained != "" {
			t.Fatalf("%+v", rd)
		}
		w.Reconcile(context.Background())
		if e, _ := statusOf(t, cs)["reportError"].(string); !strings.Contains(e, "refused") {
			t.Fatalf("status: %q", e)
		}
	})
	t.Run("too-many-records-are-not-complete", func(t *testing.T) {
		rs := make([]Record, maxReportRecords+1)
		for i := range rs {
			rs[i] = Record{Name: fmt.Sprintf("r%d", i), State: StateApproved}
		}
		if out, complete := buildReport(seen{records: rs, listed: true}, levels, true); complete || len(out) != maxReportRecords {
			t.Fatalf("%d, %v", len(out), complete)
		}
	})
}
