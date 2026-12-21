package copier

import (
	"bytes"
	"context"
	"crypto/md5"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/store"
)

type memObj struct {
	data []byte
	meta map[string]string
	mod  time.Time
}

// memStore is an in-memory bucket that implements both interfaces and records every call.
type memStore struct {
	mu            sync.Mutex
	objs          map[string]*memObj
	ops           []string // "put k", "stat k", "get k", "list p"
	puts          map[string]int
	forbid        map[string]bool                  // Stat answers a non-404 error
	corrupt       bool                             // Put stores a flipped last byte
	corruptMatch  string                           // when set, only keys containing it are corrupted
	limit         int64                            // MaxPutBytes
	onPutCtx      func(ctx context.Context, n int) // like onPut, with the context of the Put
	onPut         func(n int)                      // called after each successful Put of a version object with the number of such puts so far
	failPut       string                           // a Put of a key containing it fails (once armed)
	failManifests int                              // the next N Puts of a manifest part fail
	race          map[string]string                // key -> content that appears just before a Put of that key (another writer won)
	listErr       error
	clock         time.Time
}

func newMem() *memStore {
	return &memStore{objs: map[string]*memObj{}, puts: map[string]int{}, forbid: map[string]bool{}, clock: time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)}
}

func (m *memStore) set(key, content string) {
	m.clock = m.clock.Add(time.Minute)
	m.objs[key] = &memObj{data: []byte(content), meta: map[string]string{}, mod: m.clock}
}

func etagOf(b []byte) string { s := md5.Sum(b); return hex.EncodeToString(s[:]) }

func (m *memStore) List(_ context.Context, prefix string) ([]store.Object, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.ops = append(m.ops, "list "+prefix)
	if m.listErr != nil {
		return nil, m.listErr
	}
	var out []store.Object
	for k, o := range m.objs {
		if strings.HasPrefix(k, prefix) {
			out = append(out, store.Object{Key: k, Size: int64(len(o.data)), ETag: etagOf(o.data), LastModified: o.mod})
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Key < out[j].Key })
	return out, nil
}

func (m *memStore) Get(_ context.Context, key string) (io.ReadCloser, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.ops = append(m.ops, "get "+key)
	o, ok := m.objs[key]
	if !ok {
		return nil, store.ErrNotFound
	}
	return io.NopCloser(bytes.NewReader(o.data)), nil
}

func (m *memStore) Stat(_ context.Context, key string) (store.Info, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.ops = append(m.ops, "stat "+key)
	if m.forbid[key] {
		return store.Info{}, errors.New("403 AccessDenied")
	}
	o, ok := m.objs[key]
	if !ok {
		return store.Info{}, store.ErrNotFound
	}
	um := map[string]string{}
	for k, v := range o.meta {
		um[k] = v
	}
	return store.Info{Size: int64(len(o.data)), ETag: etagOf(o.data), LastModified: o.mod, User: um}, nil
}

func (m *memStore) Put(ctx context.Context, key string, r io.Reader, size int64, meta map[string]string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.ops = append(m.ops, "put "+key)
	m.puts[key]++
	if (strings.Contains(key, "/_manifests/") || strings.Contains(key, "/_index/")) && ctx.Err() != nil {
		return ctx.Err() // a manifest written on a cancelled context is lost
	}
	if m.failPut != "" && strings.Contains(key, m.failPut) {
		return errors.New("injected: the write failed")
	}
	if m.failManifests > 0 && strings.Contains(key, "/_manifests/") {
		m.failManifests--
		return errors.New("injected: the manifest write failed")
	}
	if c, ok := m.race[key]; ok {
		m.objs[key] = &memObj{data: []byte(c), meta: map[string]string{}, mod: time.Now()}
	}
	if _, ok := m.objs[key]; ok {
		return fmt.Errorf("%w: %s", store.ErrExists, key) // a write-once bucket refuses
	}
	b, err := io.ReadAll(r)
	if err != nil {
		return err
	}
	if int64(len(b)) != size {
		return errors.New("size mismatch")
	}
	if m.corrupt && len(b) > 0 && strings.Contains(key, m.corruptMatch) {
		b[len(b)-1] ^= 0xff
	}
	mm := map[string]string{}
	for k, v := range meta {
		mm[k] = v
	}
	m.objs[key] = &memObj{data: b, meta: mm, mod: time.Now()}
	if m.onPut != nil && strings.Contains(key, "/objects/") {
		n := 0
		for k := range m.objs {
			if strings.Contains(k, "/objects/") {
				n++
			}
		}
		m.onPut(n)
	}
	if m.onPutCtx != nil && strings.Contains(key, "/objects/") {
		n := 0
		for k := range m.objs {
			if strings.Contains(k, "/objects/") {
				n++
			}
		}
		m.onPutCtx(ctx, n)
	}
	return nil
}

func (m *memStore) count(prefix string) int {
	n := 0
	for _, op := range m.ops {
		if strings.HasPrefix(op, prefix) {
			n++
		}
	}
	return n
}

func (m *memStore) index(op string) int {
	for i, o := range m.ops {
		if o == op {
			return i
		}
	}
	return -1
}

func run(t *testing.T, src, dst *memStore, cfg Config) Result {
	t.Helper()
	if cfg.Job == "" {
		cfg.Job = "j"
	}
	c := &Copier{Src: src, Dst: dst, Log: slog.New(slog.NewTextHandler(io.Discard, nil)), Conf: cfg}
	return c.Run(context.Background())
}

func (m *memStore) MaxPutBytes() int64 { return m.limit }
