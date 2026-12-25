package record

import (
	"strings"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

var dg = "sha256:" + strings.Repeat("a", 64)

func good() (*Record, *Rollout) {
	r := &Record{Name: "web", ChartURL: "oci://ghcr.io/x/web", ChartDigest: dg, ChartBy: "ann",
		Approved: Approved{Version: "1.0.0", Digest: dg, By: "bob", At: "2026-12-23T10:00:00Z"}}
	return r, &Rollout{LastTest: map[string]string{"web": "Passed"}, TestedDigest: map[string]string{"web": dg}}
}

func TestCheckOrderAndReasons(t *testing.T) {
	cases := []struct {
		name string
		mut  func(*Record, **Rollout)
		act  Action
		want Reason
	}{
		{"ok publish", func(*Record, **Rollout) {}, ActionPublish, ReasonNone},
		{"ok update", func(*Record, **Rollout) {}, ActionUpdate, ReasonNone},
		{"not approved: no digest", func(r *Record, _ **Rollout) { r.Approved.Digest = "" }, ActionPublish, ReasonNotApproved},
		{"not approved: no at", func(r *Record, _ **Rollout) { r.Approved.At = "" }, ActionPublish, ReasonNotApproved},
		{"not oci", func(r *Record, _ **Rollout) { r.ChartURL = "https://x/y" }, ActionPublish, ReasonNotOCI},
		{"digest malformed", func(r *Record, _ **Rollout) { r.Approved.Digest = "sha256:zz" }, ActionPublish, ReasonDigestMalformed},
		{"nil rollout", func(_ *Record, ro **Rollout) { *ro = nil }, ActionPublish, ReasonNotTested},
		{"test failed", func(_ *Record, ro **Rollout) { (*ro).LastTest["web"] = "Failed" }, ActionPublish, ReasonNotTested},
		{"tested another digest", func(_ *Record, ro **Rollout) { (*ro).TestedDigest["web"] = "sha256:" + strings.Repeat("b", 64) }, ActionPublish, ReasonNotTested},
		{"same person via chart.by", func(r *Record, _ **Rollout) { r.ChartBy = "bob" }, ActionPublish, ReasonSamePerson},
		{"same person via submittedBy", func(r *Record, _ **Rollout) { r.Approved.SubmittedBy = "bob" }, ActionPublish, ReasonSamePerson},
		{"submittedBy wins over chart.by", func(r *Record, _ **Rollout) { r.ChartBy = "bob"; r.Approved.SubmittedBy = "ann" }, ActionPublish, ReasonNone},
		{"blank submitter, newer submission", func(r *Record, _ **Rollout) { r.ChartDigest = "sha256:" + strings.Repeat("c", 64) }, ActionPublish, ReasonSecondPersonMissing},
		{"blank submitter and chart.by", func(r *Record, _ **Rollout) { r.ChartBy = "" }, ActionPublish, ReasonSecondPersonMissing},
		{"withdraw needs only approval", func(r *Record, ro **Rollout) { r.ChartURL = ""; *ro = nil; r.ChartBy = "bob" }, ActionWithdraw, ReasonNone},
		{"withdraw unapproved", func(r *Record, _ **Rollout) { r.Approved.By = "" }, ActionWithdraw, ReasonNotApproved},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			r, ro := good()
			c.mut(r, &ro)
			if got := Check(r, ro, c.act); got != c.want {
				t.Fatalf("got %q, want %q", got, c.want)
			}
		})
	}
	if Check(nil, nil, ActionPublish) != ReasonNotApproved {
		t.Fatal("nil record must be not_approved")
	}
}

func TestParseInstall(t *testing.T) {
	cm := cmWith(map[string]string{"install.state": "present", "install.upgradePolicy": "Manual", "install.targets": `["a","b"]`,
		"install.by": "u1", "install.at": "t1", "install.presentBy": "u2", "install.presentAt": "t2", "approved.submittedBy": "u3"})
	r := parse(cm, "blueprint-record-")
	if r.Name != "web" || r.Install.State != "present" || len(r.Install.Targets) != 2 || r.Install.TargetsErr != nil ||
		r.Install.By != "u1" || r.Install.PresentBy != "u2" || r.Install.PresentAt != "t2" || r.Approved.SubmittedBy != "u3" {
		t.Fatalf("unexpected: %+v", r)
	}
	bad := parse(cmWith(map[string]string{"install.targets": "a,b"}), "blueprint-record-")
	if bad.Install.TargetsErr == nil {
		t.Fatal("a comma-separated install.targets must be an error, not a list")
	}
	none := parse(cmWith(map[string]string{}), "blueprint-record-")
	if none.Install.Targets != nil || none.Install.TargetsErr != nil {
		t.Fatal("absent install.targets means no decision, no error")
	}
}

func TestFieldSetAt(t *testing.T) {
	t1 := metav1.NewTime(time.Date(2026, 12, 23, 10, 0, 0, 0, time.UTC))
	t2 := metav1.NewTime(time.Date(2026, 12, 23, 11, 0, 0, 0, time.UTC))
	r := &Record{ManagedFields: []metav1.ManagedFieldsEntry{
		{Manager: "a", Time: &t1, FieldsV1: &metav1.FieldsV1{Raw: []byte(`{"f:data":{"f:approved.by":{},"f:approved.at":{}}}`)}},
		{Manager: "b", Time: &t2, FieldsV1: &metav1.FieldsV1{Raw: []byte(`{"f:data":{"f:approved.by":{}}}`)}},
		{Manager: "c", Time: &t2, FieldsV1: &metav1.FieldsV1{Raw: []byte(`{"f:metadata":{"f:labels":{}}}`)}},
	}}
	if got, ok := FieldSetAt(r, "data.approved.by"); !ok || !got.Equal(t2.Time) {
		t.Fatalf("approved.by: got %v %v, want %v", got, ok, t2.Time)
	}
	if got, ok := FieldSetAt(r, "data.approved.at"); !ok || !got.Equal(t1.Time) {
		t.Fatalf("approved.at: got %v %v, want %v", got, ok, t1.Time)
	}
	if _, ok := FieldSetAt(r, "data.install.state"); ok {
		t.Fatal("a field nobody holds must report false")
	}
	if _, ok := FieldSetAt(r, "metadata.labels"); ok {
		t.Fatal("only data.* paths are supported")
	}
	if _, ok := FieldSetAt(nil, "data.approved.by"); ok {
		t.Fatal("nil record must report false")
	}
}

func cmWith(d map[string]string) *corev1.ConfigMap {
	return &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: "blueprint-record-web"}, Data: d}
}

func TestCheckOwnership(t *testing.T) {
	rec := &Record{Name: "web", UID: "uid-1"}
	cases := []struct {
		name  string
		marks map[string]string
		rec   *Record
		want  Reason
	}{
		{"same uid", map[string]string{WrittenFrom: "uid-1"}, rec, ReasonNone},
		{"other uid", map[string]string{WrittenFrom: "uid-2"}, rec, ReasonForeignObject},
		{"same name, new uid (record deleted and created again)", map[string]string{WrittenFrom: "uid-1"}, &Record{Name: "web", UID: "uid-9"}, ReasonForeignObject},
		{"marks missing", nil, rec, ReasonForeignObject},
		{"other marks only", map[string]string{"app": "web"}, rec, ReasonForeignObject},
		{"marked by hand with an empty uid", map[string]string{WrittenFrom: ""}, rec, ReasonForeignObject},
		{"empty marks on a record without uid", map[string]string{WrittenFrom: ""}, &Record{Name: "web"}, ReasonForeignObject},
		{"mark set but the record has no uid", map[string]string{WrittenFrom: "uid-1"}, &Record{Name: "web"}, ReasonForeignObject},
		{"no record", map[string]string{WrittenFrom: "uid-1"}, nil, ReasonForeignObject},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := CheckOwnership(c.marks, c.rec); got != c.want {
				t.Fatalf("got %q, want %q", got, c.want)
			}
		})
	}
}
