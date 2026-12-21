package copier

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/store"
)

type verObj struct {
	v    store.Version
	data []byte
	ret  store.Retention
}

// memVersions is a versioned source: a store.Source (so it can be a Copier's Src) and a store.VersionSource. Its listing is in the
// order an S3 store gives it: by key, newest version first.
type memVersions struct {
	vers   []verObj
	retErr error
	gets   int
}

func (m *memVersions) List(context.Context, string) ([]store.Object, error) {
	return nil, errors.New("locked-versions must list versions, not objects")
}
func (m *memVersions) Get(context.Context, string) (io.ReadCloser, error) {
	return nil, errors.New("locked-versions must read a version, not the latest")
}

// add appends a version; call it oldest first per key: it fixes IsLatest on the key's versions and keeps listing order newest first.
func (m *memVersions) add(key, id, content string, mod time.Time, ret store.Retention) {
	b := []byte(content)
	nv := verObj{v: store.Version{Key: key, VersionID: id, Size: int64(len(b)), ETag: etagOf(b), LastModified: mod, IsLatest: true}, data: b, ret: ret}
	at := len(m.vers)
	for i := range m.vers {
		if m.vers[i].v.Key == key {
			m.vers[i].v.IsLatest = false
			if at == len(m.vers) || i < at {
				at = i
			}
		}
	}
	m.vers = append(m.vers, verObj{})
	copy(m.vers[at+1:], m.vers[at:])
	m.vers[at] = nv
}

func (m *memVersions) marker(key, id string, mod time.Time) {
	m.add(key, id, "", mod, store.Retention{})
	m.vers[m.indexOf(key, id)].v.DeleteMarker = true
}

func (m *memVersions) indexOf(key, id string) int {
	for i := range m.vers {
		if m.vers[i].v.Key == key && m.vers[i].v.VersionID == id {
			return i
		}
	}
	return -1
}

func (m *memVersions) ListVersions(_ context.Context, prefix string, fn func(store.Version) error) error {
	for _, o := range append([]verObj(nil), m.vers...) {
		if strings.HasPrefix(o.v.Key, prefix) {
			if err := fn(o.v); err != nil {
				return err
			}
		}
	}
	return nil
}

// expire removes a version from the source, as a lifecycle rule does once its retention is over: what is left keeps its IsLatest.
func (m *memVersions) expire(key, id string) {
	i := m.indexOf(key, id)
	m.vers = append(m.vers[:i], m.vers[i+1:]...)
}

func (m *memVersions) GetVersion(_ context.Context, key, id string) (io.ReadCloser, error) {
	i := m.indexOf(key, id)
	if i < 0 {
		return nil, store.ErrNotFound
	}
	m.gets++
	return io.NopCloser(bytes.NewReader(m.vers[i].data)), nil
}

func (m *memVersions) Retention(_ context.Context, key, id string) (store.Retention, error) {
	if m.retErr != nil {
		return store.Retention{}, m.retErr
	}
	if i := m.indexOf(key, id); i >= 0 {
		return m.vers[i].ret, nil
	}
	return store.Retention{}, store.ErrNotFound
}

func (m *memVersions) setRet(key, id string, r store.Retention) { m.vers[m.indexOf(key, id)].ret = r }

var (
	t0    = time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC)
	until = time.Date(2027, 6, 1, 0, 0, 0, 0, time.UTC)
	comp  = store.Retention{Mode: "COMPLIANCE", Until: until}
)

func lockedRun(t *testing.T, src *memVersions, dst *memStore, runID string, at time.Time) Result {
	t.Helper()
	return lockedRunWith(t, src, dst, runID, at, "rec", "turin/rec")
}

func lockedRunWith(t *testing.T, src *memVersions, dst *memStore, runID string, at time.Time, srcPrefix, dstPrefix string) Result {
	t.Helper()
	c := &Copier{Src: src, Dst: dst, Log: discard(), Now: func() time.Time { return at },
		Conf: Config{Job: "rec", RunID: runID, Layout: LayoutLockedVersions, SrcPrefix: srcPrefix, DstPrefix: dstPrefix}}
	return c.Run(context.Background())
}

// fixture: a.bin has two versions written the SAME second (v1 then v2), b.bin one without a lock but with a legal hold, gone.bin one
// version under a delete marker.
func fixture() *memVersions {
	s := &memVersions{}
	s.add("rec/a.bin", "v1", "first", t0, comp)
	s.add("rec/a.bin", "v2", "second", t0, comp)
	s.add("rec/dir/b.bin", "null", "bee", t0, store.Retention{LegalHold: "ON"})
	s.add("rec/gone.bin", "g1", "gone", t0.Add(-time.Hour), store.Retention{Mode: "GOVERNANCE", Until: until})
	s.marker("rec/gone.bin", "m1", t0)
	return s
}

func manifestsOf(t *testing.T, dst *memStore) map[string]Manifest {
	t.Helper()
	out := map[string]Manifest{}
	for k, o := range dst.objs {
		if strings.Contains(k, "/_manifests/") {
			m, err := DecodeManifest(o.data)
			if err != nil {
				t.Fatalf("manifest %s: %v", k, err)
			}
			out[k] = m
		}
	}
	return out
}

func keysUnder(dst *memStore, dir string) []string {
	var out []string
	for k := range dst.objs {
		if strings.Contains(k, "/"+dir) {
			out = append(out, k)
		}
	}
	return out
}

func discard() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

func sha(b []byte) string { s := sha256.Sum256(b); return hex.EncodeToString(s[:]) }

func TestCopyKeyIsDeterministicAndNeverCollides(t *testing.T) {
	type kv struct{ k, v string }
	cases := []kv{{"a", "x"}, {"a/x", "y"}, {"a", "x/y"}, {"a/x/y", "z"}, {"a", "x%2Fy"}, {"a/", "v"}, {"a b", "v 1"}, {"é", "v"}, {"objects/a", "v"}, {"", "v"}, {"", "x/y"}}
	seen := map[string]kv{}
	for _, c := range cases {
		ck := CopyKey(c.k, c.v)
		if CopyKey(c.k, c.v) != ck {
			t.Errorf("not deterministic: %q", ck)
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
	if got := CopyKey("", "v1"); got != "prefix-object/v1" {
		t.Errorf("the prefix object has its own place: %q", got)
	}
	for _, bad := range []string{"", "a/b", "objects/", "objects/a", "objects/a/", "objects//v", "objects/a/%zz", "prefix-object/", "prefix-object/a/b"} {
		if _, _, ok := ParseCopyKey(bad); ok {
			t.Errorf("%q parsed", bad)
		}
	}
	if k, n, ok := ParseLockKey(LockKey("objects/a/v1", 7)); !ok || k != "objects/a/v1" || n != 7 {
		t.Errorf("lock key round trip: %q %d %v", k, n, ok)
	}
	if _, _, ok := ParseLockKey(LockKey("objects/a/v1", 1)); ok {
		t.Error("state 1 is the manifest's, not a _locks/ object")
	}
}

func TestAListingThatDoesNotSayWhichVersionIsNewestFailsThatKeyByNameAndCopiesNoneOfIt(t *testing.T) {
	src, dst := fixture(), newMem()
	for i := range src.vers {
		if src.vers[i].v.Key == "rec/a.bin" {
			src.vers[i].v.IsLatest = false // a store that does not set IsLatest
		}
	}
	res := lockedRun(t, src, dst, "run-1", t0.Add(time.Hour))
	if res.Result != "failed" || res.Reason != ReasonOrder {
		t.Fatalf("%+v", res)
	}
	for _, k := range keysUnder(dst, "objects/a.bin/") {
		t.Errorf("a version of the key with an unknown order was copied: %s", k)
	}
	if res.Copied != 2 { // the other keys are not held back
		t.Errorf("copied %d", res.Copied)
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
}

func TestManifestContent(t *testing.T) {
	src, dst := fixture(), newMem()
	lockedRun(t, src, dst, "run-1", time.Date(2026, 12, 2, 3, 4, 5, 0, time.UTC))
	ms := manifestsOf(t, dst)
	m, ok := ms["turin/rec/_manifests/20261202T030405Z-run-1.json"]
	if len(ms) != 1 || !ok {
		t.Fatalf("manifests: %v", ms)
	}
	if m.Format != ManifestFormat || m.Job != "rec" || m.RunID != "run-1" || m.SourcePrefix != "rec/" || len(m.Versions) != 4 {
		t.Fatalf("%+v", m)
	}
	want := map[string]ManifestVersion{
		"a.bin/v1":       {Key: "a.bin", SourceVersionID: "v1", CopyKey: "objects/a.bin/v1", Size: 5, Order: "i", LockMode: "COMPLIANCE", RetainUntil: "2027-06-01T00:00:00Z", Status: "copied"},
		"a.bin/v2":       {Key: "a.bin", SourceVersionID: "v2", CopyKey: "objects/a.bin/v2", Size: 6, Order: "r", IsLatest: true, LockMode: "COMPLIANCE", RetainUntil: "2027-06-01T00:00:00Z", Status: "copied"},
		"dir/b.bin/null": {Key: "dir/b.bin", SourceVersionID: "null", CopyKey: "objects/dir/b.bin/null", Size: 3, Order: "i", IsLatest: true, LegalHold: "ON", Status: "copied"},
		"gone.bin/g1":    {Key: "gone.bin", SourceVersionID: "g1", CopyKey: "objects/gone.bin/g1", Size: 4, Order: "i", LockMode: "GOVERNANCE", RetainUntil: "2027-06-01T00:00:00Z", Status: "copied"},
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
	// the manifest is self-checking: any change is caught
	body := dst.objs["turin/rec/_manifests/20261202T030405Z-run-1.json"].data
	if _, err := DecodeManifest(bytes.Replace(body, []byte(`"size": 5`), []byte(`"size": 6`), 1)); err == nil {
		t.Error("an altered manifest passed its integrity check")
	}
	if _, err := DecodeManifest(body[:len(body)-3]); err == nil {
		t.Error("a truncated manifest passed")
	}
}

func TestASecondRunWritesNothingAndReadsNoSourceBytes(t *testing.T) {
	src, dst := fixture(), newMem()
	lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	before, gets := len(dst.objs), src.gets
	res := lockedRun(t, src, dst, "run-2", t0.Add(48*time.Hour))
	if res.Result != "ok" || res.Copied != 0 || res.Skipped != 4 {
		t.Fatalf("%+v", res)
	}
	if len(dst.objs) != before {
		t.Errorf("the second run wrote %d objects", len(dst.objs)-before)
	}
	if src.gets != gets {
		t.Errorf("the second run read %d source versions: a verified, listed version is not read again", src.gets-gets)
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
	src.add("rec/a.bin", "v3", "third", t0, comp)
	res := lockedRun(t, src, dst, "run-2", t0.Add(48*time.Hour))
	if res.Copied != 1 || res.Skipped != 4 {
		t.Fatalf("%+v", res)
	}
	ms := manifestsOf(t, dst)
	if len(ms) != 2 {
		t.Fatalf("manifests: %d", len(ms))
	}
	m := ms["turin/rec/_manifests/20261203T100000Z-run-2.json"]
	if len(m.Versions) != 1 || m.Versions[0].SourceVersionID != "v3" || m.Versions[0].Order <= "r" || !m.Versions[0].IsLatest {
		t.Errorf("%+v", m)
	}
}

// Finding: an object whose read-back failed carries the metadata of a good one. It must never be taken as good on a later run.
func TestAnObjectThatFailedItsReadBackIsNeverTrustedOnALaterRun(t *testing.T) {
	src, dst := fixture(), newMem()
	dst.corrupt, dst.corruptMatch = true, "objects/a.bin/v1"
	r1 := lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	if r1.Result != "failed" || r1.Reason != ReasonVerify || r1.Copied != 3 {
		t.Fatalf("%+v", r1)
	}
	dst.corrupt = false
	for i, at := range []time.Duration{48, 72} {
		r := lockedRun(t, src, dst, "run-"+string(rune('2'+i)), t0.Add(at*time.Hour))
		if r.Result != "failed" || r.Reason != ReasonMismatch {
			t.Fatalf("run %d: %+v: the bad object was accepted", i+2, r)
		}
	}
	for k, m := range manifestsOf(t, dst) {
		for _, v := range m.Versions {
			if v.CopyKey == "objects/a.bin/v1" {
				t.Errorf("%s lists the version that never verified", k)
			}
		}
	}
	if string(dst.objs["turin/rec/objects/a.bin/v1"].data) == "first" {
		t.Error("the planted corruption vanished: the test did not plant it")
	}
	if dst.puts["turin/rec/objects/a.bin/v1"] != 1 {
		t.Error("the bad object was rewritten")
	}
}

func TestAManifestThatFailsItsReadBackCoversNothingAndTheNextRunListsTheVersionsAgain(t *testing.T) {
	src, dst := fixture(), newMem()
	dst.corrupt, dst.corruptMatch = true, "_manifests/"
	r1 := lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	if r1.Result != "failed" || r1.Reason != ReasonVerify || r1.Copied != 4 {
		t.Fatalf("%+v", r1)
	}
	dst.corrupt = false
	r2 := lockedRun(t, src, dst, "run-2", t0.Add(48*time.Hour))
	if r2.Result != "ok" || r2.Copied != 0 || r2.Skipped != 4 {
		t.Fatalf("%+v", r2)
	}
	good := 0
	for _, m := range manifestsOf2(dst) {
		if len(m.Versions) == 4 {
			good++
			for _, v := range m.Versions {
				if v.Status != StatusPresent {
					t.Errorf("%+v", v)
				}
			}
		}
	}
	if good != 1 {
		t.Fatalf("%d valid manifests list the four versions", good)
	}
	// and once recovered it stays recovered: the third run reads no source bytes and writes nothing
	before, gets := len(dst.objs), src.gets
	r3 := lockedRun(t, src, dst, "run-3", t0.Add(72*time.Hour))
	if r3.Result != "ok" || len(dst.objs) != before || src.gets != gets {
		t.Fatalf("%+v: wrote %d, read %d", r3, len(dst.objs)-before, src.gets-gets)
	}
}

// manifestsOf2 is manifestsOf without failing on a manifest that does not decode.
func manifestsOf2(dst *memStore) map[string]Manifest {
	out := map[string]Manifest{}
	for k, o := range dst.objs {
		if strings.Contains(k, "/_manifests/") {
			if m, err := DecodeManifest(o.data); err == nil {
				out[k] = m
			}
		}
	}
	return out
}

func TestAManifestThatExistsButDoesNotListTheVersionDoesNotCoverIt(t *testing.T) {
	src, dst := fixture(), newMem()
	lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	for k := range dst.objs {
		if strings.Contains(k, "/_manifests/") { // a valid manifest at the same key, listing nothing
			b, _ := EncodeManifest(Manifest{Format: ManifestFormat, Job: "rec", RunID: "run-1", Started: "x", Versions: []ManifestVersion{}})
			dst.objs[k].data = b
		}
	}
	gets := src.gets
	r := lockedRun(t, src, dst, "run-2", t0.Add(48*time.Hour))
	if r.Result != "ok" || r.Skipped != 4 || src.gets == gets {
		t.Fatalf("%+v (source reads %d)", r, src.gets-gets)
	}
	n := 0
	for _, m := range manifestsOf2(dst) {
		n += len(m.Versions)
	}
	if n != 4 {
		t.Errorf("the four versions are listed %d times in total", n)
	}
}

func TestAVersionWrittenByARunThatDiedBeforeItsManifestIsVerifiedAndListedByTheNextRun(t *testing.T) {
	src, dst := fixture(), newMem()
	lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	for k := range dst.objs {
		if strings.Contains(k, "/_manifests/") {
			delete(dst.objs, k)
		}
	}
	gets := src.gets
	res := lockedRun(t, src, dst, "run-2", t0.Add(48*time.Hour))
	if res.Result != "ok" || res.Copied != 0 || res.Skipped != 4 {
		t.Fatalf("%+v", res)
	}
	if src.gets-gets != 4 {
		t.Errorf("the four orphans were not read again at the source (%d reads)", src.gets-gets)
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
			if v.Status != StatusPresent || v.SHA256 == "" {
				t.Errorf("%+v", v)
			}
		}
	}
}

func TestAnOrphanWithOtherContentIsNotListed(t *testing.T) {
	src, dst := fixture(), newMem()
	lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	for k := range dst.objs {
		if strings.Contains(k, "/_manifests/") {
			delete(dst.objs, k)
		}
	}
	dst.objs["turin/rec/objects/a.bin/v1"].data = []byte("FIRST") // same size, metadata still says the right digest
	r := lockedRun(t, src, dst, "run-2", t0.Add(48*time.Hour))
	if r.Result != "failed" || r.Reason != ReasonMismatch {
		t.Fatalf("%+v", r)
	}
	for _, m := range manifestsOf(t, dst) {
		for _, v := range m.Versions {
			if v.CopyKey == "objects/a.bin/v1" {
				t.Error("listed")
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

func TestAnUnreadableRetentionFailsThatVersionAtTheSource(t *testing.T) {
	src, dst := fixture(), newMem()
	src.retErr = errors.New("boom")
	res := lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	if res.Result != "failed" || res.Reason != ReasonSource || res.Copied != 0 || len(dst.objs) != 1 { // the versions-seen marker only
		t.Fatalf("%+v (%d objects)", res, len(dst.objs))
	}
}

func TestAManifestKeyThatExistsIsNeverReplaced(t *testing.T) {
	src, dst := fixture(), newMem()
	at := t0.Add(24 * time.Hour)
	dst.set("turin/rec/"+ManifestKey(at, "run-1"), "not a manifest")
	res := lockedRun(t, src, dst, "run-1", at)
	if res.Result != "failed" || res.Reason != ReasonDestination || string(dst.objs["turin/rec/"+ManifestKey(at, "run-1")].data) != "not a manifest" {
		t.Fatalf("%+v", res)
	}
}

func TestASourceThatCannotListVersionsIsRefused(t *testing.T) {
	c := &Copier{Src: newMem(), Dst: newMem(), Log: discard(), Conf: Config{Job: "j", Layout: LayoutLockedVersions}}
	if res := c.Run(context.Background()); res.Result != "failed" || res.Reason != ReasonSource {
		t.Fatalf("%+v", res)
	}
}

func TestNothingToCopyWritesNothing(t *testing.T) {
	src, dst := &memVersions{}, newMem()
	src.marker("rec/x", "m", t0)
	res := lockedRun(t, src, dst, "run-1", t0)
	if res.Result != "ok" || res.Copied != 0 || len(dst.objs) != 0 {
		t.Fatalf("%+v %d", res, len(dst.objs))
	}
}

// Finding: a source key equal to the prefix has an empty relative key, which broke every restore.
func TestTheKeyThatEqualsThePrefixIsCopiedUnderItsOwnName(t *testing.T) {
	src, dst := &memVersions{}, newMem()
	src.add("rec/", "p1", "folder", t0, comp)
	src.add("rec/a", "a1", "a", t0, comp)
	res := lockedRun(t, src, dst, "run-1", t0.Add(time.Hour))
	if res.Result != "ok" || res.Copied != 2 {
		t.Fatalf("%+v", res)
	}
	if _, ok := dst.objs["turin/rec/prefix-object/p1"]; !ok {
		t.Fatalf("keys: %v", keysUnder(dst, ""))
	}
	for _, m := range manifestsOf(t, dst) {
		found := false
		for _, v := range m.Versions {
			if v.Key == "" && v.CopyKey == "prefix-object/p1" {
				found = true
			}
		}
		if !found {
			t.Errorf("%+v", m.Versions)
		}
	}
}

func TestAKeyThatCannotFitIsAFailureNamedKeyAndTheRestStillCopies(t *testing.T) {
	src, dst := fixture(), newMem()
	src.add("rec/"+strings.Repeat("k", 1100), "v1", "long", t0, comp)
	res := lockedRun(t, src, dst, "run-1", t0.Add(time.Hour))
	if res.Result != "failed" || res.Reason != ReasonKey || res.Copied != 4 {
		t.Fatalf("%+v", res)
	}
	for _, m := range manifestsOf(t, dst) {
		if len(m.Versions) != 4 {
			t.Errorf("the manifest lists %d versions", len(m.Versions))
		}
	}
}

func TestALaterExtensionOfARetentionIsRecordedOnceAndTheLatestIsTheOneAtTheEnd(t *testing.T) {
	src, dst := fixture(), newMem()
	lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	ext := store.Retention{Mode: "COMPLIANCE", Until: until.Add(24 * time.Hour)}
	src.setRet("rec/a.bin", "v1", ext)
	r2 := lockedRun(t, src, dst, "run-2", t0.Add(48*time.Hour))
	if r2.Result != "ok" || r2.LockUpdates != 1 || r2.Copied != 0 {
		t.Fatalf("%+v", r2)
	}
	st, ok := dst.objs["turin/rec/"+LockKey("objects/a.bin/v1", 2)]
	if !ok || !strings.Contains(string(st.data), "2027-06-02T00:00:00Z") {
		t.Fatalf("no lock state 2: %v", keysUnder(dst, "_locks/"))
	}
	m := manifestsOf(t, dst)["turin/rec/_manifests/20261203T100000Z-run-2.json"]
	if len(m.Versions) != 1 || m.Versions[0].Status != StatusLockUpdate || m.Versions[0].RetainUntil != "2027-06-02T00:00:00Z" || m.Versions[0].SHA256 == "" {
		t.Fatalf("%+v", m)
	}
	// unchanged: nothing more is written
	n := len(dst.objs)
	if r3 := lockedRun(t, src, dst, "run-3", t0.Add(72*time.Hour)); r3.LockUpdates != 0 || len(dst.objs) != n {
		t.Fatalf("%+v: wrote %d", r3, len(dst.objs)-n)
	}
	// extended again: state 3
	src.setRet("rec/a.bin", "v1", store.Retention{Mode: "COMPLIANCE", Until: until.Add(48 * time.Hour)})
	if r4 := lockedRun(t, src, dst, "run-4", t0.Add(96*time.Hour)); r4.LockUpdates != 1 {
		t.Fatalf("%+v", r4)
	}
	if _, ok := dst.objs["turin/rec/"+LockKey("objects/a.bin/v1", 3)]; !ok {
		t.Errorf("no lock state 3: %v", keysUnder(dst, "_locks/"))
	}
}

func TestALegalHoldPlacedAndReleasedAndPlacedAgainIsRecordedEachTime(t *testing.T) {
	src, dst := fixture(), newMem()
	lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour)) // b.bin: ON
	for i, h := range []string{"OFF", "ON"} {
		src.setRet("rec/dir/b.bin", "null", store.Retention{LegalHold: h})
		r := lockedRun(t, src, dst, "run-"+string(rune('2'+i)), t0.Add(time.Duration(48+24*i)*time.Hour))
		if r.LockUpdates != 1 {
			t.Fatalf("%s: %+v", h, r)
		}
	}
	for _, n := range []int{2, 3} {
		if _, ok := dst.objs["turin/rec/"+LockKey("objects/dir/b.bin/null", n)]; !ok {
			t.Errorf("no state %d", n)
		}
	}
}

func TestAKeyThatAppearsBetweenTheCheckAndTheWriteIsRefusedByTheStoreAndComparedNextRun(t *testing.T) {
	src, dst := fixture(), newMem()
	dst.race = map[string]string{"turin/rec/objects/a.bin/v1": "first"} // the same bytes, written by someone else after our HEAD
	r1 := lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	if r1.Result != "failed" || r1.Reason != ReasonDestination || r1.Copied != 3 {
		t.Fatalf("%+v", r1)
	}
	if dst.puts["turin/rec/objects/a.bin/v1"] != 1 || string(dst.objs["turin/rec/objects/a.bin/v1"].data) != "first" {
		t.Error("the winner's object was touched")
	}
	dst.race = nil
	r2 := lockedRun(t, src, dst, "run-2", t0.Add(48*time.Hour))
	if r2.Result != "ok" || r2.Copied != 0 || r2.Skipped != 4 {
		t.Fatalf("the next run reads it back and finds the same content: %+v", r2)
	}
	// and the same race with other content is a mismatch, never a silent ok
	dst2 := newMem()
	dst2.race = map[string]string{"turin/rec/objects/a.bin/v1": "FIRST"}
	lockedRun(t, fixture(), dst2, "run-1", t0.Add(24*time.Hour))
	dst2.race = nil
	if r := lockedRun(t, fixture(), dst2, "run-2", t0.Add(48*time.Hour)); r.Result != "failed" || r.Reason != ReasonMismatch {
		t.Fatalf("%+v", r)
	}
}

func TestAVersionAboveTheSinglePutLimitFailsByNameAndTheRestStillCopies(t *testing.T) {
	src, dst := fixture(), newMem()
	src.add("rec/huge.bin", "h1", "x", t0, comp)
	src.vers[src.indexOf("rec/huge.bin", "h1")].v.Size = store.MaxSinglePutBytes + 1
	dst.limit = store.MaxSinglePutBytes // a gcsGeneration destination
	res := lockedRun(t, src, dst, "run-1", t0.Add(time.Hour))
	if res.Result != "failed" || res.Reason != ReasonSize || res.Copied != 4 {
		t.Fatalf("%+v", res)
	}
	if _, ok := dst.objs["turin/rec/objects/huge.bin/h1"]; ok {
		t.Error("written")
	}
}

func TestAnEmptiedSourceIsAFailureOnceTheJobHasCopiedVersionsButOkAtTheFirstRun(t *testing.T) {
	// first run, nothing yet: ok, and nothing marks the job as having had versions
	dst := newMem()
	if r := lockedRun(t, &memVersions{}, dst, "run-0", t0); r.Result != "ok" || len(dst.objs) != 0 {
		t.Fatalf("first run on an empty source: %+v (%d objects)", r, len(dst.objs))
	}
	// the source has versions: copied, and the destination remembers it had some
	src := fixture()
	if r := lockedRun(t, src, dst, "run-1", t0.Add(time.Hour)); r.Result != "ok" {
		t.Fatalf("%+v", r)
	}
	if _, ok := dst.objs["turin/rec/_state/versions-seen"]; !ok {
		t.Fatalf("no marker: %v", keysUnder(dst, ""))
	}
	// the source vanishes: failed, reason source-empty, every later run too, nothing is written
	n := len(dst.objs)
	for i := 0; i < 2; i++ {
		r := lockedRun(t, &memVersions{}, dst, "run-x", t0.Add(time.Duration(2+i)*time.Hour))
		if r.Result != "failed" || r.Reason != ReasonSourceEmpty || len(dst.objs) != n {
			t.Fatalf("%+v", r)
		}
	}
	// only delete markers is just as empty
	only := &memVersions{}
	only.marker("rec/x", "m", t0)
	if r := lockedRun(t, only, dst, "run-y", t0.Add(5*time.Hour)); r.Reason != ReasonSourceEmpty {
		t.Fatalf("%+v", r)
	}
}

func TestAnUpgradedJobWithACopyAlreadyMarksItselfOnItsNextNonEmptyRun(t *testing.T) {
	src, dst := fixture(), newMem()
	lockedRun(t, src, dst, "run-1", t0.Add(time.Hour))
	delete(dst.objs, "turin/rec/_state/versions-seen") // a copy made before the marker existed
	lockedRun(t, src, dst, "run-2", t0.Add(2*time.Hour))
	if _, ok := dst.objs["turin/rec/_state/versions-seen"]; !ok {
		t.Fatal("not marked")
	}
}

// orderOf reads every manifest of the destination and returns version id -> order key of one source key.
func orderOf(t *testing.T, dst *memStore, key string) map[string]string {
	t.Helper()
	out := map[string]string{}
	for _, m := range manifestsOf(t, dst) {
		for _, e := range m.Versions {
			if e.Key == key {
				if prev, dup := out[e.SourceVersionID]; dup && prev != e.Order {
					t.Fatalf("version %s has two order keys: %s and %s", e.SourceVersionID, prev, e.Order)
				}
				out[e.SourceVersionID] = e.Order
			}
		}
	}
	return out
}

func TestAnOlderVersionExpiringAtTheSourceNeverReordersWhatIsCopied(t *testing.T) {
	// the reviewer's repro: v1 and v2 copied, v1 expires at the source, v3 appears
	s := &memVersions{}
	s.add("rec/a.bin", "v1", "one", t0, comp)
	s.add("rec/a.bin", "v2", "two", t0, comp)
	d := newMem()
	if r := lockedRun(t, s, d, "run-1", t0.Add(time.Hour)); r.Result != "ok" {
		t.Fatalf("%+v", r)
	}
	s.expire("rec/a.bin", "v1")
	s.add("rec/a.bin", "v3", "three", t0, comp)
	if r := lockedRun(t, s, d, "run-2", t0.Add(2*time.Hour)); r.Result != "ok" || r.Copied != 1 {
		t.Fatalf("%+v", r)
	}
	o := orderOf(t, d, "a.bin")
	if len(o) != 3 || !(o["v1"] < o["v2"] && o["v2"] < o["v3"]) {
		t.Fatalf("orders must follow creation order and be distinct: %v", o)
	}
}

func TestAVersionCopiedLateLandsBetweenItsNeighboursAndKeepsTheOthersKeys(t *testing.T) {
	s := &memVersions{}
	for _, id := range []string{"v1", "v2", "v3", "v4"} {
		s.add("rec/a.bin", id, "content-"+id, t0, comp)
	}
	d := newMem()
	d.forbid["turin/rec/objects/a.bin/v2"] = true // v2 cannot be probed in run 1
	d.forbid["turin/rec/objects/a.bin/v3"] = true
	r1 := lockedRun(t, s, d, "run-1", t0.Add(time.Hour))
	if r1.Result != "failed" || r1.Copied != 2 {
		t.Fatalf("%+v", r1)
	}
	before := orderOf(t, d, "a.bin")
	delete(d.forbid, "turin/rec/objects/a.bin/v2")
	delete(d.forbid, "turin/rec/objects/a.bin/v3")
	r2 := lockedRun(t, s, d, "run-2", t0.Add(2*time.Hour))
	if r2.Result != "ok" || r2.Copied != 2 {
		t.Fatalf("%+v", r2)
	}
	o := orderOf(t, d, "a.bin")
	for id, k := range before {
		if o[id] != k {
			t.Errorf("version %s changed its order key: %s -> %s", id, k, o[id])
		}
	}
	if !(o["v1"] < o["v2"] && o["v2"] < o["v3"] && o["v3"] < o["v4"]) {
		t.Fatalf("v2 and v3 were copied late and must still sit between v1 and v4, in order: %v", o)
	}
}

func TestAssignOrdersKeepsRecordedKeysAndFillsTheGaps(t *testing.T) {
	rec := func(o string) probe { return probe{covered: true, e: ManifestVersion{Order: o}} }
	got := assignOrders(nVers(6), []probe{{}, rec("m"), {}, {}, rec("t"), {}}, nil)
	if !(got[0] < "m" && got[1] == "m" && "m" < got[2] && got[2] < got[3] && got[3] < "t" && got[4] == "t" && "t" < got[5]) {
		t.Fatalf("%v", got)
	}
	// recorded keys that do not ascend (a defect elsewhere) never produce an equal or lower key
	got = assignOrders(nVers(3), []probe{rec("t"), rec("m"), {}}, nil)
	if !(got[0] == "t" && got[1] > "t" && got[2] > got[1]) {
		t.Fatalf("%v", got)
	}
}

func TestAPutThatFailedBeforeItsManifestLeavesALockStateThatIsIgnoredAndNextNumberIsUsed(t *testing.T) {
	src, dst := fixture(), newMem()
	lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	src.setRet("rec/a.bin", "v1", store.Retention{Mode: "COMPLIANCE", Until: until.Add(24 * time.Hour)})
	dst.failPut = "_manifests/" // the run writes the lock state, then its manifest fails
	if r := lockedRun(t, src, dst, "run-2", t0.Add(48*time.Hour)); r.Result != "failed" {
		t.Fatalf("%+v", r)
	}
	dst.failPut = ""
	if _, ok := dst.objs["turin/rec/"+LockKey("objects/a.bin/v1", 2)]; !ok {
		t.Fatal("state 2 was not written by the failed run")
	}
	r3 := lockedRun(t, src, dst, "run-3", t0.Add(72*time.Hour))
	if r3.Result != "ok" || r3.LockUpdates != 1 {
		t.Fatalf("an unlisted state must not wedge the copier: %+v", r3)
	}
	st3, ok := dst.objs["turin/rec/"+LockKey("objects/a.bin/v1", 3)]
	if !ok || !strings.Contains(string(st3.data), "2027-06-02T00:00:00Z") {
		t.Fatalf("state 3 is the one a manifest lists: %v", keysUnder(dst, "_locks/"))
	}
	m := manifestsOf(t, dst)["turin/rec/_manifests/20261204T100000Z-run-3.json"]
	if len(m.Versions) != 1 || m.Versions[0].LockN != 3 || m.Versions[0].LockSHA != sha(st3.data) {
		t.Fatalf("%+v", m)
	}
	// and nothing more is written while the source stays as it is
	n := len(dst.objs)
	if r4 := lockedRun(t, src, dst, "run-4", t0.Add(96*time.Hour)); r4.LockUpdates != 0 || len(dst.objs) != n {
		t.Fatalf("%+v", r4)
	}
}

func TestACorruptLockStateIsIgnoredNotAFailure(t *testing.T) {
	src, dst := fixture(), newMem()
	lockedRun(t, src, dst, "run-1", t0.Add(24*time.Hour))
	src.setRet("rec/a.bin", "v1", store.Retention{Mode: "COMPLIANCE", Until: until.Add(24 * time.Hour)})
	lockedRun(t, src, dst, "run-2", t0.Add(48*time.Hour))
	dst.objs["turin/rec/"+LockKey("objects/a.bin/v1", 2)].data = []byte("{not json") // damaged after it was listed
	src.setRet("rec/a.bin", "v1", store.Retention{Mode: "COMPLIANCE", Until: until.Add(48 * time.Hour)})
	r := lockedRun(t, src, dst, "run-3", t0.Add(72*time.Hour))
	if r.Result != "ok" || r.LockUpdates != 1 {
		t.Fatalf("%+v", r)
	}
	if _, ok := dst.objs["turin/rec/"+LockKey("objects/a.bin/v1", 3)]; !ok {
		t.Fatalf("no state 3: %v", keysUnder(dst, "_locks/"))
	}
}

func TestARetentionWithFractionOfASecondIsRoundedUp(t *testing.T) {
	src, dst := &memVersions{}, newMem()
	src.add("rec/a.bin", "v1", "x", t0, store.Retention{Mode: "COMPLIANCE", Until: time.Date(2027, 6, 1, 12, 0, 0, 400_000_000, time.UTC)})
	src.add("rec/b.bin", "v1", "y", t0, store.Retention{Mode: "COMPLIANCE", Until: time.Date(2027, 6, 1, 12, 0, 5, 0, time.UTC)})
	lockedRun(t, src, dst, "run-1", t0.Add(time.Hour))
	got := map[string]string{}
	for _, m := range manifestsOf(t, dst) {
		for _, e := range m.Versions {
			got[e.Key] = e.RetainUntil
		}
	}
	if got["a.bin"] != "2027-06-01T12:00:01Z" || got["b.bin"] != "2027-06-01T12:00:05Z" {
		t.Fatalf("%v", got)
	}
}

func nVers(n int) []store.Version {
	out := make([]store.Version, n)
	for i := range out {
		out[i] = store.Version{Key: "k", VersionID: string(rune('a' + i)), LastModified: t0.Add(time.Duration(i) * time.Second)}
	}
	return out
}

func TestALateCopiedVersionIsPlacedAmongAllRecordedVersionsEvenOnesTheSourceExpired(t *testing.T) {
	s := &memVersions{}
	s.add("rec/a.bin", "v1", "one", t0, comp)
	s.add("rec/a.bin", "v2", "two", t0.Add(time.Second), comp)
	s.add("rec/a.bin", "v3", "three", t0.Add(2*time.Second), comp)
	d := newMem()
	d.forbid["turin/rec/objects/a.bin/v2"] = true // v2 fails in run 1
	if r := lockedRun(t, s, d, "run-1", t0.Add(time.Hour)); r.Result != "failed" || r.Copied != 2 {
		t.Fatalf("%+v", r)
	}
	s.expire("rec/a.bin", "v1") // v1 leaves the source before v2 is copied
	delete(d.forbid, "turin/rec/objects/a.bin/v2")
	if r := lockedRun(t, s, d, "run-2", t0.Add(2*time.Hour)); r.Result != "ok" || r.Copied != 1 {
		t.Fatalf("%+v", r)
	}
	o := orderOf(t, d, "a.bin")
	if !(o["v1"] < o["v2"] && o["v2"] < o["v3"]) {
		t.Fatalf("v2 must sit between v1 (expired at the source) and v3: %v", o)
	}
}

func indexKeysOf(dst *memStore, key string) []string {
	var out []string
	for n := 1; n < 50; n++ {
		k := "turin/rec/" + IndexKey(key, n)
		if _, ok := dst.objs[k]; ok {
			out = append(out, k)
		}
	}
	return out
}

// The reviewer's repro: every recorded version of a key has expired at the source when a newer one appears.
func TestANewVersionIsPlacedAfterRecordedVersionsEvenWhenAllOfThemHaveExpired(t *testing.T) {
	s := &memVersions{}
	for i, id := range []string{"v1", "v2", "v3"} {
		s.add("rec/a.bin", id, "content-"+id, t0.Add(time.Duration(i)*time.Second), comp)
	}
	d := newMem()
	if r := lockedRun(t, s, d, "run-1", t0.Add(time.Hour)); r.Result != "ok" || r.Copied != 3 {
		t.Fatalf("%+v", r)
	}
	for _, id := range []string{"v1", "v2", "v3"} {
		s.expire("rec/a.bin", id)
	}
	s.add("rec/a.bin", "v4", "content-v4", t0.Add(time.Minute), comp)
	if r := lockedRun(t, s, d, "run-2", t0.Add(2*time.Hour)); r.Result != "ok" || r.Copied != 1 {
		t.Fatalf("%+v", r)
	}
	o := orderOf(t, d, "a.bin")
	if !(o["v1"] < o["v2"] && o["v2"] < o["v3"] && o["v3"] < o["v4"]) {
		t.Fatalf("v4 must sort after the three expired versions: %v", o)
	}
	if got := len(indexKeysOf(d, "a.bin")); got != 2 {
		t.Fatalf("one index state per run that recorded something: %v", keysUnder(d, "_index/"))
	}
}

// Each round adds one version and expires every older one: the history of the key exists only in its index, which grows past the
// numbers the probing (1, 2, 4, then bisecting) has to find.
func TestTheIndexOfAKeyIsFoundByNameAcrossManyStatesWithoutAListing(t *testing.T) {
	s := &memVersions{}
	d := newMem()
	var ids []string
	for i := 0; i < 11; i++ {
		id := fmt.Sprintf("v%02d", i)
		if len(ids) > 0 {
			s.expire("rec/a.bin", ids[len(ids)-1])
		}
		s.add("rec/a.bin", id, "content-"+id, t0.Add(time.Duration(i)*time.Second), comp)
		ids = append(ids, id)
		if r := lockedRun(t, s, d, fmt.Sprintf("run-%02d", i), t0.Add(time.Duration(i+1)*time.Hour)); r.Result != "ok" || r.Copied != 1 {
			t.Fatalf("round %d: %+v", i, r)
		}
	}
	o := orderOf(t, d, "a.bin")
	for i := 1; i < len(ids); i++ {
		if !(o[ids[i-1]] < o[ids[i]]) {
			t.Fatalf("%s must sort after %s: %v", ids[i], ids[i-1], o)
		}
	}
	if got := len(indexKeysOf(d, "a.bin")); got != 11 {
		t.Fatalf("%d index states: %v", got, keysUnder(d, "_index/"))
	}
	for _, op := range d.ops {
		if strings.HasPrefix(op, "list ") {
			t.Errorf("the destination must never be listed: %s", op)
		}
	}
}

func TestAnIndexStateWhoseManifestWasNeverWrittenIsIgnoredAndTheNextNumberIsUsed(t *testing.T) {
	s := &memVersions{}
	for i, id := range []string{"v1", "v2", "v3"} {
		s.add("rec/a.bin", id, "content-"+id, t0.Add(time.Duration(i)*time.Second), comp)
	}
	d := newMem()
	lockedRun(t, s, d, "run-1", t0.Add(time.Hour))
	for _, id := range []string{"v1", "v2", "v3"} {
		s.expire("rec/a.bin", id)
	}
	s.add("rec/a.bin", "v4", "content-v4", t0.Add(time.Minute), comp)
	d.failPut = "_manifests/" // the run writes v4 and the index, then its manifest fails
	if r := lockedRun(t, s, d, "run-2", t0.Add(2*time.Hour)); r.Result != "failed" {
		t.Fatalf("%+v", r)
	}
	d.failPut = ""
	if got := len(indexKeysOf(d, "a.bin")); got != 2 {
		t.Fatalf("state 2 must exist (written before the manifest failed): %v", keysUnder(d, "_index/"))
	}
	if r := lockedRun(t, s, d, "run-3", t0.Add(3*time.Hour)); r.Result != "ok" {
		t.Fatalf("%+v", r)
	}
	o := orderOf(t, d, "a.bin")
	if !(o["v1"] < o["v2"] && o["v2"] < o["v3"] && o["v3"] < o["v4"]) {
		t.Fatalf("%v", o)
	}
	if got := len(indexKeysOf(d, "a.bin")); got != 3 {
		t.Fatalf("the unlisted state 2 is skipped and state 3 is written: %v", keysUnder(d, "_index/"))
	}
	// state 3 holds all four versions
	doc, err := DecodeIndex(d.objs["turin/rec/"+IndexKey("a.bin", 3)].data)
	if err != nil || len(doc.Versions) != 4 {
		t.Fatalf("%v %+v", err, doc)
	}
}

// A state that a valid manifest lists but whose body is damaged is not a dead run's leftover: the key's history cannot be known.
func TestACorruptIndexStateThatAManifestListsFailsItsKeyAndCopiesNothingOfIt(t *testing.T) {
	for _, which := range []string{"every state", "only the newest", "well-formed but forged"} {
		t.Run(which, func(t *testing.T) {
			s := &memVersions{}
			s.add("rec/a.bin", "v1", "one", t0, comp)
			s.add("rec/a.bin", "v2", "two", t0.Add(time.Second), comp)
			s.add("rec/a.bin", "v3", "three", t0.Add(2*time.Second), comp)
			d := newMem()
			lockedRun(t, s, d, "run-1", t0.Add(time.Hour))
			ks := indexKeysOf(d, "a.bin")
			if which == "only the newest" {
				s.add("rec/a.bin", "v4", "four", t0.Add(3*time.Second), comp)
				lockedRun(t, s, d, "run-2", t0.Add(2*time.Hour))
				ks = indexKeysOf(d, "a.bin")
				ks = ks[len(ks)-1:]
			}
			for _, k := range ks {
				if which == "well-formed but forged" {
					d.objs[k].data, _ = EncodeIndex(IndexDoc{Key: "a.bin", N: 1, Versions: []IndexVersion{{"vx", "zzzz", t0.Format(time.RFC3339Nano)}}})
				} else {
					d.objs[k].data = []byte("{not json")
				}
			}
			for _, id := range []string{"v1", "v2", "v3"} {
				s.expire("rec/a.bin", id)
			}
			s.add("rec/a.bin", "v5", "five", t0.Add(4*time.Second), comp)
			r := lockedRun(t, s, d, "run-3", t0.Add(3*time.Hour))
			if r.Result != "failed" || r.Reason != ReasonIndex || r.Copied != 0 {
				t.Fatalf("the key must fail by name and copy nothing: %+v", r)
			}
			if _, ok := d.objs["turin/rec/"+CopyKey("a.bin", "v5")]; ok {
				t.Fatal("v5 must not be written: its place among the recorded versions is unknown")
			}
		})
	}
}

func TestAnIndexNumberThatIsTakenFailsTheKeyAtOnceNamingASecondWriter(t *testing.T) {
	s := &memVersions{}
	s.add("rec/a.bin", "v1", "one", t0, comp)
	d := newMem()
	d.race = map[string]string{"turin/rec/" + IndexKey("a.bin", 1): "another writer's state"}
	var buf bytes.Buffer
	c := &Copier{Src: s, Dst: d, Log: slog.New(slog.NewTextHandler(&buf, nil)), Now: func() time.Time { return t0.Add(time.Hour) },
		Conf: Config{Job: "rec", RunID: "run-1", Layout: LayoutLockedVersions, SrcPrefix: "rec", DstPrefix: "turin/rec"}}
	r := c.Run(context.Background())
	if r.Result != "failed" || r.Reason != ReasonIndex || r.Copied != 1 {
		t.Fatalf("%+v", r)
	}
	if n := len(indexKeysOf(d, "a.bin")); n != 1 {
		t.Fatalf("no retry: only the other writer's state exists, got %d", n)
	}
	if !strings.Contains(buf.String(), "second writer") {
		t.Fatalf("the error names a second writer: %s", buf.String())
	}
}

func TestAFailedCheckpointKeepsItsEntriesForTheNextPartAndTheFinalPartListsEverything(t *testing.T) {
	src, dst := fixture(), newMem()
	dst.failManifests = 3 // the checkpoint after each of the three keys fails; the final part is written
	c := &Copier{Src: src, Dst: dst, Log: discard(), Now: func() time.Time { return t0.Add(time.Hour) },
		Conf: Config{Job: "rec", RunID: "run-1", Layout: LayoutLockedVersions, SrcPrefix: "rec", DstPrefix: "turin/rec", CheckpointEntries: 1}}
	r := c.Run(context.Background())
	if r.Result != "failed" || r.Copied != 4 || r.Unrecorded != 0 {
		t.Fatalf("the failed checkpoints are reported: %+v", r)
	}
	listed := 0
	for _, m := range manifestsOf(t, dst) {
		listed += len(m.Versions)
	}
	if listed != 4 {
		t.Fatalf("every version is listed by the final part: %d of 4 (%v)", listed, keysUnder(dst, "_manifests/"))
	}
	// versions that expire before the next run are still recorded, covered, and known to the index
	src.expire("rec/a.bin", "v1")
	src.expire("rec/a.bin", "v2")
	src.add("rec/a.bin", "v3", "third", t0.Add(time.Hour), comp)
	r2 := lockedRun(t, src, dst, "run-2", t0.Add(2*time.Hour))
	if r2.Result != "ok" || r2.Copied != 1 {
		t.Fatalf("%+v", r2)
	}
	if _, ok := dst.objs["turin/rec/"+CoversDir+CopyKey("a.bin", "v1")]; !ok {
		t.Fatal("a version whose object names a part that was not written needs a cover")
	}
	if o := orderOf(t, dst, "a.bin"); !(o["v1"] < o["v2"] && o["v2"] < o["v3"]) {
		t.Fatalf("the expired versions are known through the carried index: %v", o)
	}
}

func TestWhenTheFinalPartFailsTooTheRunIsNotOkAndNamesTheUnrecordedVersions(t *testing.T) {
	src, dst := fixture(), newMem()
	dst.failManifests = 100
	c := &Copier{Src: src, Dst: dst, Log: discard(), Now: func() time.Time { return t0.Add(time.Hour) },
		Conf: Config{Job: "rec", RunID: "run-1", Layout: LayoutLockedVersions, SrcPrefix: "rec", DstPrefix: "turin/rec", CheckpointEntries: 1}}
	r := c.Run(context.Background())
	if r.Result != "failed" || r.Unrecorded != 4 || r.Copied != 4 {
		t.Fatalf("%+v", r)
	}
}

func TestAStoppedRunWithCheckpointsStillWritesItsFinalPartOnAFreshContext(t *testing.T) {
	src, dst := fixture(), newMem()
	ctx, cancel := context.WithCancel(context.Background())
	dst.onPut = func(n int) {
		if n == 2 {
			cancel()
		}
	}
	c := &Copier{Src: src, Dst: dst, Log: discard(), Now: func() time.Time { return t0.Add(time.Hour) },
		Conf: Config{Job: "rec", RunID: "run-1", Layout: LayoutLockedVersions, SrcPrefix: "rec", DstPrefix: "turin/rec", CheckpointEntries: 1}}
	r := c.Run(ctx)
	listed := 0
	for _, m := range manifestsOf(t, dst) {
		listed += len(m.Versions)
	}
	if r.Result != "failed" || r.Copied < 2 || listed != r.Copied {
		t.Fatalf("every version copied before the cancel must be listed (%d copied): %d listed, %+v", r.Copied, listed, r)
	}
}

func TestACheckpointThatFailsDoesNotStopTheFinalPart(t *testing.T) {
	src, dst := fixture(), newMem()
	dst.failPut = "_manifests/"
	n := 0
	c := &Copier{Src: src, Dst: dst, Log: discard(), Now: func() time.Time { return t0.Add(time.Hour) },
		Conf: Config{Job: "rec", RunID: "run-1", Layout: LayoutLockedVersions, SrcPrefix: "rec", DstPrefix: "turin/rec", CheckpointEntries: 1}}
	dst.onPut = func(int) {
		n++
		if n == 3 { // the group of a.bin (two versions) is done and its checkpoint failed
			dst.failPut = "" // the store recovers after the first checkpoint failed
		}
	}
	r := c.Run(context.Background())
	if r.Result != "failed" || len(manifestsOf(t, dst)) == 0 {
		t.Fatalf("the failed checkpoint is reported and later parts are still written: %+v %v", r, keysUnder(dst, "_manifests/"))
	}
	// the dropped part's versions are found present next run and recorded
	if r2 := lockedRun(t, src, dst, "run-2", t0.Add(2*time.Hour)); r2.Result != "ok" {
		t.Fatalf("%+v", r2)
	}
}

// With an injected clock that advances on every reading, the interval (not the entry count) triggers the checkpoints.
func TestTheCheckpointIntervalFiresOnAnAdvancingClock(t *testing.T) {
	src, dst := fixture(), newMem()
	now := t0.Add(time.Hour)
	c := &Copier{Src: src, Dst: dst, Log: discard(), Now: func() time.Time { now = now.Add(2 * time.Minute); return now },
		Conf: Config{Job: "rec", RunID: "run-1", Layout: LayoutLockedVersions, SrcPrefix: "rec", DstPrefix: "turin/rec", CheckpointEntries: 1000, CheckpointInterval: time.Minute}}
	if r := c.Run(context.Background()); r.Result != "ok" || r.Copied != 4 {
		t.Fatalf("%+v", r)
	}
	if got := len(manifestsOf(t, dst)); got < 3 {
		t.Fatalf("%d parts: the interval must checkpoint after each key: %v", got, keysUnder(dst, "_manifests/"))
	}
}

func TestManifestPartNamesHaveAFixedWidthAndTheLimitIsRefused(t *testing.T) {
	for n, want := range map[int]string{2: "p000002", 10: "p000010", 999: "p000999", 1000: "p001000", 9999: "p009999", 10000: "p010000", 999999: "p999999"} {
		if k, err := ManifestPartKey(t0, "r", n); err != nil || !strings.HasSuffix(k, "."+want+".json") {
			t.Fatalf("part %d: %q %v, want the suffix .%s.json", n, k, err, want)
		}
	}
	var prev string
	for _, n := range []int{1, 2, 9, 10, 99, 100, 999, 1000, 9999, 10000, 999999} {
		k, err := ManifestPartKey(t0, "r", n)
		if err != nil || k <= prev {
			t.Fatalf("part %d: %q (after %q) %v", n, k, prev, err)
		}
		prev = k
	}
	if k, err := ManifestPartKey(t0, "r", 1000000); !errors.Is(err, ErrTooManyManifestParts) || k != "" {
		t.Fatalf("%q %v", k, err)
	}
}

func TestARunAtTheLimitOfManifestPartsKeepsEverythingInTheLastPart(t *testing.T) {
	old := maxManifestParts
	maxManifestParts = 2
	defer func() { maxManifestParts = old }()
	src, dst := fixture(), newMem()
	c := &Copier{Src: src, Dst: dst, Log: discard(), Now: func() time.Time { return t0.Add(time.Hour) },
		Conf: Config{Job: "rec", RunID: "run-1", Layout: LayoutLockedVersions, SrcPrefix: "rec", DstPrefix: "turin/rec", CheckpointEntries: 1}}
	if r := c.Run(context.Background()); r.Result != "ok" || r.Copied != 4 {
		t.Fatalf("%+v", r)
	}
	ms, total := manifestsOf(t, dst), 0
	for _, m := range ms {
		total += len(m.Versions)
	}
	if len(ms) != 2 || total != 4 {
		t.Fatalf("%d parts, %d entries: %v", len(ms), total, keysUnder(dst, "_manifests/"))
	}
}

func TestAStoppedRunRecordsWhatItCopiedAndTheNextRunReadsNothingAlreadyListed(t *testing.T) {
	src, dst := fixture(), newMem()
	ctx, cancel := context.WithCancel(context.Background())
	dst.onPut = func(n int) {
		if n == 2 {
			cancel() // SIGTERM / the deadline, after the second version was written
		}
	}
	c := &Copier{Src: src, Dst: dst, Log: discard(), Now: func() time.Time { return t0.Add(time.Hour) },
		Conf: Config{Job: "rec", RunID: "run-1", Layout: LayoutLockedVersions, SrcPrefix: "rec", DstPrefix: "turin/rec"}}
	r1 := c.Run(ctx)
	if r1.Result != "failed" {
		t.Fatalf("a stopped run is not ok: %+v", r1)
	}
	listed := 0
	for _, m := range manifestsOf(t, dst) {
		listed += len(m.Versions)
	}
	if listed != r1.Copied || listed < 2 {
		t.Fatalf("the manifest must list what the stopped run copied (%d copied): %d listed", r1.Copied, listed)
	}
	dst.onPut = nil
	srcGets := src.gets
	r2 := lockedRun(t, src, dst, "run-2", t0.Add(2*time.Hour))
	if r2.Result != "ok" || r2.Skipped != listed || r2.Copied != 4-listed {
		t.Fatalf("the next run copies only the rest: %+v (listed %d)", r2, listed)
	}
	for _, m := range manifestsOf(t, dst) {
		for _, e := range m.Versions {
			if e.Status == StatusPresent {
				t.Errorf("%s was found without being listed and read again", e.CopyKey)
			}
		}
	}
	if got := src.gets - srcGets; got != 2*(4-listed) {
		t.Errorf("the source was read %d times: nothing already listed may be read again", got)
	}
}

func TestTheManifestIsCheckpointedInPartsAndEveryPartIsValidAndNamedByItsObjects(t *testing.T) {
	src, dst := fixture(), newMem()
	c := &Copier{Src: src, Dst: dst, Log: discard(), Now: func() time.Time { return t0.Add(time.Hour) },
		Conf: Config{Job: "rec", RunID: "run-1", Layout: LayoutLockedVersions, SrcPrefix: "rec", DstPrefix: "turin/rec", CheckpointEntries: 1}}
	if r := c.Run(context.Background()); r.Result != "ok" || r.Copied != 4 {
		t.Fatalf("%+v", r)
	}
	ms := manifestsOf(t, dst)
	if len(ms) < 3 {
		t.Fatalf("%d parts for 3 keys at one entry each: %v", len(ms), keysUnder(dst, "_manifests/"))
	}
	total := 0
	for k, m := range ms {
		total += len(m.Versions)
		for _, e := range m.Versions {
			if dst.objs["turin/rec/"+e.CopyKey].meta[MetaManifest] != k {
				t.Errorf("%s names %q, but is listed by %q", e.CopyKey, dst.objs["turin/rec/"+e.CopyKey].meta[MetaManifest], k)
			}
		}
	}
	if total != 4 {
		t.Errorf("%d entries over all parts", total)
	}
	if k1, _ := ManifestPartKey(t0, "r", 1); k1 != ManifestKey(t0, "r") {
		t.Error("part 1 is the run's manifest")
	}
	// a second run skips everything from the parts
	if r := lockedRun(t, src, dst, "run-2", t0.Add(2*time.Hour)); r.Copied != 0 || r.Skipped != 4 {
		t.Fatalf("%+v", r)
	}
}

func TestALockStateWrittenBehindAFailedPartIsTrustedThroughItsCoverSoNothingIsRewritten(t *testing.T) {
	src, dst := fixture(), newMem()
	lockedRun(t, src, dst, "run-1", t0.Add(time.Hour))
	src.setRet("rec/a.bin", "v1", store.Retention{Mode: "COMPLIANCE", Until: until.Add(24 * time.Hour)})
	dst.failManifests = 1 // the checkpoint after a.bin fails: state 2 names a part that is never written
	c := &Copier{Src: src, Dst: dst, Log: discard(), Now: func() time.Time { return t0.Add(2 * time.Hour) },
		Conf: Config{Job: "rec", RunID: "run-2", Layout: LayoutLockedVersions, SrcPrefix: "rec", DstPrefix: "turin/rec", CheckpointEntries: 1}}
	if r := c.Run(context.Background()); r.Result != "failed" || r.LockUpdates != 1 || r.Unrecorded != 0 {
		t.Fatalf("%+v", r)
	}
	if _, ok := dst.objs["turin/rec/"+CoversDir+LockKey("objects/a.bin/v1", 2)]; !ok {
		t.Fatalf("the carried lock state needs a cover: %v", keysUnder(dst, "_covers/"))
	}
	r3 := lockedRun(t, src, dst, "run-3", t0.Add(3*time.Hour))
	if r3.Result != "ok" || r3.LockUpdates != 0 {
		t.Fatalf("state 2 is listed through its cover: nothing is written again: %+v", r3)
	}
	if _, ok := dst.objs["turin/rec/"+LockKey("objects/a.bin/v1", 3)]; ok {
		t.Fatal("a redundant state 3 was written")
	}
}

func TestAFailedCoverIsNotAnUnrecordedVersionAndAFailedFinalPartNamesEveryUnrecordedCopyKey(t *testing.T) {
	src, dst := fixture(), newMem()
	dst.failManifests = 1
	dst.failPut = "/_covers/"
	c := &Copier{Src: src, Dst: dst, Log: discard(), Now: func() time.Time { return t0.Add(time.Hour) },
		Conf: Config{Job: "rec", RunID: "run-1", Layout: LayoutLockedVersions, SrcPrefix: "rec", DstPrefix: "turin/rec", CheckpointEntries: 1}}
	if r := c.Run(context.Background()); r.Result != "failed" || r.Unrecorded != 0 {
		t.Fatalf("a version a manifest lists is not unrecorded: %+v", r)
	}
	src2, dst2 := fixture(), newMem()
	dst2.failManifests = 100
	var buf bytes.Buffer
	c2 := &Copier{Src: src2, Dst: dst2, Log: slog.New(slog.NewTextHandler(&buf, nil)), Now: func() time.Time { return t0.Add(time.Hour) },
		Conf: Config{Job: "rec", RunID: "run-1", Layout: LayoutLockedVersions, SrcPrefix: "rec", DstPrefix: "turin/rec", CheckpointEntries: 1}}
	if r := c2.Run(context.Background()); r.Unrecorded != 4 {
		t.Fatalf("%+v", r)
	}
	for _, ck := range []string{"objects/a.bin/v1", "objects/a.bin/v2", "objects/dir/b.bin/null", "objects/gone.bin/g1"} {
		if !strings.Contains(buf.String(), "copy_key=turin/rec/"+ck+" ") {
			t.Errorf("no WARN names %s:\n%s", ck, buf.String())
		}
	}
}

// fakeLocker is an in-memory Lease: a holder with an expiry, like the real one.
type fakeLocker struct {
	mu      sync.Mutex
	holder  string
	expires time.Time
	now     func() time.Time
	lost    chan struct{}
	rel     int
}

func (f *fakeLocker) Acquire(_ context.Context, name, holder string) (Lock, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.holder != "" && f.now().Before(f.expires) {
		return nil, &HeldError{Name: name, Holder: f.holder}
	}
	f.holder, f.expires, f.lost = holder, f.now().Add(time.Minute), make(chan struct{})
	return &fakeLock{f: f, me: holder, lost: f.lost}, nil
}

type fakeLock struct {
	f    *fakeLocker
	me   string
	lost chan struct{}
}

func (l *fakeLock) Lost() <-chan struct{} { return l.lost }
func (l *fakeLock) Release(context.Context) error {
	l.f.mu.Lock()
	defer l.f.mu.Unlock()
	if l.f.holder == l.me {
		l.f.holder = ""
	}
	l.f.rel++
	return nil
}

func runWithLease(src *memVersions, dst *memStore, lk Locker, runID string, at time.Time) Result {
	c := &Copier{Src: src, Dst: dst, Log: discard(), Locker: lk, Now: func() time.Time { return at },
		Conf: Config{Job: "rec", RunID: runID, Layout: LayoutLockedVersions, SrcPrefix: "rec", DstPrefix: "turin/rec", LeaseName: "backup-copy-rec"}}
	return c.Run(context.Background())
}

func TestASecondRunIsRefusedWhileTheFirstHoldsTheLeaseAndWritesNothing(t *testing.T) {
	src, dst := fixture(), newMem()
	clock := t0
	lk := &fakeLocker{now: func() time.Time { return clock }}
	if _, err := lk.Acquire(context.Background(), "backup-copy-rec", "run-1"); err != nil { // run-1 is in progress
		t.Fatal(err)
	}
	r := runWithLease(src, dst, lk, "run-2", t0)
	if r.Result != "failed" || r.Reason != ReasonConcurrent || r.Copied != 0 || len(dst.objs) != 0 || len(dst.ops) != 0 {
		t.Fatalf("%+v ops %v", r, dst.ops)
	}
}

func TestALeaseOfADeadRunIsTakenOverAndReleasedAtTheEnd(t *testing.T) {
	src, dst := fixture(), newMem()
	clock := t0
	lk := &fakeLocker{now: func() time.Time { return clock }}
	if _, err := lk.Acquire(context.Background(), "backup-copy-rec", "dead-run"); err != nil {
		t.Fatal(err)
	}
	clock = t0.Add(2 * time.Minute) // past its expiry: the holder never renewed
	r := runWithLease(src, dst, lk, "run-2", clock)
	if r.Result != "ok" || r.Copied != 4 {
		t.Fatalf("%+v", r)
	}
	if lk.holder != "" || lk.rel != 1 {
		t.Fatalf("the lease is released at the end: holder %q releases %d", lk.holder, lk.rel)
	}
	if r := runWithLease(src, dst, lk, "run-3", clock); r.Result != "ok" {
		t.Fatalf("a released lease can be taken at once: %+v", r)
	}
}

// An index state that cannot be written fails the run, but the versions are already in its manifest: the next run finds them covered
// (it copies nothing), writes the index from what the manifests recorded, and the index then lists every version with the order key
// the manifest holds. This is the guarantee the "unrecorded index" comment of copyGroup states.
func TestAnIndexThatCouldNotBeWrittenIsWrittenByTheNextRunFromWhatTheManifestsRecorded(t *testing.T) {
	s := &memVersions{}
	for i, id := range []string{"v1", "v2", "v3"} {
		s.add("rec/a.bin", id, "content-"+id, t0.Add(time.Duration(i)*time.Second), comp)
	}
	d := newMem()
	d.failPut = "/_index/"
	r1 := lockedRun(t, s, d, "run-1", t0.Add(time.Hour))
	if r1.Result != "failed" || r1.Copied != 3 {
		t.Fatalf("a failed index write fails the run, the copies stand: %+v", r1)
	}
	if got := indexKeysOf(d, "a.bin"); len(got) != 0 {
		t.Fatalf("no index state may exist yet: %v", got)
	}
	d.failPut = ""
	r2 := lockedRun(t, s, d, "run-2", t0.Add(2*time.Hour))
	if r2.Result != "ok" || r2.Copied != 0 || r2.Skipped != 3 {
		t.Fatalf("the versions are covered, nothing is copied again: %+v", r2)
	}
	ks := indexKeysOf(d, "a.bin")
	if len(ks) != 1 {
		t.Fatalf("the next run must write state 1: %v", keysUnder(d, "_index/"))
	}
	doc, err := DecodeIndex(d.objs[ks[0]].data)
	if err != nil || doc.N != 1 || len(doc.Versions) != 3 {
		t.Fatalf("%v %+v", err, doc)
	}
	orders := orderOf(t, d, "a.bin")
	for _, iv := range doc.Versions {
		if orders[iv.SourceVersionID] != iv.Order || iv.Order == "" {
			t.Errorf("%s: index order %q, manifest order %q", iv.SourceVersionID, iv.Order, orders[iv.SourceVersionID])
		}
	}
}

func TestARunThatLosesItsLeaseStopsAndIsNotOk(t *testing.T) {
	src, dst := fixture(), newMem()
	clock := t0
	lk := &fakeLocker{now: func() time.Time { return clock }}
	dst.onPutCtx = func(ctx context.Context, n int) {
		if n == 2 {
			close(lk.lost) // another run took it
			select {       // the run notices through a goroutine of its own and cancels its context: wait for exactly that
			case <-ctx.Done():
				if !errors.Is(context.Cause(ctx), errLeaseLost) {
					t.Errorf("the context was cancelled for another reason: %v", context.Cause(ctx))
				}
			case <-time.After(30 * time.Second):
				t.Error("the run did not notice that its lease was lost")
			}
		}
	}
	r := runWithLease(src, dst, lk, "run-1", t0)
	if r.Result != "failed" || r.Reason != ReasonConcurrent {
		t.Fatalf("%+v", r)
	}
	if r.Copied >= 4 {
		t.Fatalf("a run that lost its lease must stop: %+v", r)
	}
	if len(keysUnder(dst, "_index/")) != 0 {
		t.Fatalf("after the loss nothing but the final manifest part is written: %v", keysUnder(dst, "_index/"))
	}
	listed := 0
	for _, m := range manifestsOf(t, dst) {
		listed += len(m.Versions)
	}
	if listed != r.Copied {
		t.Fatalf("the final part still records what was copied (%d): %d listed", r.Copied, listed)
	}
	// The next run indexes the versions whose index state the lost run skipped, with the order keys the manifest recorded.
	dst.onPutCtx = nil
	if r2 := lockedRun(t, src, dst, "run-2", t0.Add(time.Hour)); r2.Result != "ok" {
		t.Fatalf("%+v", r2)
	}
	for _, key := range []string{"a.bin", "dir/b.bin", "gone.bin"} {
		orders := orderOf(t, dst, key)
		ks := indexKeysOf(dst, key)
		if len(ks) == 0 {
			t.Fatalf("no index state for %s after the next run: %v", key, keysUnder(dst, "_index/"))
		}
		doc, err := DecodeIndex(dst.objs[ks[len(ks)-1]].data)
		if err != nil || len(doc.Versions) != len(orders) {
			t.Fatalf("%s: the index must list its %d versions: %v %+v", key, len(orders), err, doc)
		}
		for _, iv := range doc.Versions {
			if orders[iv.SourceVersionID] != iv.Order {
				t.Errorf("%s %s: index order %q, manifest order %q", key, iv.SourceVersionID, iv.Order, orders[iv.SourceVersionID])
			}
		}
	}
}
