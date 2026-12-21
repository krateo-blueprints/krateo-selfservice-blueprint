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
	// Duration is how long a lease stays valid without a renewal: a run that died frees its job after this long.
	Duration = 60 * time.Second
	// Renew is how often a running copier renews it.
	Renew = 20 * time.Second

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
	Duration  time.Duration
	Renew     time.Duration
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

func (c *Client) renew() time.Duration {
	if c.Renew > 0 {
		return c.Renew
	}
	return Renew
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

func expired(o *object, now time.Time) bool {
	if o.Spec.HolderIdentity == "" {
		return true
	}
	renewed, err := time.Parse(time.RFC3339Nano, o.Spec.RenewTime)
	if err != nil {
		return true
	}
	d := time.Duration(o.Spec.LeaseDurationSeconds) * time.Second
	return now.After(renewed.Add(d))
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

// Acquire takes the lease name for holder. It returns *copier.HeldError when another holder has it and it has not expired. An expired
// lease (its holder died without releasing it) is taken over with an update that carries the resourceVersion that was read, so two
// takers cannot both win.
func (c *Client) Acquire(ctx context.Context, name, holder string) (copier.Lock, error) {
	for attempt := 0; attempt < 3; attempt++ {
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
			if st == http.StatusConflict {
				continue // someone created it between our GET and POST: read it
			}
			return nil, cerr
		case err != nil:
			return nil, err
		}
		if cur.Spec.HolderIdentity != "" && cur.Spec.HolderIdentity != holder && !expired(cur, c.now()) {
			return nil, &copier.HeldError{Name: name, Holder: cur.Spec.HolderIdentity}
		}
		cur.Spec.LeaseTransitions++
		c.stamp(cur, holder, true)
		st, _, uerr := c.do(ctx, http.MethodPut, c.url(name), cur)
		if uerr == nil {
			return c.hold(name, holder), nil
		}
		if st == http.StatusConflict {
			continue
		}
		return nil, uerr
	}
	return nil, &copier.HeldError{Name: name, Holder: "(contended)"}
}

type held struct {
	c            *Client
	name, holder string
	lost         chan struct{}
	stop         chan struct{}
	once         sync.Once
	wg           sync.WaitGroup
}

func (c *Client) hold(name, holder string) *held {
	h := &held{c: c, name: name, holder: holder, lost: make(chan struct{}), stop: make(chan struct{})}
	h.wg.Add(1)
	go h.renewLoop()
	return h
}

func (h *held) Lost() <-chan struct{} { return h.lost }

func (h *held) markLost() { h.once.Do(func() { close(h.lost) }) }

// renewLoop renews every Renew. The lease is lost when another holder is found on it, or when no renewal has succeeded for a whole
// Duration (then it may be taken by someone else).
func (h *held) renewLoop() {
	defer h.wg.Done()
	t := time.NewTicker(h.c.renew())
	defer t.Stop()
	last := h.c.now()
	for {
		select {
		case <-h.stop:
			return
		case <-t.C:
		}
		ctx, cancel := context.WithTimeout(context.Background(), h.c.renew())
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
			last = h.c.now()
		} else if h.c.now().Sub(last) >= h.c.dur() {
			h.markLost()
			return
		}
	}
}

// Release stops renewing and hands the lease back (an empty holder), if it is still ours. A failure is not fatal: it expires.
func (h *held) Release(ctx context.Context) error {
	close(h.stop)
	h.wg.Wait()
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
