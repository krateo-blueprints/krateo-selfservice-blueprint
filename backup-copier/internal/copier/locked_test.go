package copier

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/store"
)

type verObj struct {
	v    store.Version
	data []byte
	ret  store.Retention
}

// memVersions is a versioned source: it is a store.Source (so it can be a Copier's Src) and a store.VersionSource.
type memVersions struct {
	vers   []verObj
	retErr error
}

func (m *memVersions) List(context.Context, string) ([]store.Object, error) {
	return nil, errors.New("locked-versions must list versions, not objects")
}
func (m *memVersions) Get(context.Context, string) (io.ReadCloser, error) {
	return nil, errors.New("locked-versions must read a version, not the latest")
}

func (m *memVersions) add(key, id, content string, mod time.Time, ret store.Retention) {
	b := []byte(content)
	m.vers = append(m.vers, verObj{v: store.Version{Key: key, VersionID: id, Size: int64(len(b)), ETag: etagOf(b), LastModified: mod}, data: b, ret: ret})
}

func (m *memVersions) marker(key, id string, mod time.Time) {
	m.vers = append(m.vers, verObj{v: store.Version{Key: key, VersionID: id, LastModified: mod, DeleteMarker: true, IsLatest: true}})
}

func (m *memVersions) ListVersions(_ context.Context, prefix string) ([]store.Version, error) {
	var out []store.Version
	for _, o := range m.vers {
		if strings.HasPrefix(o.v.Key, prefix) {
			out = append(out, o.v)
		}
	}
	return out, nil
}

func (m *memVersions) find(key, id string) *verObj {
	for i := range m.vers {
		if m.vers[i].v.Key == key && m.vers[i].v.VersionID == id {
			return &m.vers[i]
		}
	}
	return nil
}

func (m *memVersions) GetVersion(_ context.Context, key, id string) (io.ReadCloser, error) {
	o := m.find(key, id)
	if o == nil {
		return nil, store.ErrNotFound
	}
	return io.NopCloser(bytes.NewReader(o.data)), nil
}

func (m *memVersions) Retention(_ context.Context, key, id string) (store.Retention, error) {
	if m.retErr != nil {
		return store.Retention{}, m.retErr
	}
	if o := m.find(key, id); o != nil {
		return o.ret, nil
	}
	return store.Retention{}, store.ErrNotFound
}

var (
	t0    = time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC)
	until = time.Date(2027, 6, 1, 0, 0, 0, 0, time.UTC)
	comp  = store.Retention{Mode: "COMPLIANCE", Until: until}
)

func lockedRun(t *testing.T, src *memVersions, dst *memStore, runID string, at time.Time) Result {
	t.Helper()
	c := &Copier{Src: src, Dst: dst, Log: discard(), Now: func() time.Time { return at },
		Conf: Config{Job: "rec", RunID: runID, Layout: LayoutLockedVersions, SrcPrefix: "rec", DstPrefix: "turin/rec"}}
	return c.Run(context.Background())
}

func fixture() *memVersions {
	s := &memVersions{}
	s.add("rec/a.bin", "v1", "first", t0, comp)
	s.add("rec/a.bin", "v2", "second", t0.Add(time.Hour), comp)
	s.add("rec/dir/b.bin", "null", "bee", t0, store.Retention{LegalHold: "ON"})
	s.marker("rec/gone.bin", "m1", t0)
	s.add("rec/gone.bin", "g1", "gone", t0.Add(-time.Hour), store.Retention{Mode: "GOVERNANCE", Until: until})
	return s
}

func manifestsOf(t *testing.T, dst *memStore) map[string]Manifest {
	t.Helper()
	out := map[string]Manifest{}
	for k, o := range dst.objs {
		if strings.Contains(k, "/_manifests/") {
			var m Manifest
			if err := json.Unmarshal(o.data, &m); err != nil {
				t.Fatalf("manifest %s: %v", k, err)
			}
			out[k] = m
		}
	}
	return out
}

func TestCopyKeyIsDeterministicAndNeverCollides(t *testing.T) {
	type kv struct{ k, v string }
	cases := []kv{{"a", "x"}, {"a/x", "y"}, {"a", "x/y"}, {"a/x/y", "z"}, {"a", "x%2Fy"}, {"a/", "v"}, {"a b", "v 1"}, {"é", "v"}, {"objects/a", "v"}}
	seen := map[string]kv{}
	for _, c := range cases {
		ck := CopyKey(c.k, c.v)
		if again := CopyKey(c.k, c.v); again != ck {
			t.Errorf("not deterministic: %q vs %q", ck, again)
		}
		if prev, dup := seen[ck]; dup {
			t.Errorf("%v and %v both map to %q", prev, c, ck)
		}
		seen[ck] = c
		k, v, ok := ParseCopyKey(ck)
		if !ok || k != c.k || v != c.v {
			t.Errorf("%v -> %q -> (%q,%q,%v)", c, ck, k, v, ok)
		}
	}
	if got := CopyKey("a/b.bin", "v1"); got != "objects/a/b.bin/v1" {
		t.Errorf("shape changed: %q", got)
	}
	for _, bad := range []string{"", "a/b", "objects/", "objects/a", "objects/a/", "objects//v", "objects/a/%zz"} {
		if _, _, ok := ParseCopyKey(bad); ok {
			t.Errorf("%q parsed", bad)
		}
	}
}

func TestEveryVersionIsCopiedOnceAndTheDestinationIsNeverListed(t *testing.T) {
	src, dst := fixture(), newMem()
	res := lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	if res.Result != "ok" || res.Copied != 4 || res.Skipped != 0 {
		t.Fatalf("%+v", res)
	}
	for _, k := range []string{"turin/rec/objects/a.bin/v1", "turin/rec/objects/a.bin/v2", "turin/rec/objects/dir/b.bin/null", "turin/rec/objects/gone.bin/g1"} {
		if _, ok := dst.objs[k]; !ok {
			t.Errorf("missing %s", k)
		}
	}
	if string(dst.objs["turin/rec/objects/a.bin/v1"].data) != "first" || string(dst.objs["turin/rec/objects/a.bin/v2"].data) != "second" {
		t.Error("the two versions of a.bin did not keep their own content")
	}
	if n := dst.count("list"); n != 0 {
		t.Errorf("the destination was listed %d times", n)
	}
	for k, n := range dst.puts {
		if n != 1 {
			t.Errorf("%s written %d times", k, n)
		}
	}
	if res.Newest != t0.Add(time.Hour).Format(time.RFC3339) {
		t.Errorf("newest %q", res.Newest)
	}
}

func TestManifestContent(t *testing.T) {
	src, dst := fixture(), newMem()
	lockedRun(t, src, dst, "run-1", time.Date(2026, 12, 2, 3, 4, 5, 0, time.UTC))
	ms := manifestsOf(t, dst)
	m, ok := ms["turin/rec/_manifests/20261202T030405Z-run-1.json"]
	if len(ms) != 1 || !ok {
		t.Fatalf("manifests: %v", ms)
	}
	if m.Format != ManifestFormat || m.Job != "rec" || m.RunID != "run-1" || len(m.Versions) != 4 {
		t.Fatalf("%+v", m)
	}
	want := map[string]ManifestVersion{
		"a.bin/v1":       {Key: "a.bin", SourceVersionID: "v1", CopyKey: "objects/a.bin/v1", Size: 5, LockMode: "COMPLIANCE", RetainUntil: "2027-06-01T00:00:00Z", Status: "copied"},
		"a.bin/v2":       {Key: "a.bin", SourceVersionID: "v2", CopyKey: "objects/a.bin/v2", Size: 6, LockMode: "COMPLIANCE", RetainUntil: "2027-06-01T00:00:00Z", Status: "copied"},
		"dir/b.bin/null": {Key: "dir/b.bin", SourceVersionID: "null", CopyKey: "objects/dir/b.bin/null", Size: 3, LegalHold: "ON", Status: "copied"},
		"gone.bin/g1":    {Key: "gone.bin", SourceVersionID: "g1", CopyKey: "objects/gone.bin/g1", Size: 4, LockMode: "GOVERNANCE", RetainUntil: "2027-06-01T00:00:00Z", Status: "copied"},
	}
	for _, v := range m.Versions {
		w, ok := want[v.Key+"/"+v.SourceVersionID]
		if !ok {
			t.Errorf("unexpected %+v", v)
			continue
		}
		w.SHA256, w.LastModified = v.SHA256, v.LastModified
		if v != w {
			t.Errorf("got %+v want %+v", v, w)
		}
		if got := sha(dst.objs["turin/rec/"+v.CopyKey].data); v.SHA256 != got {
			t.Errorf("%s sha %s, bytes hash to %s", v.CopyKey, v.SHA256, got)
		}
		if v.LastModified == "" {
			t.Errorf("%s has no last_modified", v.CopyKey)
		}
	}
}

func TestASecondRunWritesNothingAndNoManifest(t *testing.T) {
	src, dst := fixture(), newMem()
	lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	before := len(dst.objs)
	res := lockedRun(t, src, dst, "run-2", t0.Add(48*time.Hour))
	if res.Result != "ok" || res.Copied != 0 || res.Skipped != 4 {
		t.Fatalf("%+v", res)
	}
	if len(dst.objs) != before {
		t.Errorf("the second run wrote %d objects", len(dst.objs)-before)
	}
	for k, n := range dst.puts {
		if n != 1 {
			t.Errorf("%s written %d times", k, n)
		}
	}
}

func TestANewVersionAloneIsCopiedAndListedInItsOwnManifest(t *testing.T) {
	src, dst := fixture(), newMem()
	lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	src.add("rec/a.bin", "v3", "third", t0.Add(2*time.Hour), comp)
	res := lockedRun(t, src, dst, "run-2", t0.Add(48*time.Hour))
	if res.Copied != 1 || res.Skipped != 4 {
		t.Fatalf("%+v", res)
	}
	ms := manifestsOf(t, dst)
	if len(ms) != 2 {
		t.Fatalf("manifests: %d", len(ms))
	}
	m := ms["turin/rec/_manifests/20261203T100000Z-run-2.json"]
	if len(m.Versions) != 1 || m.Versions[0].SourceVersionID != "v3" {
		t.Errorf("%+v", m)
	}
}

func TestAVersionWrittenByARunThatDiedBeforeItsManifestIsListedByTheNextRun(t *testing.T) {
	src, dst := fixture(), newMem()
	lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	// the crash: the objects are there, the manifest never was
	for k := range dst.objs {
		if strings.Contains(k, "/_manifests/") {
			delete(dst.objs, k)
		}
	}
	res := lockedRun(t, src, dst, "run-2", t0.Add(48*time.Hour))
	if res.Result != "ok" || res.Copied != 0 || res.Skipped != 4 {
		t.Fatalf("%+v", res)
	}
	ms := manifestsOf(t, dst)
	if len(ms) != 1 {
		t.Fatalf("manifests %d", len(ms))
	}
	for _, m := range ms {
		if len(m.Versions) != 4 {
			t.Fatalf("%+v", m)
		}
		for _, v := range m.Versions {
			if v.Status != "present" {
				t.Errorf("%+v", v)
			}
			if v.Key == "a.bin" && (v.LockMode != "COMPLIANCE" || v.RetainUntil != "2027-06-01T00:00:00Z") {
				t.Errorf("the lock recorded at copy time was lost: %+v", v)
			}
		}
	}
}

func TestAnExistingObjectWithOtherContentIsAMismatchAndIsLeftAlone(t *testing.T) {
	src, dst := fixture(), newMem()
	dst.set("turin/rec/objects/a.bin/v1", "FIRST") // same size, other content
	res := lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	if res.Result != "failed" || res.Reason != ReasonMismatch {
		t.Fatalf("%+v", res)
	}
	if string(dst.objs["turin/rec/objects/a.bin/v1"].data) != "FIRST" || dst.puts["turin/rec/objects/a.bin/v1"] != 0 {
		t.Error("the planted object was touched")
	}
	if res.Copied != 3 {
		t.Errorf("the other versions are still copied: %+v", res)
	}
}

func TestAWrongReadBackIsVerifyFailure(t *testing.T) {
	src, dst := fixture(), newMem()
	dst.corrupt = true
	res := lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	if res.Result != "failed" || res.Reason != ReasonVerify || res.Copied != 0 {
		t.Fatalf("%+v", res)
	}
	if len(manifestsOf(t, dst)) != 0 {
		t.Error("a manifest listed versions that did not verify")
	}
}

func TestAnUnreadableRetentionFailsThatVersionAtTheSource(t *testing.T) {
	src, dst := fixture(), newMem()
	src.retErr = errors.New("boom")
	res := lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	if res.Result != "failed" || res.Reason != ReasonSource || res.Copied != 0 {
		t.Fatalf("%+v", res)
	}
	if len(dst.objs) != 0 {
		t.Errorf("wrote %d objects without knowing their lock", len(dst.objs))
	}
}

func TestAManifestKeyThatExistsIsNeverReplaced(t *testing.T) {
	src, dst := fixture(), newMem()
	at := t0.Add(24 * time.Hour)
	dst.set("turin/rec/"+ManifestKey(at, "run-1"), "not a manifest")
	res := lockedRun(t, src, dst, "run-1", at)
	if res.Result != "failed" || res.Reason != ReasonDestination {
		t.Fatalf("%+v", res)
	}
	if string(dst.objs["turin/rec/"+ManifestKey(at, "run-1")].data) != "not a manifest" {
		t.Error("replaced")
	}
}

func TestASourceThatCannotListVersionsIsRefused(t *testing.T) {
	c := &Copier{Src: newMem(), Dst: newMem(), Log: discard(), Conf: Config{Job: "j", Layout: LayoutLockedVersions}}
	if res := c.Run(context.Background()); res.Result != "failed" || res.Reason != ReasonSource {
		t.Fatalf("%+v", res)
	}
}

func TestNothingToCopyWritesNoManifest(t *testing.T) {
	src, dst := &memVersions{}, newMem()
	src.marker("rec/x", "m", t0)
	res := lockedRun(t, src, dst, "run-1", t0)
	if res.Result != "ok" || res.Copied != 0 || len(dst.objs) != 0 {
		t.Fatalf("%+v %d", res, len(dst.objs))
	}
}

func discard() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

func sha(b []byte) string { s := sha256.Sum256(b); return hex.EncodeToString(s[:]) }
