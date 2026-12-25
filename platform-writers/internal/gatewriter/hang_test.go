package gatewriter

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	admv1 "k8s.io/api/admissionregistration/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/kubernetes/fake"
	"k8s.io/client-go/rest"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/events"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/platform-writers/internal/shared/record"
)

// An API server that accepts the connection and never answers: every call is cut by the client's time limit, a round by its deadline, and the
// program abstains and says why. Without them the round would never end (and the health endpoint would go on answering ok).
func hangingWriter(t *testing.T, callTimeout, deadline time.Duration, slots int) (*Writer, *int32, func()) {
	t.Helper()
	var calls int32
	release := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(&calls, 1)
		select {
		case <-release:
		case <-r.Context().Done():
		}
	}))
	cs, err := kubernetes.NewForConfig(&rest.Config{Host: srv.URL, Timeout: callTimeout, QPS: 1000, Burst: 1000})
	if err != nil {
		t.Fatal(err)
	}
	w := &Writer{Core: cs, Levels: levels, Slots: slots, Namespace: "gw", RoundDeadline: deadline, StatusTimeout: callTimeout,
		Records: &record.Reader{Core: cs, Namespace: "recs", Prefix: "blueprint-record-"}, Events: &events.Recorder{Core: cs, Component: "gate-writer"}}
	return w, &calls, func() { close(release); srv.Close() }
}

func TestHungServerEndsTheRoundAtTheCallLimit(t *testing.T) {
	w, calls, done := hangingWriter(t, 300*time.Millisecond, 5*time.Second, 3)
	defer done()
	start := time.Now()
	rd := w.Reconcile(context.Background())
	took := time.Since(start)
	if rd.Abstained == "" {
		t.Fatal("a round against a server that never answers must abstain")
	}
	// the first read fails at the call limit and the round stops there; the status write is bounded the same way
	if took > 2*time.Second {
		t.Fatalf("the round hung for %s", took)
	}
	if atomic.LoadInt32(calls) == 0 {
		t.Fatal("the server was never asked")
	}
}

func TestHungServerEndsTheRoundAtItsDeadlineAndSaysSo(t *testing.T) {
	// a call limit longer than the deadline: the deadline is what ends the round, and the reason names it
	w, _, done := hangingWriter(t, 10*time.Second, 400*time.Millisecond, 3)
	w.StatusTimeout = 300 * time.Millisecond
	defer done()
	start := time.Now()
	rd := w.Reconcile(context.Background())
	took := time.Since(start)
	if !strings.Contains(rd.Abstained, "deadline") {
		t.Fatalf("the reason must name the deadline: %q", rd.Abstained)
	}
	if took > 3*time.Second {
		t.Fatalf("the round hung for %s", took)
	}
}

func TestHungServerRoundsKeepComing(t *testing.T) {
	w, calls, done := hangingWriter(t, 200*time.Millisecond, 2*time.Second, 2)
	defer done()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	w.Run(ctx, 100*time.Millisecond, func() { t.Error("ready must not be called while nothing can be read") })
	// Run returns when its context ends: reaching this line is the proof that the loop was not stuck inside a call
	if ctx.Err() == nil {
		t.Fatal("Run returned before its context ended")
	}
	// each round asks the server once (its first read fails at the call limit), 3 s at 0.2 s + 0.1 s: several rounds
	if n := atomic.LoadInt32(calls); n < 4 {
		t.Fatalf("the loop went on for only %d calls", n)
	}
}

// ---- the deadline strikes in the middle of the writes

// a server that answers like the API server from a fake store, and hangs on the policy updates from the n-th on while hang is set
type partialServer struct {
	cs   *fake.Clientset
	puts int32
	hang int32 // 1: the policy updates from hangFrom on never answer
	from int32
}

func (p *partialServer) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	parts := strings.Split(strings.Trim(r.URL.Path, "/"), "/")
	reply := func(code int, v any) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(code)
		_ = json.NewEncoder(w).Encode(v)
	}
	fail := func(err error) {
		reply(500, metav1.Status{TypeMeta: metav1.TypeMeta{Kind: "Status", APIVersion: "v1"}, Status: "Failure", Message: err.Error(), Code: 500})
	}
	n := len(parts)
	switch {
	case n >= 5 && parts[0] == "apis" && parts[1] == "admissionregistration.k8s.io" && parts[3] == "validatingadmissionpolicies":
		name := parts[4]
		api := p.cs.AdmissionregistrationV1().ValidatingAdmissionPolicies()
		if r.Method == http.MethodPut {
			if atomic.AddInt32(&p.puts, 1) >= p.from && atomic.LoadInt32(&p.hang) == 1 {
				// read the body first: the server only notices that the client has left once the body is read
				_, _ = io.Copy(io.Discard, r.Body)
				select {
				case <-ctx.Done():
				case <-time.After(30 * time.Second):
				}
				return
			}
			var v admv1.ValidatingAdmissionPolicy
			if err := json.NewDecoder(r.Body).Decode(&v); err != nil {
				fail(err)
				return
			}
			out, err := api.Update(ctx, &v, metav1.UpdateOptions{})
			if err != nil {
				fail(err)
				return
			}
			out.TypeMeta = metav1.TypeMeta{Kind: "ValidatingAdmissionPolicy", APIVersion: "admissionregistration.k8s.io/v1"}
			reply(200, out)
			return
		}
		out, err := api.Get(ctx, name, metav1.GetOptions{})
		if err != nil {
			fail(err)
			return
		}
		out.TypeMeta = metav1.TypeMeta{Kind: "ValidatingAdmissionPolicy", APIVersion: "admissionregistration.k8s.io/v1"}
		reply(200, out)
	case n >= 5 && parts[0] == "apis" && parts[1] == "admissionregistration.k8s.io" && parts[3] == "validatingadmissionpolicybindings":
		out, err := p.cs.AdmissionregistrationV1().ValidatingAdmissionPolicyBindings().Get(ctx, parts[4], metav1.GetOptions{})
		if err != nil {
			fail(err)
			return
		}
		out.TypeMeta = metav1.TypeMeta{Kind: "ValidatingAdmissionPolicyBinding", APIVersion: "admissionregistration.k8s.io/v1"}
		reply(200, out)
	case n >= 5 && parts[0] == "api" && parts[2] == "namespaces" && parts[4] == "configmaps":
		ns := parts[3]
		api := p.cs.CoreV1().ConfigMaps(ns)
		switch {
		case n == 5:
			l, err := api.List(ctx, metav1.ListOptions{})
			if err != nil {
				fail(err)
				return
			}
			l.TypeMeta = metav1.TypeMeta{Kind: "ConfigMapList", APIVersion: "v1"}
			reply(200, l)
		case r.Method == http.MethodPut:
			var c corev1.ConfigMap
			if err := json.NewDecoder(r.Body).Decode(&c); err != nil {
				fail(err)
				return
			}
			out, err := api.Update(ctx, &c, metav1.UpdateOptions{})
			if err != nil {
				fail(err)
				return
			}
			out.TypeMeta = metav1.TypeMeta{Kind: "ConfigMap", APIVersion: "v1"}
			reply(200, out)
		default:
			out, err := api.Get(ctx, parts[5], metav1.GetOptions{})
			if err != nil {
				fail(err)
				return
			}
			out.TypeMeta = metav1.TypeMeta{Kind: "ConfigMap", APIVersion: "v1"}
			reply(200, out)
		}
	default:
		// events and anything else: accepted
		reply(201, map[string]any{"kind": "Event", "apiVersion": "v1", "metadata": map[string]any{"name": "e"}})
	}
}

func TestDeadlineInTheMiddleOfTheWritesNamesItCountsWhatWasWrittenAndTheNextRoundFinishes(t *testing.T) {
	ctx := context.Background()
	c1, c2 := capJSON("one", "urn:krateo:loa:2"), capJSON("two", "urn:krateo:loa:2")
	cs, base := cluster(t, 3, map[string]map[string]string{"alpha": approval(gateJSON(c1, c2))})
	ps := &partialServer{cs: cs, hang: 1, from: 2}
	srv := httptest.NewServer(ps)
	defer srv.Close()
	rc, err := kubernetes.NewForConfig(&rest.Config{Host: srv.URL, Timeout: 10 * time.Second, QPS: 1000, Burst: 1000, ContentConfig: rest.ContentConfig{ContentType: "application/json", AcceptContentTypes: "application/json"}})
	if err != nil {
		t.Fatal(err)
	}
	w := &Writer{Core: rc, Levels: levels, Slots: 3, Namespace: ownNS, RoundDeadline: 800 * time.Millisecond, StatusTimeout: 2 * time.Second,
		Records: &record.Reader{Core: rc, Namespace: recNS, Prefix: recPrefix}}
	_ = base
	start := time.Now()
	rd := w.Reconcile(ctx)
	if took := time.Since(start); took > 4*time.Second {
		t.Fatalf("the round hung for %s", took)
	}
	if !strings.Contains(rd.Abstained, "deadline") {
		t.Fatalf("a deadline in the middle of the writes must be the reason of the round: %+v", rd)
	}
	if rd.Wrote != 1 {
		t.Fatalf("wrote must say how many were really written (one): %+v", rd)
	}
	st, _ := cs.CoreV1().ConfigMaps(ownNS).Get(ctx, StatusName, metav1.GetOptions{})
	var got struct {
		Abstained string `json:"abstained"`
		Wrote     int    `json:"wrote"`
	}
	_ = json.Unmarshal([]byte(st.Data["status"]), &got)
	if !strings.Contains(got.Abstained, "deadline") || got.Wrote != 1 {
		t.Fatalf("the status must name the deadline and the count: %s", st.Data["status"])
	}
	// the server answers again: the next round writes the rest and does not write the first gate again
	atomic.StoreInt32(&ps.hang, 0)
	rd = w.Reconcile(ctx)
	if rd.Abstained != "" || rd.Wrote != 1 {
		t.Fatalf("the next round must finish the rest: %+v", rd)
	}
	if slotOwner(t, cs, 1) == "" || slotOwner(t, cs, 2) == "" {
		t.Fatalf("both gates must be in force: %q %q", slotOwner(t, cs, 1), slotOwner(t, cs, 2))
	}
}
