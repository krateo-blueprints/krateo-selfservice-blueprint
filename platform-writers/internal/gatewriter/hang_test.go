package gatewriter

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"k8s.io/client-go/kubernetes"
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
