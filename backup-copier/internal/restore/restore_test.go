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
}

func (m *memTarget) LockEnabled(context.Context) (bool, error) { return m.locked, nil }
func (m *memTarget) HasVersions(context.Context) (bool, error) { return m.nonEmpty, nil }
func (m *memTarget) PutLocked(_ context.Context, key string, r io.Reader, size int64, ret store.Retention) (string, error) {
	if m.putErr != nil {
		return "", m.putErr
	}
	b, err := io.ReadAll(r)
	if err != nil {
		return "", err
	}
	if int64(len(b)) != size {
		return "", errors.New("size")
	}
	ver := fmt.Sprintf("t%d", len(m.puts)+1)
	m.puts = append(m.puts, put{key, b, ret, ver})
	return ver, nil
}
func (m *memTarget) GetVersion(_ context.Context, key, ver string) (io.ReadCloser, error) {
	for _, p := range m.puts {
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
	// listed out of order, with ONE timestamp for every version of a.bin: the order is seq, nothing else
	same := t0.Format(time.RFC3339Nano)
	return []copier.ManifestVersion{
		{Key: "a.bin", SourceVersionID: "v2", Seq: 1, IsLatest: true, LastModified: same, LockMode: "COMPLIANCE", RetainUntil: until.Format(time.RFC3339)},
		{Key: "a.bin", SourceVersionID: "v1", Seq: 0, LastModified: same, LockMode: "COMPLIANCE", RetainUntil: until.Format(time.RFC3339)},
		{Key: "dir/b.bin", SourceVersionID: "null", Seq: 0, IsLatest: true, LastModified: same, LegalHold: "ON"},
		{Key: "g.bin", SourceVersionID: "g1", Seq: 0, IsLatest: true, LastModified: same, LockMode: "GOVERNANCE", RetainUntil: until.Format(time.RFC3339)},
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
	if string(tg.puts[0].data) != string(content["a.bin@v1"]) || string(tg.puts[1].data) != string(content["a.bin@v2"]) {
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
	for _, victim := range []string{"objects/a.bin/v1", "objects/g.bin/g1"} { // the first and the last in restore order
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
		"copy_key that is not the version's": func(m *copier.Manifest) { m.Versions[3].CopyKey = "objects/other/g1" },
		"a lock without a date":              func(m *copier.Manifest) { m.Versions[0].RetainUntil = "" },
		"an unknown legal hold":              func(m *copier.Manifest) { m.Versions[2].LegalHold = "MAYBE" },
		"a sha256 that is not one":           func(m *copier.Manifest) { m.Versions[0].SHA256 = "abc" },
		"two versions with one order number": func(m *copier.Manifest) { m.Versions[1].Seq = 1 },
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

func TestRestoreUsesTheHighestNumberedLockState(t *testing.T) {
	c, _ := copyOf(vers()...)
	st := func(d time.Time, hold string) []byte {
		b, _ := json.Marshal(copier.LockState{Mode: "COMPLIANCE", RetainUntil: d.Format(time.RFC3339), LegalHold: hold})
		return b
	}
	c.objs[pfx+copier.LockKey("objects/a.bin/v2", 2)] = st(until.Add(24*time.Hour), "")
	c.objs[pfx+copier.LockKey("objects/a.bin/v2", 3)] = st(until.Add(48*time.Hour), "ON")
	tg := &memTarget{locked: true}
	if res := run(c, tg); res.Result != "ok" {
		t.Fatalf("%+v", res)
	}
	got := tg.puts[1].ret
	if got.Mode != "COMPLIANCE" || !got.Until.Equal(until.Add(48*time.Hour)) || got.LegalHold != "ON" {
		t.Errorf("%+v", got)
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
	if strings.Count(logs.String(), "WITHOUT its lock") != 2 || !strings.Contains(logs.String(), "version=v1") {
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
