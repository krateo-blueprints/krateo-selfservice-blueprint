package lease

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
	"sync"
	"testing"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/copier"
)

// fakeAPI is the three calls of the Lease API with resourceVersion conflicts, like the real one. failPuts makes the next N PUTs answer
// 500 (-1: all of them); every PUT is announced on puts, so a test waits for an event instead of sleeping.
type fakeAPI struct {
	mu       sync.Mutex
	lease    *object
	rv       int
	failPuts int
	slow     int           // the next N successful PUTs commit at once and answer after delay
	delay    time.Duration // see slow
	then     bool          // after the slow ones every PUT fails
	commitAt time.Time     // when the last successful PUT committed
	puts     chan string   // "ok" or "fail" per PUT
}

func newAPI() *fakeAPI { return &fakeAPI{puts: make(chan string, 1000)} }

func (f *fakeAPI) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if r.Header.Get("Authorization") != "Bearer tok" {
		http.Error(w, "no", 401)
		return
	}
	write := func(code int) { w.WriteHeader(code); _ = json.NewEncoder(w).Encode(f.lease) }
	switch r.Method {
	case http.MethodGet:
		if f.lease == nil {
			http.Error(w, `{"reason":"NotFound"}`, 404)
			return
		}
		write(200)
	case http.MethodPost:
		if f.lease != nil {
			http.Error(w, "exists", 409)
			return
		}
		var o object
		b, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(b, &o)
		f.rv++
		o.Metadata.ResourceVersion = strconv.Itoa(f.rv)
		f.lease = &o
		write(201)
	case http.MethodPut:
		var o object
		b, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(b, &o)
		if f.failPuts != 0 {
			if f.failPuts > 0 {
				f.failPuts--
			}
			f.note("fail")
			http.Error(w, "boom", 500)
			return
		}
		if f.lease == nil || o.Metadata.ResourceVersion != f.lease.Metadata.ResourceVersion {
			http.Error(w, "conflict", 409)
			return
		}
		f.rv++
		o.Metadata.ResourceVersion = strconv.Itoa(f.rv)
		f.lease = &o
		f.commitAt = time.Now()
		f.note("ok")
		if f.slow > 0 {
			f.slow--
			if f.slow == 0 && f.then {
				f.failPuts = -1
			}
			d := f.delay
			f.mu.Unlock()
			time.Sleep(d) // the response is slow; the write has committed
			f.mu.Lock()
		}
		write(200)
	}
}

func (f *fakeAPI) note(r string) {
	select {
	case f.puts <- r:
	default:
	}
}

func (f *fakeAPI) spec() object {
	f.mu.Lock()
	defer f.mu.Unlock()
	return *f.lease
}

func (f *fakeAPI) set(fn func()) { f.mu.Lock(); defer f.mu.Unlock(); fn() }

// next waits for the next PUT the API sees.
func (f *fakeAPI) next(t *testing.T) string {
	t.Helper()
	select {
	case r := <-f.puts:
		return r
	case <-time.After(10 * time.Second):
		t.Fatal("no renewal was attempted")
		return ""
	}
}

// client has a lease of 300 ms, a renew deadline of 150 ms and a retry of 10 ms: the same shape as 60 s, 40 s and 5 s.
func client(t *testing.T, f *fakeAPI, now func() time.Time) *Client {
	srv := httptest.NewServer(f)
	t.Cleanup(srv.Close)
	return &Client{Base: srv.URL, Namespace: "ns", Token: func() (string, error) { return "tok", nil }, HC: srv.Client(), Now: now,
		Duration: 300 * time.Millisecond, Deadline: 150 * time.Millisecond, Retry: 10 * time.Millisecond}
}

func TestAHolderThatKeepsRenewingRefusesASecondHolderNamingIt(t *testing.T) {
	f := newAPI()
	c := client(t, f, nil)
	l, err := c.Acquire(t.Context(), "backup-copy-x", "run-1")
	if err != nil {
		t.Fatal(err)
	}
	var h *copier.HeldError
	if _, err := c.Acquire(t.Context(), "backup-copy-x", "run-2"); !errors.As(err, &h) || h.Holder != "run-1" {
		t.Fatalf("%v", err)
	}
	if err := l.Release(t.Context()); err != nil {
		t.Fatal(err)
	}
	if f.spec().Spec.HolderIdentity != "" {
		t.Fatalf("released: %+v", f.spec().Spec)
	}
	l2, err := c.Acquire(t.Context(), "backup-copy-x", "run-2")
	if err != nil {
		t.Fatalf("a released lease is free at once: %v", err)
	}
	_ = l2.Release(t.Context())
}

// The holder's clock is a year behind: its renewTime looks ancient to the taker. It is still renewing, so it is never taken over.
func TestAHolderWhoseClockIsSkewedButKeepsRenewingIsNeverTakenOver(t *testing.T) {
	f := newAPI()
	holderClock := client(t, f, func() time.Time { return time.Now().AddDate(-1, 0, 0) })
	if _, err := holderClock.Acquire(t.Context(), "backup-copy-x", "old-clock"); err != nil {
		t.Fatal(err)
	}
	if f.spec().Spec.RenewTime[:4] >= strconv.Itoa(time.Now().Year()) {
		t.Fatalf("the test needs an ancient renewTime: %s", f.spec().Spec.RenewTime)
	}
	taker := client(t, f, nil)
	var h *copier.HeldError
	if _, err := taker.Acquire(t.Context(), "backup-copy-x", "run-2"); !errors.As(err, &h) || h.Holder != "old-clock" {
		t.Fatalf("a renewing holder must not be taken over whatever its clock says: %v", err)
	}
}

func TestALeaseNobodyRenewsIsTakenOverOnlyAfterAFullDurationOnTheTakersClock(t *testing.T) {
	f := newAPI()
	c := client(t, f, nil)
	l, _ := c.Acquire(t.Context(), "backup-copy-x", "dead")
	close(l.(*held).stop) // the holder dies: no more renewals, no release
	l.(*held).wg.Wait()
	start := time.Now()
	l2, err := c.Acquire(t.Context(), "backup-copy-x", "run-2")
	if err != nil {
		t.Fatalf("a lease nobody renews is free after its duration: %v", err)
	}
	if took := time.Since(start); took < c.Duration {
		t.Fatalf("taken after %v, before a full duration (%v)", took, c.Duration)
	}
	if f.spec().Spec.HolderIdentity != "run-2" || f.spec().Spec.LeaseTransitions != 1 {
		t.Fatalf("%+v", f.spec().Spec)
	}
	_ = l2.Release(t.Context())
}

func TestALeaseThatAnotherHolderTookIsReportedLostAtOnce(t *testing.T) {
	f := newAPI()
	c := client(t, f, nil)
	l, _ := c.Acquire(t.Context(), "backup-copy-x", "run-1")
	f.set(func() { f.lease.Spec.HolderIdentity = "other" })
	select {
	case <-l.Lost():
	case <-time.After(5 * time.Second):
		t.Fatal("the loss was not noticed")
	}
}

func TestRenewalChangesTheRecordSoATakerSeesALiveHolder(t *testing.T) {
	f := newAPI()
	c := client(t, f, nil)
	l, _ := c.Acquire(t.Context(), "backup-copy-x", "run-1")
	first := f.spec().Spec.RenewTime
	for f.next(t) != "ok" {
	}
	if f.spec().Spec.RenewTime == first {
		t.Fatal("a renewal must write a new renewTime")
	}
	select {
	case <-l.Lost():
		t.Fatal("a renewing holder lost its lease")
	default:
	}
	_ = l.Release(t.Context())
}

func TestOneFailedRenewalDoesNotLoseTheLease(t *testing.T) {
	f := newAPI()
	c := client(t, f, nil)
	c.Deadline = 5 * time.Second // far longer than the failures below: only the deadline may declare a loss
	l, _ := c.Acquire(t.Context(), "backup-copy-x", "run-1")
	f.set(func() { f.failPuts = 2 })
	for fails := 0; fails < 2; { // renewals that were already in flight may still report ok first
		if f.next(t) == "fail" {
			fails++
		}
	}
	for f.next(t) != "ok" { // and the next tick renews
	}
	select {
	case <-l.Lost():
		t.Fatal("a transient renewal failure must not lose the lease")
	default:
	}
	_ = l.Release(t.Context())
}

func TestNoSuccessfulRenewalWithinTheDeadlineLosesTheLease(t *testing.T) {
	f := newAPI()
	c := client(t, f, nil)
	l, _ := c.Acquire(t.Context(), "backup-copy-x", "run-1")
	f.set(func() { f.failPuts = -1 })
	select {
	case <-l.Lost():
	case <-time.After(10 * time.Second):
		t.Fatal("the deadline passed without a renewal and the lease was not declared lost")
	}
	if c.Deadline >= c.Duration {
		t.Fatal("the renew deadline must be shorter than the lease duration")
	}
}

func TestARefusedAPICallIsAnErrorNotAHolder(t *testing.T) {
	c := client(t, newAPI(), nil)
	c.Token = func() (string, error) { return "wrong", nil }
	var h *copier.HeldError
	if _, err := c.Acquire(t.Context(), "n", "r"); err == nil || errors.As(err, &h) {
		t.Fatalf("%v", err)
	}
}

func TestTheDefaultsKeepTheDeadlineBelowTheDuration(t *testing.T) {
	if !(RenewDeadline < Duration && Retry < RenewDeadline) || Duration != 60*time.Second || RenewDeadline != 40*time.Second || Retry != 5*time.Second {
		t.Fatal(Duration, RenewDeadline, Retry)
	}
}

// A renewal that succeeds with a slow response is measured from when it was SENT: the loss is declared by sent+deadline, not by
// response+deadline (which would leave a taker free to take over at the same moment the holder still believes it holds the lease).
func TestTheDeadlineRunsFromTheStartOfTheLastSuccessfulRenewalNotFromItsResponse(t *testing.T) {
	f := newAPI()
	c := client(t, f, nil)
	c.Deadline, c.Timeout = 600*time.Millisecond, 5*time.Second
	l, _ := c.Acquire(t.Context(), "backup-copy-x", "run-1")
	f.set(func() { f.slow, f.delay, f.then = 1, 500*time.Millisecond, true })
	select {
	case <-l.Lost():
	case <-time.After(10 * time.Second):
		t.Fatal("never lost")
	}
	lostAt := time.Now()
	f.mu.Lock()
	sent := f.commitAt
	f.mu.Unlock()
	if after := lostAt.Sub(sent); after > c.Deadline+250*time.Millisecond {
		t.Fatalf("lost %v after the last renewal was sent: the deadline is %v (measured from the response it would be %v)", after, c.Deadline, c.Deadline+500*time.Millisecond)
	}
}
