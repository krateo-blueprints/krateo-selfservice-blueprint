// Package restore writes the versions of a locked-versions copy (see internal/copier/locked.go) into a FRESH Object Lock bucket,
// re-applying each version's original lock mode and retain-until date, and verifying every version by its SHA-256.
//
// It reads the copy through store.Source (list and read: the credential of a restore can list, the copier's destination credential
// cannot) and writes only through store.Target. It refuses to start unless the target is Object Lock enabled and holds nothing.
package restore

import (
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
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/copier"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/store"
)

// Reason is the closed set of failure reasons of the result line.
type Reason string

const (
	ReasonNone     Reason = "none"
	ReasonRefused  Reason = "refused"  // the target is not Object Lock enabled, or is not empty: nothing was written
	ReasonManifest Reason = "manifest" // a manifest is unreadable, of another format, or two manifests disagree: nothing was written
	ReasonSource   Reason = "source"   // a copy object could not be read
	ReasonVerify   Reason = "verify"   // the content differs from the manifest's sha256, at the copy or read back from the target
	ReasonTarget   Reason = "target"   // a write or a read at the target failed
)

// Event is the value of Result.Event.
const Event = "krateo.backup.restore"

// Result is the one JSON line of a restore.
type Result struct {
	Event       string `json:"event"`
	Result      string `json:"result"`
	Reason      Reason `json:"reason"`
	Manifests   int    `json:"manifests"`
	Restored    int    `json:"restored"`
	LockExpired int    `json:"lock_expired"` // versions whose retain-until had passed: written without a lock
	Bytes       int64  `json:"bytes"`
}

// Config is one restore.
type Config struct {
	SrcPrefix string // the copy's prefix (the job's destination prefix)
	DstPrefix string // prepended to every restored key
}

// Restorer runs one restore.
type Restorer struct {
	Copy   store.Source
	Target store.Target
	Log    *slog.Logger
	Conf   Config
	Now    func() time.Time // nil: time.Now
}

func norm(p string) string {
	p = strings.Trim(p, "/")
	if p == "" {
		return ""
	}
	return p + "/"
}

func (r *Restorer) now() time.Time {
	if r.Now != nil {
		return r.Now()
	}
	return time.Now()
}

type failure struct {
	reason Reason
	err    error
}

func (f *failure) Error() string { return fmt.Sprintf("%s: %v", f.reason, f.err) }

func fail(reason Reason, format string, a ...any) *failure {
	return &failure{reason, fmt.Errorf(format, a...)}
}

// Run restores and returns the result line's content.
func (r *Restorer) Run(ctx context.Context) Result {
	res := Result{Event: Event, Result: "ok", Reason: ReasonNone}
	if err := r.run(ctx, &res); err != nil {
		var f *failure
		reason := ReasonTarget
		if errors.As(err, &f) {
			reason = f.reason
		}
		r.Log.Error("restore failed", "reason", string(reason), "error", err.Error())
		res.Result, res.Reason = "failed", reason
	}
	return res
}

type entry struct {
	copier.ManifestVersion
	modified time.Time
}

func (r *Restorer) run(ctx context.Context, res *Result) error {
	r.Conf.SrcPrefix, r.Conf.DstPrefix = norm(r.Conf.SrcPrefix), norm(r.Conf.DstPrefix)
	// 1. The target: nothing is read from the copy and nothing is written before it is known to be the right place.
	locked, err := r.Target.LockEnabled(ctx)
	if err != nil {
		return fail(ReasonTarget, "reading the target's Object Lock configuration: %v", err)
	}
	if !locked {
		return fail(ReasonRefused, "the target bucket is not Object Lock enabled: a restore into it would hold nothing the lock protects")
	}
	any, err := r.Target.HasVersions(ctx)
	if err != nil {
		return fail(ReasonTarget, "listing the target: %v", err)
	}
	if any {
		return fail(ReasonRefused, "the target bucket is not empty: a restore writes into a fresh bucket only")
	}
	// 2. Every manifest is read and checked before the first write.
	entries, err := r.readManifests(ctx, res)
	if err != nil {
		return err
	}
	// 3. Versions of one key in the order they were written at the source, so the newest is the one the target serves.
	for _, e := range entries {
		if err := r.restoreOne(ctx, e, res); err != nil {
			return err
		}
	}
	return nil
}

func (r *Restorer) readManifests(ctx context.Context, res *Result) ([]entry, error) {
	objs, err := r.Copy.List(ctx, r.Conf.SrcPrefix+copier.ManifestsDir)
	if err != nil {
		return nil, fail(ReasonSource, "listing manifests: %v", err)
	}
	type id struct{ key, ver string }
	seen := map[id]entry{}
	for _, o := range objs {
		if !strings.HasSuffix(o.Key, ".json") {
			continue
		}
		rc, err := r.Copy.Get(ctx, o.Key)
		if err != nil {
			return nil, fail(ReasonSource, "reading manifest %s: %v", o.Key, err)
		}
		var m copier.Manifest
		err = json.NewDecoder(rc).Decode(&m)
		_ = rc.Close()
		if err != nil {
			return nil, fail(ReasonManifest, "manifest %s: %v", o.Key, err)
		}
		if m.Format != copier.ManifestFormat {
			return nil, fail(ReasonManifest, "manifest %s has format %q, this restore reads %q", o.Key, m.Format, copier.ManifestFormat)
		}
		res.Manifests++
		for _, v := range m.Versions {
			e, err := check(v)
			if err != nil {
				return nil, fail(ReasonManifest, "manifest %s: %v", o.Key, err)
			}
			k := id{v.Key, v.SourceVersionID}
			if prev, ok := seen[k]; ok {
				if prev.SHA256 != v.SHA256 || prev.Size != v.Size || prev.RetainUntil != v.RetainUntil || prev.LockMode != v.LockMode {
					return nil, fail(ReasonManifest, "manifest %s disagrees with another about %q version %s", o.Key, v.Key, v.SourceVersionID)
				}
				continue
			}
			seen[k] = e
		}
	}
	out := make([]entry, 0, len(seen))
	for _, e := range seen {
		out = append(out, e)
	}
	sort.Slice(out, func(i, j int) bool {
		a, b := out[i], out[j]
		if a.Key != b.Key {
			return a.Key < b.Key
		}
		if !a.modified.Equal(b.modified) {
			return a.modified.Before(b.modified)
		}
		return a.SourceVersionID < b.SourceVersionID
	})
	return out, nil
}

// check validates one manifest entry: the copy key is the one CopyKey makes of its key and version, the digest is a SHA-256, and the lock is
// something S3 accepts.
func check(v copier.ManifestVersion) (entry, error) {
	e := entry{ManifestVersion: v}
	if v.Key == "" || v.SourceVersionID == "" {
		return e, errors.New("an entry has no key or no source version id")
	}
	if v.CopyKey != copier.CopyKey(v.Key, v.SourceVersionID) {
		return e, fmt.Errorf("%q version %s: copy_key %q is not the key of that version", v.Key, v.SourceVersionID, v.CopyKey)
	}
	if b, err := hex.DecodeString(v.SHA256); err != nil || len(b) != sha256.Size {
		return e, fmt.Errorf("%q version %s: sha256 is not a SHA-256", v.Key, v.SourceVersionID)
	}
	if v.Size < 0 {
		return e, fmt.Errorf("%q version %s: negative size", v.Key, v.SourceVersionID)
	}
	switch v.LockMode {
	case "":
		if v.RetainUntil != "" {
			return e, fmt.Errorf("%q version %s: a retain_until without a lock_mode", v.Key, v.SourceVersionID)
		}
	case "COMPLIANCE", "GOVERNANCE":
		if _, err := time.Parse(time.RFC3339, v.RetainUntil); err != nil {
			return e, fmt.Errorf("%q version %s: lock_mode %s needs a retain_until: %v", v.Key, v.SourceVersionID, v.LockMode, err)
		}
	default:
		return e, fmt.Errorf("%q version %s: unknown lock_mode %q", v.Key, v.SourceVersionID, v.LockMode)
	}
	if v.LastModified != "" {
		t, err := time.Parse(time.RFC3339, v.LastModified)
		if err != nil {
			return e, fmt.Errorf("%q version %s: last_modified: %v", v.Key, v.SourceVersionID, err)
		}
		e.modified = t
	}
	return e, nil
}

func hashOf(rc io.ReadCloser, size int64) (string, error) {
	defer rc.Close()
	h := sha256.New()
	n, err := io.Copy(h, rc)
	if err != nil {
		return "", err
	}
	if n != size {
		return "", fmt.Errorf("read %d bytes, expected %d", n, size)
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

type hashingReader struct {
	r io.Reader
	h io.Writer
	n int64
}

func (h *hashingReader) Read(p []byte) (int, error) {
	n, err := h.r.Read(p)
	if n > 0 {
		h.h.Write(p[:n])
		h.n += int64(n)
	}
	return n, err
}

func (r *Restorer) restoreOne(ctx context.Context, e entry, res *Result) error {
	if ctx.Err() != nil {
		return fail(ReasonTarget, "%v", ctx.Err())
	}
	src := r.Conf.SrcPrefix + e.CopyKey
	// The copy is hashed first: an object that is not what the manifest says is never written anywhere.
	rc, err := r.Copy.Get(ctx, src)
	if err != nil {
		return fail(ReasonSource, "%s: %v", src, err)
	}
	got, err := hashOf(rc, e.Size)
	if err != nil {
		return fail(ReasonSource, "%s: %v", src, err)
	}
	if got != e.SHA256 {
		return fail(ReasonVerify, "%s: the copy's content is not the manifest's sha256", src)
	}
	ret := store.Retention{Mode: e.LockMode}
	if e.LockMode != "" {
		ret.Until, _ = time.Parse(time.RFC3339, e.RetainUntil)
		ret.Until = ret.Until.UTC()
		if !ret.Until.After(r.now()) {
			// S3 refuses a retain-until in the past: the lock has run out at the source as well, so the version is restored without one.
			r.Log.Warn("retention already over, restored without a lock", "key", e.Key, "version", e.SourceVersionID, "retain_until", e.RetainUntil)
			ret = store.Retention{}
			res.LockExpired++
		}
	}
	rc, err = r.Copy.Get(ctx, src)
	if err != nil {
		return fail(ReasonSource, "%s: %v", src, err)
	}
	defer rc.Close()
	h := sha256.New()
	hr := &hashingReader{r: rc, h: h}
	dst := r.Conf.DstPrefix + e.Key
	ver, err := r.Target.PutLocked(ctx, dst, hr, e.Size, ret)
	if err != nil {
		return fail(ReasonTarget, "put %s: %v", dst, err)
	}
	if hex.EncodeToString(h.Sum(nil)) != e.SHA256 || hr.n != e.Size {
		return fail(ReasonVerify, "%s: the copy changed while it was restored", src)
	}
	if ver == "" {
		return fail(ReasonTarget, "%s: the target returned no version id: it is not versioned", dst)
	}
	back, err := r.Target.GetVersion(ctx, dst, ver)
	if err != nil {
		return fail(ReasonVerify, "read back %s version %s: %v", dst, ver, err)
	}
	gotBack, err := hashOf(back, e.Size)
	if err != nil {
		return fail(ReasonVerify, "read back %s version %s: %v", dst, ver, err)
	}
	if gotBack != e.SHA256 {
		return fail(ReasonVerify, "%s version %s read back from the target differs from the manifest", dst, ver)
	}
	res.Restored++
	res.Bytes += e.Size
	return nil
}
