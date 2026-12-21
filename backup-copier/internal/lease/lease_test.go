package lease

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/copier"
)

// fakeAPI is the three calls of the Lease API with resourceVersion conflicts, like the real one.
type fakeAPI struct {
	mu    sync.Mutex
	lease *object
	rv    int
	calls []string
}

func (f *fakeAPI) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, r.Method)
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
		if f.lease == nil || o.Metadata.ResourceVersion != f.lease.Metadata.ResourceVersion {
			http.Error(w, "conflict", 409)
			return
		}
		f.rv++
		o.Metadata.ResourceVersion = strconv.Itoa(f.rv)
		f.lease = &o
		write(200)
	}
}

func (f *fakeAPI) spec() object {
	f.mu.Lock()
	defer f.mu.Unlock()
	return *f.lease
}

func client(t *testing.T, f *fakeAPI, now func() time.Time) *Client {
	srv := httptest.NewServer(f)
	t.Cleanup(srv.Close)
	return &Client{Base: srv.URL, Namespace: "ns", Token: func() (string, error) { return "tok", nil }, HC: srv.Client(), Now: now, Renew: 20 * time.Millisecond}
}

func TestAcquireCreatesTheLeaseAndASecondHolderIsRefusedNamingTheFirst(t *testing.T) {
	f := &fakeAPI{}
	now := time.Now()
	c := client(t, f, func() time.Time { return now })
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
		t.Fatalf("a released lease is free: %v", err)
	}
	_ = l2.Release(t.Context())
}

func TestAnExpiredLeaseIsTakenOver(t *testing.T) {
	f := &fakeAPI{}
	now := time.Now()
	c := client(t, f, func() time.Time { return now })
	l, _ := c.Acquire(t.Context(), "backup-copy-x", "dead")
	close(l.(*held).stop) // the holder dies: no more renewals, no release
	l.(*held).wg.Wait()
	now = now.Add(2 * time.Minute)
	l2, err := c.Acquire(t.Context(), "backup-copy-x", "run-2")
	if err != nil {
		t.Fatalf("a lease nobody renewed for 60s is free: %v", err)
	}
	if f.spec().Spec.HolderIdentity != "run-2" || f.spec().Spec.LeaseTransitions != 1 {
		t.Fatalf("%+v", f.spec().Spec)
	}
	_ = l2.Release(t.Context())
}

func TestALeaseThatAnotherHolderTookIsReportedLost(t *testing.T) {
	f := &fakeAPI{}
	now := time.Now()
	c := client(t, f, func() time.Time { return now })
	l, _ := c.Acquire(t.Context(), "backup-copy-x", "run-1")
	f.mu.Lock()
	f.lease.Spec.HolderIdentity = "other"
	f.mu.Unlock()
	select {
	case <-l.Lost():
	case <-time.After(5 * time.Second):
		t.Fatal("the loss was not noticed")
	}
}

func TestRenewalKeepsTheLeaseAlive(t *testing.T) {
	f := &fakeAPI{}
	c := client(t, f, nil)
	l, _ := c.Acquire(t.Context(), "backup-copy-x", "run-1")
	first := f.spec().Spec.RenewTime
	time.Sleep(150 * time.Millisecond)
	f.mu.Lock()
	renewed := f.lease.Spec.RenewTime != first
	puts := strings.Count(strings.Join(f.calls, ","), "PUT")
	f.mu.Unlock()
	if !renewed || puts == 0 {
		t.Fatalf("not renewed: %s", strings.Join(f.calls, ","))
	}
	_ = l.Release(t.Context())
}

func TestARefusedAPICallIsAnErrorNotAHolder(t *testing.T) {
	c := client(t, &fakeAPI{}, nil)
	c.Token = func() (string, error) { return "wrong", nil }
	var h *copier.HeldError
	if _, err := c.Acquire(t.Context(), "n", "r"); err == nil || errors.As(err, &h) {
		t.Fatalf("%v", err)
	}
}
