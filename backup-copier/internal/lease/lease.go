// Package lease is a coordination.k8s.io/v1 Lease used as a mutex between the runs of one job. It speaks the Kubernetes REST API
// directly (create, get, update of one Lease in the pod's own namespace) so the copier needs no client library.
package lease

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/copier"
)

const (
	// Duration is how long a lease stays valid without a renewal: a taker waits this long, on its own clock, for the holder's record to
	// change before it takes the lease over (the approach of client-go's leader election).
	Duration = 60 * time.Second
	// RenewDeadline is how long a holder may go without one successful renewal before it declares the lease lost and stops. It is shorter
	// than Duration, so a holder always stops before a taker may take over.
	RenewDeadline = 40 * time.Second
	// Retry is how often a holder renews, and how often a taker looks at the holder's record.
	Retry = 5 * time.Second

	microTime = "2006-01-02T15:04:05.000000Z07:00"
	saDir     = "/var/run/secrets/kubernetes.io/serviceaccount"
)

// Client talks to the API server for one namespace.
type Client struct {
	Base      string // https://host:port
	Namespace string
	Token     func() (string, error) // read on every request: projected tokens rotate
	HC        *http.Client
	Now       func() time.Time
	Duration  time.Duration // 0: Duration
	Deadline  time.Duration // 0: RenewDeadline
	Retry     time.Duration // 0: Retry
	Timeout   time.Duration // one request; 0: the smaller of 10 s and a quarter of the renew deadline
}

// InCluster builds a Client from the pod's service account.
func InCluster() (*Client, error) {
	host, port := os.Getenv("KUBERNETES_SERVICE_HOST"), os.Getenv("KUBERNETES_SERVICE_PORT")
	if host == "" || port == "" {
		return nil, errors.New("not running in a cluster: KUBERNETES_SERVICE_HOST/PORT are not set")
	}
	ns, err := os.ReadFile(saDir + "/namespace")
	if err != nil {
		return nil, fmt.Errorf("the service account token is not mounted: %w", err)
	}
	ca, err := os.ReadFile(saDir + "/ca.crt")
	if err != nil {
		return nil, err
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(ca) {
		return nil, errors.New("ca.crt holds no certificate")
	}
	return &Client{
		Base:      "https://" + net.JoinHostPort(host, port),
		Namespace: strings.TrimSpace(string(ns)),
		Token: func() (string, error) {
			b, err := os.ReadFile(saDir + "/token")
			return strings.TrimSpace(string(b)), err
		},
		HC: &http.Client{Timeout: 15 * time.Second, Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12}}},
	}, nil
}

type object struct {
	APIVersion string `json:"apiVersion"`
	Kind       string `json:"kind"`
	Metadata   struct {
		Name            string `json:"name"`
		Namespace       string `json:"namespace,omitempty"`
		ResourceVersion string `json:"resourceVersion,omitempty"`
	} `json:"metadata"`
	Spec struct {
		HolderIdentity       string `json:"holderIdentity"`
		LeaseDurationSeconds int    `json:"leaseDurationSeconds"`
		AcquireTime          string `json:"acquireTime,omitempty"`
		RenewTime            string `json:"renewTime,omitempty"`
		LeaseTransitions     int    `json:"leaseTransitions"`
	} `json:"spec"`
}

func (c *Client) now() time.Time {
	if c.Now != nil {
		return c.Now()
	}
	return time.Now()
}

func (c *Client) dur() time.Duration {
	if c.Duration > 0 {
		return c.Duration
	}
	return Duration
}

func (c *Client) deadline() time.Duration {
	if c.Deadline > 0 {
		return c.Deadline
	}
	return RenewDeadline
}

func (c *Client) timeout() time.Duration {
	if c.Timeout > 0 {
		return c.Timeout
	}
	return min(10*time.Second, c.deadline()/4)
}

func (c *Client) retry() time.Duration {
	if c.Retry > 0 {
		return c.Retry
	}
	return Retry
}

func (c *Client) url(name string) string {
	u := c.Base + "/apis/coordination.k8s.io/v1/namespaces/" + c.Namespace + "/leases"
	if name != "" {
		u += "/" + name
	}
	return u
}

// do sends one request and returns the status and, for 2xx, the decoded Lease.
func (c *Client) do(ctx context.Context, method, url string, body *object) (int, *object, error) {
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, url, rd)
	if err != nil {
		return 0, nil, err
	}
	tok, err := c.Token()
	if err != nil {
		return 0, nil, fmt.Errorf("read the service account token: %w", err)
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.HC.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode/100 != 2 {
		return resp.StatusCode, nil, fmt.Errorf("%s %s: %s: %s", method, url, resp.Status, strings.TrimSpace(string(data)))
	}
	var o object
	if err := json.Unmarshal(data, &o); err != nil {
		return resp.StatusCode, nil, err
	}
	return resp.StatusCode, &o, nil
}

func (c *Client) stamp(o *object, holder string, fresh bool) {
	now := c.now().UTC().Format(microTime)
	o.Spec.HolderIdentity = holder
	o.Spec.LeaseDurationSeconds = int(c.dur() / time.Second)
	o.Spec.RenewTime = now
	if fresh {
		o.Spec.AcquireTime = now
	}
}

// Acquire takes the lease name for holder. It returns *copier.HeldError when another holder has it.
//
// Whether a holder is alive is judged on this client's own clock, never by comparing the holder's renewTime with it (the two pods'
// clocks may differ): the taker records the resourceVersion it first saw, and looks again every Retry. If the record changes, the
// holder is renewing and the answer is HeldError. If it is unchanged for a whole Duration the holder is dead and the lease is taken over,
// with an update that carries that resourceVersion, so two takers cannot both win. A lease with no holder (released) is taken at once.
func (c *Client) Acquire(ctx context.Context, name, holder string) (copier.Lock, error) {
	var seenRV string
	var seenAt time.Time
	for {
		status, cur, err := c.do(ctx, http.MethodGet, c.url(name), nil)
		switch {
		case status == http.StatusNotFound:
			n := &object{APIVersion: "coordination.k8s.io/v1", Kind: "Lease"}
			n.Metadata.Name, n.Metadata.Namespace = name, c.Namespace
			c.stamp(n, holder, true)
			st, _, cerr := c.do(ctx, http.MethodPost, c.url(""), n)
			if cerr == nil {
				return c.hold(name, holder), nil
			}
			if st != http.StatusConflict {
				return nil, cerr
			}
			continue // created by someone else between our GET and POST: read it
		case err != nil:
			return nil, err
		}
		now := c.now()
		if cur.Spec.HolderIdentity == "" || cur.Spec.HolderIdentity == holder || (seenRV == cur.Metadata.ResourceVersion && now.Sub(seenAt) >= c.dur()) {
			cur.Spec.LeaseTransitions++
			c.stamp(cur, holder, true)
			st, _, uerr := c.do(ctx, http.MethodPut, c.url(name), cur)
			if uerr == nil {
				return c.hold(name, holder), nil
			}
			if st != http.StatusConflict {
				return nil, uerr
			}
			seenRV = "" // somebody else wrote it: look again
			continue
		}
		if seenRV != "" && seenRV != cur.Metadata.ResourceVersion {
			return nil, &copier.HeldError{Name: name, Holder: cur.Spec.HolderIdentity} // its record moved: the holder is renewing
		}
		if seenRV == "" {
			seenRV, seenAt = cur.Metadata.ResourceVersion, now
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(c.retry()):
		}
	}
}

type held struct {
	c            *Client
	name, holder string
	lost         chan struct{}
	stop         chan struct{}
	once         sync.Once
	wg           sync.WaitGroup
	deadline     *time.Timer
}

func (c *Client) hold(name, holder string) *held {
	h := &held{c: c, name: name, holder: holder, lost: make(chan struct{}), stop: make(chan struct{})}
	// The lease is lost when no renewal has succeeded for RenewDeadline: a timer, not a check on the next tick.
	h.deadline = time.AfterFunc(c.deadline(), h.markLost)
	h.wg.Add(1)
	go h.renewLoop()
	return h
}

func (h *held) Lost() <-chan struct{} { return h.lost }

func (h *held) markLost() { h.once.Do(func() { close(h.lost) }) }

// renewLoop renews every Retry. A failed renewal is retried on the next tick and is not a loss by itself; the lease is lost when another
// holder is found on it, or when RenewDeadline passes without one success.
func (h *held) renewLoop() {
	defer h.wg.Done()
	t := time.NewTicker(h.c.retry())
	defer t.Stop()
	for {
		select {
		case <-h.stop:
			return
		case <-t.C:
		}
		// The deadline runs from the START of the attempt that succeeds: the write committed somewhere after t0, so a response that is
		// slow to arrive must not push the deadline later than the moment a taker may take over.
		t0 := h.c.now()
		ctx, cancel := context.WithTimeout(context.Background(), h.c.timeout())
		_, cur, err := h.c.do(ctx, http.MethodGet, h.c.url(h.name), nil)
		if err == nil {
			if cur.Spec.HolderIdentity != h.holder {
				cancel()
				h.markLost()
				return
			}
			h.c.stamp(cur, h.holder, false)
			_, _, err = h.c.do(ctx, http.MethodPut, h.c.url(h.name), cur)
		}
		cancel()
		if err == nil {
			if remaining := h.c.deadline() - h.c.now().Sub(t0); remaining > 0 {
				h.deadline.Reset(remaining)
			} else {
				h.markLost() // the success came too late to count
				return
			}
		}
	}
}

// Release stops renewing and hands the lease back (an empty holder), if it is still ours. A failure is not fatal: it expires.
func (h *held) Release(ctx context.Context) error {
	close(h.stop)
	h.wg.Wait()
	h.deadline.Stop()
	_, cur, err := h.c.do(ctx, http.MethodGet, h.c.url(h.name), nil)
	if err != nil {
		return err
	}
	if cur.Spec.HolderIdentity != h.holder {
		return nil
	}
	cur.Spec.HolderIdentity = ""
	cur.Spec.RenewTime = h.c.now().UTC().Format(microTime)
	_, _, err = h.c.do(ctx, http.MethodPut, h.c.url(h.name), cur)
	return err
}
