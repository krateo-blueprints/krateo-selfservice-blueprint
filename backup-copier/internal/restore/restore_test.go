package restore

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/copier"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/store"
)

func discard() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

func sum(b []byte) string { s := sha256.Sum256(b); return hex.EncodeToString(s[:]) }

// memCopy is the Turin copy: a store.Source over a map.
type memCopy struct{ objs map[string][]byte }

func (m *memCopy) List(_ context.Context, prefix string) ([]store.Object, error) {
	var out []store.Object
	for k, b := range m.objs {
		if strings.HasPrefix(k, prefix) {
			out = append(out, store.Object{Key: k, Size: int64(len(b))})
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Key < out[j].Key })
	return out, nil
}

func (m *memCopy) Get(_ context.Context, key string) (io.ReadCloser, error) {
	b, ok := m.objs[key]
	if !ok {
		return nil, store.ErrNotFound
	}
	return io.NopCloser(bytes.NewReader(b)), nil
}

type put struct {
	key  string
	data []byte
	ret  store.Retention
	ver  string
}

// memTarget records every write with the lock it carried.
type memTarget struct {
	locked, nonEmpty bool
	puts             []put
	corruptReadBack  bool
	putErr           error
	failAt           int // the failAt-th PutLocked fails (1-based), 0: never
	calls            int
	foreign          []put                      // objects already in the bucket that are none of the copy's
	retOverride      map[string]store.Retention // version id -> the lock it reports instead of the written one
}

func (m *memTarget) LockEnabled(context.Context) (bool, error) { return m.locked, nil }
func (m *memTarget) HasVersions(context.Context) (bool, error) {
	return m.nonEmpty || len(m.puts) > 0 || len(m.foreign) > 0, nil
}

// ListVersions lists like S3: by key, the newest version of a key first, IsLatest on it.
func (m *memTarget) ListVersions(_ context.Context, _ string, fn func(store.Version) error) error {
	all := append(append([]put(nil), m.foreign...), m.puts...)
	var keys []string
	by := map[string][]put{}
	for _, p := range all {
		if _, ok := by[p.key]; !ok {
			keys = append(keys, p.key)
		}
		by[p.key] = append(by[p.key], p)
	}
	sort.Strings(keys)
	for _, k := range keys {
		ps := by[k]
		for i := len(ps) - 1; i >= 0; i-- {
			if err := fn(store.Version{Key: k, VersionID: ps[i].ver, Size: int64(len(ps[i].data)), IsLatest: i == len(ps)-1}); err != nil {
				return err
			}
		}
	}
	return nil
}

func (m *memTarget) Retention(_ context.Context, key, ver string) (store.Retention, error) {
	if r, ok := m.retOverride[ver]; ok {
		return r, nil
	}
	for _, p := range append(append([]put(nil), m.foreign...), m.puts...) {
		if p.key == key && p.ver == ver {
			return p.ret, nil
		}
	}
	return store.Retention{}, store.ErrNotFound
}
func (m *memTarget) PutLocked(_ context.Context, key string, r io.Reader, size int64, ret store.Retention) (string, error) {
	m.calls++
	if m.putErr != nil || (m.failAt > 0 && m.calls == m.failAt) {
		if m.putErr == nil {
			return "", errors.New("injected: the target failed")
		}
		return "", m.putErr
	}
	b, err := io.ReadAll(r)
	if err != nil {
		return "", err
	}
	if int64(len(b)) != size {
		return "", errors.New("size")
	}
	ver := fmt.Sprintf("t%d", len(m.puts)+len(m.foreign)+1)
	m.puts = append(m.puts, put{key, b, ret, ver})
	return ver, nil
}
func (m *memTarget) GetVersion(_ context.Context, key, ver string) (io.ReadCloser, error) {
	for _, p := range append(append([]put(nil), m.foreign...), m.puts...) {
		if p.key == key && p.ver == ver {
			b := append([]byte(nil), p.data...)
			if m.corruptReadBack && len(b) > 0 {
				b[0] ^= 1
			}
			return io.NopCloser(bytes.NewReader(b)), nil
		}
	}
	return nil, store.ErrNotFound
}

var (
	t0    = time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC)
	until = time.Date(2027, 6, 1, 0, 0, 0, 0, time.UTC)
	now   = time.Date(2026, 12, 20, 0, 0, 0, 0, time.UTC)
)

const pfx = "turin/rec/"

// copyOf builds a copy the way the copier lays it out: objects/<key>/<version>, one manifest (with its integrity), no other object.
func copyOf(vs ...copier.ManifestVersion) (*memCopy, map[string][]byte) {
	c := &memCopy{objs: map[string][]byte{}}
	content := map[string][]byte{}
	m := copier.Manifest{Format: copier.ManifestFormat, Job: "rec", RunID: "r1", Started: t0.Format(time.RFC3339), SourcePrefix: "rec/"}
	for _, v := range vs {
		b := []byte(fmt.Sprintf("content of %s %s", v.Key, v.SourceVersionID))
		v.CopyKey = copier.CopyKey(v.Key, v.SourceVersionID)
		if v.Order == "" {
			v.Order = "i"
		}
		v.Size, v.SHA256, v.Status = int64(len(b)), sum(b), "copied"
		c.objs[pfx+v.CopyKey] = b
		content[v.Key+"@"+v.SourceVersionID] = b
		m.Versions = append(m.Versions, v)
	}
	body, _ := copier.EncodeManifest(m)
	c.objs[pfx+copier.ManifestKey(t0, "r1")] = body
	return c, content
}

func vers() []copier.ManifestVersion {
	// Listed out of order, with ONE timestamp for every version of a.bin, and with version ids that sort OPPOSITE to the order keys
	// ("z1" is the older: order "i"; "b2" the newer: order "r"): the order is the order key, nothing else.
	same := t0.Format(time.RFC3339Nano)
	return []copier.ManifestVersion{
		{Key: "a.bin", SourceVersionID: "b2", Order: "r", IsLatest: true, LastModified: same, LockMode: "COMPLIANCE", RetainUntil: until.Format(time.RFC3339)},
		{Key: "a.bin", SourceVersionID: "z1", Order: "i", LastModified: same, LockMode: "COMPLIANCE", RetainUntil: until.Format(time.RFC3339)},
		{Key: "dir/b.bin", SourceVersionID: "null", Order: "i", IsLatest: true, LastModified: same, LegalHold: "ON"},
		{Key: "g.bin", SourceVersionID: "g1", Order: "i", IsLatest: true, LastModified: same, LockMode: "GOVERNANCE", RetainUntil: until.Format(time.RFC3339)},
	}
}

func run(c *memCopy, tg *memTarget) Result { return runWith(c, tg, "turin/rec", "restored") }

func runWith(c *memCopy, tg *memTarget, src, dst string) Result {
	r := &Restorer{Copy: c, Target: tg, Log: discard(), Conf: Config{SrcPrefix: src, DstPrefix: dst}, Now: func() time.Time { return now }}
	return r.Run(context.Background())
}

func rewriteManifest(c *memCopy, f func(m *copier.Manifest)) {
	for k, b := range c.objs {
		if strings.Contains(k, "_manifests/") {
			m, err := copier.DecodeManifest(b)
			if err != nil {
				panic(err)
			}
			f(&m)
			c.objs[k], _ = copier.EncodeManifest(m)
		}
	}
}

func TestRestoreReappliesEveryLockAndLegalHoldAndKeepsTheSourcesOrder(t *testing.T) {
	c, content := copyOf(vers()...)
	tg := &memTarget{locked: true}
	res := run(c, tg)
	if res.Result != "ok" || res.Restored != 4 || res.Manifests != 1 || res.LockExpired != 0 {
		t.Fatalf("%+v", res)
	}
	var order []string
	for _, p := range tg.puts {
		order = append(order, p.key)
	}
	if strings.Join(order, ",") != "restored/a.bin,restored/a.bin,restored/dir/b.bin,restored/g.bin" {
		t.Fatalf("order %v", order)
	}
	if string(tg.puts[0].data) != string(content["a.bin@z1"]) || string(tg.puts[1].data) != string(content["a.bin@b2"]) {
		t.Error("the versions of a.bin were written out of the source's order (they share one timestamp)")
	}
	for _, p := range tg.puts[:2] {
		if p.ret.Mode != "COMPLIANCE" || !p.ret.Until.Equal(until) {
			t.Errorf("%s: lock %+v", p.key, p.ret)
		}
	}
	if tg.puts[2].ret != (store.Retention{LegalHold: "ON"}) {
		t.Errorf("a legal hold without a retention: %+v", tg.puts[2].ret)
	}
	if tg.puts[3].ret.Mode != "GOVERNANCE" {
		t.Errorf("the original mode is kept: %+v", tg.puts[3].ret)
	}
}

func TestRestoreRefusesATargetWithoutObjectLock(t *testing.T) {
	c, _ := copyOf(vers()...)
	tg := &memTarget{locked: false}
	if res := run(c, tg); res.Result != "failed" || res.Reason != ReasonRefused || len(tg.puts) != 0 {
		t.Fatalf("%+v puts %d", res, len(tg.puts))
	}
}

func TestRestoreRefusesANonEmptyTarget(t *testing.T) {
	c, _ := copyOf(vers()...)
	tg := &memTarget{locked: true, nonEmpty: true}
	if res := run(c, tg); res.Result != "failed" || res.Reason != ReasonRefused || len(tg.puts) != 0 {
		t.Fatalf("%+v puts %d", res, len(tg.puts))
	}
}

func TestRestoreOfNothingIsAFailureNamedManifestNeverOk(t *testing.T) {
	c, _ := copyOf(vers()...)
	for name, f := range map[string]func() (*memCopy, string){
		"a prefix with nothing in it": func() (*memCopy, string) { return c, "turin/other" },
		"an empty bucket":             func() (*memCopy, string) { return &memCopy{objs: map[string][]byte{}}, "turin/rec" },
		"only a manifest that fails its check": func() (*memCopy, string) {
			x, _ := copyOf(vers()...)
			for k, b := range x.objs {
				if strings.Contains(k, "_manifests/") {
					x.objs[k] = b[:len(b)-5]
				}
			}
			return x, "turin/rec"
		},
	} {
		t.Run(name, func(t *testing.T) {
			cp, prefix := f()
			tg := &memTarget{locked: true}
			res := runWith(cp, tg, prefix, "restored")
			if res.Result != "failed" || res.Reason != ReasonManifest || len(tg.puts) != 0 {
				t.Fatalf("%+v puts %d", res, len(tg.puts))
			}
		})
	}
}

func TestRestoreRefusesACopyWithAnObjectNoManifestListsAndWritesNothing(t *testing.T) {
	c, _ := copyOf(vers()...)
	c.objs[pfx+"objects/late.bin/x1"] = []byte("written by a run that died before its manifest")
	tg := &memTarget{locked: true}
	res := run(c, tg)
	if res.Result != "failed" || res.Reason != ReasonUncovered || len(tg.puts) != 0 {
		t.Fatalf("%+v puts %d", res, len(tg.puts))
	}
}

func TestRestoreRefusesAManifestThatListsAnObjectTheCopyLacks(t *testing.T) {
	c, _ := copyOf(vers()...)
	delete(c.objs, pfx+"objects/g.bin/g1")
	tg := &memTarget{locked: true}
	if res := run(c, tg); res.Result != "failed" || res.Reason != ReasonSource || len(tg.puts) != 0 {
		t.Fatalf("%+v puts %d", res, len(tg.puts))
	}
}

// Finding: a corrupt copy object found after 499 irreversible writes. Every object is read and compared BEFORE the first write.
func TestRestoreWritesNothingAtAllWhenAnyCopyObjectDiffersFromItsManifest(t *testing.T) {
	for _, victim := range []string{"objects/a.bin/z1", "objects/g.bin/g1"} { // the first and the last in restore order
		c, _ := copyOf(vers()...)
		c.objs[pfx+victim][0] ^= 1
		tg := &memTarget{locked: true}
		res := run(c, tg)
		if res.Result != "failed" || res.Reason != ReasonVerify || len(tg.puts) != 0 {
			t.Fatalf("%s: %+v puts %d", victim, res, len(tg.puts))
		}
	}
}

func TestRestoreFailsWhenWhatIsReadBackFromTheTargetDiffers(t *testing.T) {
	c, _ := copyOf(vers()...)
	tg := &memTarget{locked: true, corruptReadBack: true}
	if res := run(c, tg); res.Result != "failed" || res.Reason != ReasonVerify || res.Restored != 0 {
		t.Fatalf("%+v", res)
	}
}

func TestRestoreRefusesBadEntriesBeforeWritingAnything(t *testing.T) {
	mut := map[string]func(m *copier.Manifest){
		"copy_key that is not the version's":  func(m *copier.Manifest) { m.Versions[3].CopyKey = "objects/other/g1" },
		"a lock without a date":               func(m *copier.Manifest) { m.Versions[0].RetainUntil = "" },
		"an unknown legal hold":               func(m *copier.Manifest) { m.Versions[2].LegalHold = "MAYBE" },
		"a sha256 that is not one":            func(m *copier.Manifest) { m.Versions[0].SHA256 = "abc" },
		"an order key that is not one":        func(m *copier.Manifest) { m.Versions[1].Order = "0" },
		"a lock-update entry without a state": func(m *copier.Manifest) { m.Versions[1].Status = copier.StatusLockUpdate },
	}
	for name, f := range mut {
		t.Run(name, func(t *testing.T) {
			c, _ := copyOf(vers()...)
			rewriteManifest(c, f)
			tg := &memTarget{locked: true}
			res := run(c, tg)
			if res.Result != "failed" || res.Reason != ReasonManifest || len(tg.puts) != 0 {
				t.Fatalf("%+v puts %d", res, len(tg.puts))
			}
		})
	}
}

func TestRestoreRefusesTwoManifestsThatDisagree(t *testing.T) {
	c, _ := copyOf(vers()...)
	m, _ := copier.DecodeManifest(c.objs[pfx+copier.ManifestKey(t0, "r1")])
	m.RunID, m.Versions = "r2", m.Versions[:1]
	m.Versions[0].SHA256 = strings.Repeat("0", 64)
	c.objs[pfx+copier.ManifestKey(t0.Add(time.Hour), "r2")], _ = copier.EncodeManifest(m)
	tg := &memTarget{locked: true}
	if res := run(c, tg); res.Result != "failed" || res.Reason != ReasonManifest || len(tg.puts) != 0 {
		t.Fatalf("%+v", res)
	}
}

func TestRestoreIgnoresAnUnusableManifestWhenAValidOneCoversTheCopyAndSaysSo(t *testing.T) {
	c, _ := copyOf(vers()...)
	c.objs[pfx+copier.ManifestKey(t0.Add(time.Hour), "dead")] = []byte(`{"format":"krateo.backup.manifest/v1","versions":[`)
	tg := &memTarget{locked: true}
	res := run(c, tg)
	if res.Result != "ok" || res.Manifests != 1 || res.ManifestsInvalid != 1 || res.Restored != 4 {
		t.Fatalf("%+v", res)
	}
}

func TestRestoreReadsSeveralManifestsWritesEachVersionOnceAndTheNewestLockWins(t *testing.T) {
	c, _ := copyOf(vers()...)
	m, _ := copier.DecodeManifest(c.objs[pfx+copier.ManifestKey(t0, "r1")])
	m.RunID, m.Started = "r2", t0.Add(time.Hour).Format(time.RFC3339)
	m.Versions = []copier.ManifestVersion{m.Versions[1]} // a.bin v1, its retention extended
	m.Versions[0].Status, m.Versions[0].RetainUntil = copier.StatusLockUpdate, until.Add(24*time.Hour).Format(time.RFC3339)
	m.Versions[0].LockN, m.Versions[0].LockSHA = 2, strings.Repeat("a", 64)
	c.objs[pfx+copier.ManifestKey(t0.Add(time.Hour), "r2")], _ = copier.EncodeManifest(m)
	tg := &memTarget{locked: true}
	res := run(c, tg)
	if res.Result != "ok" || res.Manifests != 2 || res.Restored != 4 || len(tg.puts) != 4 {
		t.Fatalf("%+v puts %d", res, len(tg.puts))
	}
	if !tg.puts[0].ret.Until.Equal(until.Add(24 * time.Hour)) {
		t.Errorf("a.bin v1 got %v, the extension is %v", tg.puts[0].ret.Until, until.Add(24*time.Hour))
	}
}

// stateBody makes lock state n of a.bin b2 and the manifest entry that lists it.
func stateBody(d time.Time, hold string) []byte {
	b, _ := json.Marshal(copier.LockState{Mode: "COMPLIANCE", RetainUntil: d.Format(time.RFC3339), LegalHold: hold})
	return b
}

func addLockManifest(c *memCopy, runID string, started time.Time, entries ...copier.ManifestVersion) {
	m := copier.Manifest{Format: copier.ManifestFormat, Job: "rec", RunID: runID, Started: started.Format(time.RFC3339), SourcePrefix: "rec/", Versions: entries}
	body, _ := copier.EncodeManifest(m)
	c.objs[pfx+copier.ManifestKey(started, runID)] = body
}

func lockEntry(c *memCopy, id string, n int, body []byte) copier.ManifestVersion {
	var base copier.ManifestVersion
	m, _ := copier.DecodeManifest(c.objs[pfx+copier.ManifestKey(t0, "r1")])
	for _, v := range m.Versions {
		if v.SourceVersionID == id {
			base = v
		}
	}
	var st copier.LockState
	_ = json.Unmarshal(body, &st)
	base.Status, base.LockN, base.LockSHA = copier.StatusLockUpdate, n, sum(body)
	base.LockMode, base.RetainUntil, base.LegalHold = st.Mode, st.RetainUntil, st.LegalHold
	return base
}

func TestRestoreUsesTheHighestLockStateAValidManifestLists(t *testing.T) {
	c, _ := copyOf(vers()...)
	s2, s3 := stateBody(until.Add(24*time.Hour), ""), stateBody(until.Add(48*time.Hour), "ON")
	c.objs[pfx+copier.LockKey("objects/a.bin/b2", 2)] = s2
	c.objs[pfx+copier.LockKey("objects/a.bin/b2", 3)] = s3
	addLockManifest(c, "r2", t0.Add(time.Hour), lockEntry(c, "b2", 2, s2))
	addLockManifest(c, "r3", t0.Add(2*time.Hour), lockEntry(c, "b2", 3, s3))
	tg := &memTarget{locked: true}
	res := run(c, tg)
	if res.Result != "ok" || res.LockStatesIgnored != 0 {
		t.Fatalf("%+v", res)
	}
	got := tg.puts[1].ret
	if got.Mode != "COMPLIANCE" || !got.Until.Equal(until.Add(48*time.Hour)) || got.LegalHold != "ON" {
		t.Errorf("%+v", got)
	}
}

func TestRestoreIgnoresALockStateNoValidManifestListsAndACorruptOne(t *testing.T) {
	c, _ := copyOf(vers()...)
	s2, s3, s4 := stateBody(until.Add(24*time.Hour), ""), stateBody(until.Add(48*time.Hour), ""), stateBody(until.Add(72*time.Hour), "")
	c.objs[pfx+copier.LockKey("objects/a.bin/b2", 2)] = s2
	c.objs[pfx+copier.LockKey("objects/a.bin/b2", 3)] = []byte("{corrupt after it was listed")
	c.objs[pfx+copier.LockKey("objects/a.bin/b2", 4)] = s4 // written by a run that died before its manifest
	addLockManifest(c, "r2", t0.Add(time.Hour), lockEntry(c, "b2", 2, s2), lockEntry(c, "b2", 3, s3))
	tg := &memTarget{locked: true}
	res := run(c, tg)
	if res.Result != "ok" || res.LockStatesIgnored != 2 {
		t.Fatalf("two states are untrusted: %+v", res)
	}
	// the highest state a valid manifest LISTS is 3, whose data the manifest carries: the stored body being damaged does not lose it
	if got := tg.puts[1].ret; !got.Until.Equal(until.Add(48 * time.Hour)) {
		t.Errorf("%+v", got)
	}
}

func TestRestoreSkipsWhatNoManifestListsOnlyWhenAskedAndEndsPartial(t *testing.T) {
	c, _ := copyOf(vers()...)
	c.objs[pfx+"objects/late.bin/x1"] = []byte("orphan 1")
	c.objs[pfx+"objects/later/x2"] = []byte("orphan 2")
	tg := &memTarget{locked: true}
	if res := run(c, tg); res.Result != "failed" || res.Reason != ReasonUncovered || len(tg.puts) != 0 {
		t.Fatalf("the default refuses: %+v", res)
	}
	var logs bytes.Buffer
	r := &Restorer{Copy: c, Target: tg, Log: slog.New(slog.NewTextHandler(&logs, nil)), Conf: Config{SrcPrefix: "turin/rec", DstPrefix: "restored", Uncovered: UncoveredSkip}, Now: func() time.Time { return now }}
	res := r.Run(context.Background())
	if res.Result != "partial" || res.Reason != ReasonNone || res.Restored != 4 || res.Skipped != 2 || len(tg.puts) != 4 {
		t.Fatalf("%+v", res)
	}
	if strings.Join(res.SkippedKeys, ",") != pfx+"objects/late.bin/x1,"+pfx+"objects/later/x2" || strings.Count(logs.String(), "skipped") != 2 {
		t.Errorf("every skipped key is named: %v\n%s", res.SkippedKeys, logs.String())
	}
	r.Conf.Uncovered = "maybe"
	if res := r.Run(context.Background()); res.Result != "failed" || res.Reason != ReasonRefused {
		t.Errorf("an unknown option is refused: %+v", res)
	}
}

func TestRestoreOrdersByTheRecordedOrderKeyNotByVersionIdNorByManifestPosition(t *testing.T) {
	// two manifests, the later one holds the OLDER version; ids sort the other way round; a third version sits between by its key
	c, _ := copyOf()
	mk := func(id, order string, data string) copier.ManifestVersion {
		b := []byte(data)
		c.objs[pfx+copier.CopyKey("a.bin", id)] = b
		return copier.ManifestVersion{Key: "a.bin", SourceVersionID: id, CopyKey: copier.CopyKey("a.bin", id), Size: int64(len(b)), SHA256: sum(b), Order: order, Status: "copied"}
	}
	addLockManifest(c, "r2", t0.Add(time.Hour), mk("a-newest", "w", "newest"))
	addLockManifest(c, "r3", t0.Add(2*time.Hour), mk("z-oldest", "d", "oldest"), mk("m-middle", "k", "middle")) // copied late, between by its key
	delete(c.objs, pfx+copier.ManifestKey(t0, "r1"))
	tg := &memTarget{locked: true}
	if res := run(c, tg); res.Result != "ok" || res.Restored != 3 {
		t.Fatalf("%+v", res)
	}
	var got []string
	for _, p := range tg.puts {
		got = append(got, string(p.data))
	}
	if strings.Join(got, ",") != "oldest,middle,newest" {
		t.Fatalf("restored in the order %v", got)
	}
}

func TestRestoreWritesWithoutALockWhenRetentionIsOverAndSaysSoPerVersionAndInTheLine(t *testing.T) {
	v := vers()
	v[1].RetainUntil = now.Add(-time.Hour).Format(time.RFC3339)       // a.bin v1: over
	v[0].RetainUntil = now.Add(30 * time.Second).Format(time.RFC3339) // a.bin v2: ends before the write can land
	c, _ := copyOf(v...)
	var logs bytes.Buffer
	tg := &memTarget{locked: true}
	r := &Restorer{Copy: c, Target: tg, Log: slog.New(slog.NewTextHandler(&logs, nil)), Conf: Config{SrcPrefix: "turin/rec", DstPrefix: "restored"}, Now: func() time.Time { return now }}
	res := r.Run(context.Background())
	if res.Result != "ok" || res.LockExpired != 2 {
		t.Fatalf("%+v", res)
	}
	if tg.puts[0].ret.Mode != "" || tg.puts[1].ret.Mode != "" || tg.puts[3].ret.Mode != "GOVERNANCE" {
		t.Errorf("%+v %+v", tg.puts[0].ret, tg.puts[1].ret)
	}
	if strings.Count(logs.String(), "WITHOUT its lock") != 2 || !strings.Contains(logs.String(), "version=z1") {
		t.Errorf("one WARN per version expected:\n%s", logs.String())
	}
}

func TestRestoreKeysTooLongOrEmptyAreRefusedBeforeAnyWrite(t *testing.T) {
	c, _ := copyOf(copier.ManifestVersion{Key: strings.Repeat("k", 1020), SourceVersionID: "v1"})
	tg := &memTarget{locked: true}
	if res := run(c, tg); res.Result != "failed" || res.Reason != ReasonRefused || len(tg.puts) != 0 {
		t.Fatalf("%+v", res)
	}
	c, _ = copyOf(copier.ManifestVersion{Key: "", SourceVersionID: "p1"}, copier.ManifestVersion{Key: "a", SourceVersionID: "a1"})
	tg = &memTarget{locked: true}
	if res := runWith(c, tg, "turin/rec", ""); res.Result != "failed" || res.Reason != ReasonRefused || len(tg.puts) != 0 {
		t.Fatalf("the prefix object needs a DST_PREFIX: %+v", res)
	}
	tg = &memTarget{locked: true}
	if res := run(c, tg); res.Result != "ok" || tg.puts[0].key != "restored/" || tg.puts[1].key != "restored/a" {
		t.Fatalf("%+v %v", res, tg.puts)
	}
}

func TestRestoreReportsATargetWriteFailure(t *testing.T) {
	c, _ := copyOf(vers()...)
	tg := &memTarget{locked: true, putErr: errors.New("AccessDenied")}
	if res := run(c, tg); res.Result != "failed" || res.Reason != ReasonTarget {
		t.Fatalf("%+v", res)
	}
}

func TestMainRefusesTheSameBucketAndMissingVariables(t *testing.T) {
	env := map[string]string{"SRC_ENDPOINT": "http://a:9000", "SRC_BUCKET": "same", "SRC_ACCESS_KEY_ID": "k", "SRC_SECRET_ACCESS_KEY": "s",
		"DST_ENDPOINT": "http://a:9000", "DST_BUCKET": "same", "DST_ACCESS_KEY_ID": "k", "DST_SECRET_ACCESS_KEY": "s"}
	var out, errb bytes.Buffer
	if rc := Main(func(k string) string { return env[k] }, &out, &errb); rc != 2 || out.Len() != 0 || !strings.Contains(errb.String(), "same bucket") {
		t.Errorf("rc %d out %q err %q", rc, out.String(), errb.String())
	}
	errb.Reset()
	if rc := Main(func(string) string { return "" }, &out, &errb); rc != 2 || !strings.Contains(errb.String(), "SRC_BUCKET is not set") || strings.Contains(errb.String(), "secret") {
		t.Errorf("rc %d err %q", rc, errb.String())
	}
}

func TestRestoreThatFailedMidwayIsContinuedWithResumeAndWritesEachVersionOnce(t *testing.T) {
	c, content := copyOf(vers()...)
	tg := &memTarget{locked: true, failAt: 3}
	res := run(c, tg)
	if res.Result != "failed" || res.Reason != ReasonTarget || res.Restored != 2 || len(tg.puts) != 2 {
		t.Fatalf("%+v", res)
	}
	// without resume the half-written target is refused, as any non-empty one
	tg.failAt = 0
	if res := run(c, tg); res.Result != "failed" || res.Reason != ReasonRefused || len(tg.puts) != 2 {
		t.Fatalf("%+v", res)
	}
	r := &Restorer{Copy: c, Target: tg, Log: discard(), Conf: Config{SrcPrefix: "turin/rec", DstPrefix: "restored", Resume: true}, Now: func() time.Time { return now }}
	res = r.Run(context.Background())
	if res.Result != "ok" || res.Restored != 2 || res.AlreadyPresent != 2 || len(tg.puts) != 4 {
		t.Fatalf("%+v puts %d", res, len(tg.puts))
	}
	if string(tg.puts[0].data) != string(content["a.bin@z1"]) || string(tg.puts[1].data) != string(content["a.bin@b2"]) {
		t.Error("the versions written before the failure are not repeated")
	}
	// a second resume has nothing left to write
	res = r.Run(context.Background())
	if res.Result != "ok" || res.Restored != 0 || res.AlreadyPresent != 4 || len(tg.puts) != 4 {
		t.Fatalf("%+v", res)
	}
}

func TestResumeRefusesATargetThatIsNotThisRestoresAndWritesNothing(t *testing.T) {
	resume := func(tg *memTarget) Result {
		c, _ := copyOf(vers()...)
		r := &Restorer{Copy: c, Target: tg, Log: discard(), Conf: Config{SrcPrefix: "turin/rec", DstPrefix: "restored", Resume: true}, Now: func() time.Time { return now }}
		return r.Run(context.Background())
	}
	c0, _ := copyOf(vers()...)
	half := &memTarget{locked: true, failAt: 3}
	run(c0, half)
	half.failAt = 0
	for name, mod := range map[string]func(tg *memTarget){
		"a foreign object": func(tg *memTarget) { tg.foreign = []put{{key: "other/x", data: []byte("x"), ver: "f1"}} },
		"other content in a planned key": func(tg *memTarget) {
			tg.puts[0].data = bytes.ToUpper(tg.puts[0].data) // same size, other content
		},
		"another lock than the manifest's": func(tg *memTarget) {
			tg.retOverride = map[string]store.Retention{tg.puts[0].ver: {Mode: "COMPLIANCE", Until: until.Add(time.Hour)}}
		},
		"a missing legal hold": func(tg *memTarget) {
			tg.puts = append(tg.puts, put{key: "restored/dir/b.bin", data: []byte("content of dir/b.bin null"), ver: "tx"}) // b.bin must carry a hold
		},
	} {
		t.Run(name, func(t *testing.T) {
			tg := &memTarget{locked: true, puts: append([]put(nil), half.puts...)}
			mod(tg)
			n := len(tg.puts)
			res := resume(tg)
			if res.Result != "failed" || res.Reason != ReasonRefused || len(tg.puts) != n || res.Restored != 0 {
				t.Fatalf("%+v puts %d (was %d)", res, len(tg.puts), n)
			}
		})
	}
}

func TestRestoreNeverShortensARetentionAStaleHigherNumberedStateDoesNotWin(t *testing.T) {
	c, _ := copyOf(vers()...)
	s2, s3 := stateBody(until.Add(48*time.Hour), "ON"), stateBody(until.Add(24*time.Hour), "OFF") // state 3 is stale: shorter, hold released
	c.objs[pfx+copier.LockKey("objects/a.bin/b2", 2)] = s2
	c.objs[pfx+copier.LockKey("objects/a.bin/b2", 3)] = s3
	addLockManifest(c, "r2", t0.Add(time.Hour), lockEntry(c, "b2", 2, s2))
	addLockManifest(c, "r3", t0.Add(2*time.Hour), lockEntry(c, "b2", 3, s3))
	tg := &memTarget{locked: true}
	if res := run(c, tg); res.Result != "ok" {
		t.Fatalf("%+v", res)
	}
	got := tg.puts[1].ret // a.bin b2
	if got.Mode != "COMPLIANCE" || !got.Until.Equal(until.Add(48*time.Hour)) || got.LegalHold != "ON" {
		t.Errorf("the longest retention and the union of holds: %+v", got)
	}
	if res := run(c, &memTarget{locked: true}); res.LegalHoldFromUnion != 1 {
		t.Errorf("a hold kept from an older state is never silent: %+v", res)
	}
}

func TestRestoreComparesLastModifiedAsTimesNotStrings(t *testing.T) {
	// the same order key, so the source's last-modified decides: 10:00:05Z is BEFORE 10:00:05.5Z, though ".5Z" sorts before "Z" as text
	c, _ := copyOf()
	mk := func(id, lm, data string) copier.ManifestVersion {
		b := []byte(data)
		c.objs[pfx+copier.CopyKey("a.bin", id)] = b
		return copier.ManifestVersion{Key: "a.bin", SourceVersionID: id, CopyKey: copier.CopyKey("a.bin", id), Size: int64(len(b)), SHA256: sum(b), Order: "i", LastModified: lm, Status: "copied"}
	}
	addLockManifest(c, "r2", t0.Add(time.Hour), mk("a-later", "2026-12-01T10:00:05.5Z", "later"), mk("z-earlier", "2026-12-01T10:00:05Z", "earlier"))
	tg := &memTarget{locked: true}
	if res := run(c, tg); res.Result != "ok" {
		t.Fatalf("%+v", res)
	}
	if string(tg.puts[0].data) != "earlier" || string(tg.puts[1].data) != "later" {
		t.Fatalf("%q then %q", tg.puts[0].data, tg.puts[1].data)
	}
}
