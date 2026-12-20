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

// copyOf builds a copy the way the copier lays it out: objects/<key>/<version> and one manifest.
func copyOf(vs ...copier.ManifestVersion) (*memCopy, map[string][]byte) {
	c := &memCopy{objs: map[string][]byte{}}
	content := map[string][]byte{}
	m := copier.Manifest{Format: copier.ManifestFormat, Job: "rec", RunID: "r1", Started: t0.Format(time.RFC3339)}
	for _, v := range vs {
		b := []byte(fmt.Sprintf("content of %s %s", v.Key, v.SourceVersionID))
		v.CopyKey = copier.CopyKey(v.Key, v.SourceVersionID)
		v.Size, v.SHA256, v.Status = int64(len(b)), sum(b), "copied"
		c.objs["turin/rec/"+v.CopyKey] = b
		content[v.Key+"@"+v.SourceVersionID] = b
		m.Versions = append(m.Versions, v)
	}
	body, _ := json.Marshal(m)
	c.objs["turin/rec/"+copier.ManifestKey(t0, "r1")] = body
	return c, content
}

func vers() []copier.ManifestVersion {
	return []copier.ManifestVersion{
		// listed out of order on purpose: the restore orders versions of a key by their source time
		{Key: "a.bin", SourceVersionID: "v2", LastModified: t0.Add(time.Hour).Format(time.RFC3339), LockMode: "COMPLIANCE", RetainUntil: until.Format(time.RFC3339)},
		{Key: "a.bin", SourceVersionID: "v1", LastModified: t0.Format(time.RFC3339), LockMode: "COMPLIANCE", RetainUntil: until.Format(time.RFC3339)},
		{Key: "dir/b.bin", SourceVersionID: "null", LastModified: t0.Format(time.RFC3339)},
		{Key: "g.bin", SourceVersionID: "g1", LastModified: t0.Format(time.RFC3339), LockMode: "GOVERNANCE", RetainUntil: until.Format(time.RFC3339)},
	}
}

func run(c *memCopy, tg *memTarget) Result {
	r := &Restorer{Copy: c, Target: tg, Log: discard(), Conf: Config{SrcPrefix: "turin/rec", DstPrefix: "restored"}, Now: func() time.Time { return now }}
	return r.Run(context.Background())
}

func TestRestoreReappliesEveryLockAndKeepsVersionOrder(t *testing.T) {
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
		t.Error("the versions of a.bin were written out of order or with the wrong bytes")
	}
	for _, p := range tg.puts[:2] {
		if p.ret.Mode != "COMPLIANCE" || !p.ret.Until.Equal(until) {
			t.Errorf("%s: lock %+v", p.key, p.ret)
		}
	}
	if tg.puts[2].ret != (store.Retention{}) {
		t.Errorf("an unlocked version got a lock: %+v", tg.puts[2].ret)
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

func TestRestoreWritesNothingWhenACopyObjectDiffersFromItsManifest(t *testing.T) {
	c, _ := copyOf(vers()...)
	c.objs["turin/rec/objects/g.bin/g1"][0] ^= 1 // the last in order: earlier ones are written, this one is not
	tg := &memTarget{locked: true}
	res := run(c, tg)
	if res.Result != "failed" || res.Reason != ReasonVerify {
		t.Fatalf("%+v", res)
	}
	for _, p := range tg.puts {
		if p.key == "restored/g.bin" {
			t.Error("a corrupted copy was written")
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

func TestRestoreRefusesBadManifestsBeforeWritingAnything(t *testing.T) {
	mut := map[string]func(c *memCopy){
		"another format": func(c *memCopy) {
			for k, b := range c.objs {
				if strings.Contains(k, "_manifests") {
					c.objs[k] = bytes.Replace(b, []byte(copier.ManifestFormat), []byte("x/v9"), 1)
				}
			}
		},
		"not json": func(c *memCopy) { c.objs["turin/rec/_manifests/zz.json"] = []byte("{") },
		"copy_key that is not the version's": func(c *memCopy) {
			for k, b := range c.objs {
				if strings.Contains(k, "_manifests") {
					c.objs[k] = bytes.Replace(b, []byte(`"copy_key":"objects/g.bin/g1"`), []byte(`"copy_key":"objects/other/g1"`), 1)
				}
			}
		},
		"a lock without a date": func(c *memCopy) {
			for k, b := range c.objs {
				if strings.Contains(k, "_manifests") {
					c.objs[k] = bytes.Replace(b, []byte(`"retain_until":"`+until.Format(time.RFC3339)+`"`), []byte(`"retain_until":""`), 1)
				}
			}
		},
		"two manifests that disagree": func(c *memCopy) {
			var m copier.Manifest
			for k, b := range c.objs {
				if strings.Contains(k, "_manifests") {
					_ = json.Unmarshal(b, &m)
				}
			}
			m.Versions = m.Versions[:1]
			m.Versions[0].SHA256 = strings.Repeat("0", 64)
			b, _ := json.Marshal(m)
			c.objs["turin/rec/_manifests/zz.json"] = b
		},
	}
	for name, f := range mut {
		t.Run(name, func(t *testing.T) {
			c, _ := copyOf(vers()...)
			f(c)
			tg := &memTarget{locked: true}
			res := run(c, tg)
			if res.Result != "failed" || res.Reason != ReasonManifest || len(tg.puts) != 0 {
				t.Fatalf("%+v puts %d", res, len(tg.puts))
			}
		})
	}
}

func TestRestoreReadsSeveralManifestsAndWritesEachVersionOnce(t *testing.T) {
	c, _ := copyOf(vers()...)
	var m copier.Manifest
	for k, b := range c.objs {
		if strings.Contains(k, "_manifests") {
			_ = json.Unmarshal(b, &m)
		}
	}
	m.RunID = "r2"
	for i := range m.Versions {
		m.Versions[i].Status = "present"
	}
	b, _ := json.Marshal(m)
	c.objs["turin/rec/"+copier.ManifestKey(t0.Add(time.Hour), "r2")] = b
	tg := &memTarget{locked: true}
	res := run(c, tg)
	if res.Result != "ok" || res.Manifests != 2 || res.Restored != 4 || len(tg.puts) != 4 {
		t.Fatalf("%+v puts %d", res, len(tg.puts))
	}
}

func TestRestoreWritesWithoutALockWhenRetentionIsOver(t *testing.T) {
	v := vers()
	v[1].RetainUntil = now.Add(-time.Hour).Format(time.RFC3339) // a.bin v1
	c, _ := copyOf(v...)
	tg := &memTarget{locked: true}
	res := run(c, tg)
	if res.Result != "ok" || res.LockExpired != 1 {
		t.Fatalf("%+v", res)
	}
	if tg.puts[0].ret != (store.Retention{}) || tg.puts[1].ret.Mode != "COMPLIANCE" {
		t.Errorf("%+v %+v", tg.puts[0].ret, tg.puts[1].ret)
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
