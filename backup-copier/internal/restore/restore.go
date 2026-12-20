// Package restore writes the versions of a locked-versions copy (see internal/copier/locked.go) into a FRESH Object Lock bucket,
// re-applying each version's lock mode, retain-until date and legal hold, and verifying every version by its SHA-256.
//
// It reads the copy through store.Source (list and read: the credential of a restore can list, the copier's destination credential
// cannot) and writes only through store.Target. Writes into a Object Lock COMPLIANCE bucket cannot be undone, so nothing is written
// until everything is known: the target is fresh and locked, every manifest is read and checked, every object of the copy is accounted
// for by a manifest, and every copy object has been read and has the SHA-256 its manifest gives.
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
	ReasonNone      Reason = "none"
	ReasonRefused   Reason = "refused"   // the target is not Object Lock enabled, or is not empty, or a key cannot be restored there: nothing was written
	ReasonManifest  Reason = "manifest"  // no valid manifest, an entry that is malformed, or two manifests that disagree: nothing was written
	ReasonUncovered Reason = "uncovered" // an object of the copy that no valid manifest lists: nothing was written
	ReasonSource    Reason = "source"    // a copy object could not be read, or a listed one is missing
	ReasonVerify    Reason = "verify"    // the content differs from the manifest's sha256, in the copy or read back from the target
	ReasonTarget    Reason = "target"    // a write or a read at the target failed
)

// Event is the value of Result.Event.
const Event = "krateo.backup.restore"

// RetentionMargin is how far ahead a retain-until date must be, when the version is written, for the lock to be applied: S3 refuses a
// date that is already past by the time the request is handled.
const RetentionMargin = 2 * time.Minute

// Result is the one JSON line of a restore. lock_expired counts the versions written WITHOUT their lock because the retain-until had
// passed (each is a WARN in the log): a restore with lock_expired above 0 is ok, and says so.
type Result struct {
	Event            string `json:"event"`
	Result           string `json:"result"`
	Reason           Reason `json:"reason"`
	Manifests        int    `json:"manifests"`
	ManifestsInvalid int    `json:"manifests_invalid"`
	Restored         int    `json:"restored"`
	LockExpired      int    `json:"lock_expired"`
	Bytes            int64  `json:"bytes"`
}

// Config is one restore.
type Config struct {
	SrcPrefix string // the copy's prefix (the job's destination prefix)
	DstPrefix string // prepended to every restored key: pass the source prefix to get the source's own keys back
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
	started string // the start of the newest manifest that has this version
	dstKey  string
}

type id struct{ key, ver string }

func (r *Restorer) run(ctx context.Context, res *Result) error {
	r.Conf.SrcPrefix, r.Conf.DstPrefix = norm(r.Conf.SrcPrefix), norm(r.Conf.DstPrefix)
	// The target: nothing is read from the copy and nothing is written before it is known to be the right place.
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
	// Pass 1: read and check everything. Nothing is written.
	entries, err := r.plan(ctx, res)
	if err != nil {
		return err
	}
	// Pass 2: write. By now every manifest is valid, every copy object is listed by one and has its digest, every key fits the target.
	r.Log.Info("the copy is complete and verified; writing", "versions", len(entries))
	for _, e := range entries {
		if err := r.restoreOne(ctx, e, res); err != nil {
			return err
		}
	}
	return nil
}

func (r *Restorer) readAll(ctx context.Context, key string) ([]byte, error) {
	rc, err := r.Copy.Get(ctx, key)
	if err != nil {
		return nil, err
	}
	defer rc.Close()
	return io.ReadAll(io.LimitReader(rc, 1<<30))
}

func (r *Restorer) plan(ctx context.Context, res *Result) ([]entry, error) {
	p := r.Conf.SrcPrefix
	// 1. The manifests. One that is unreadable or fails its integrity check is not used (the copier recovers what it listed in a later one).
	mobjs, err := r.Copy.List(ctx, p+copier.ManifestsDir)
	if err != nil {
		return nil, fail(ReasonSource, "listing manifests: %v", err)
	}
	merged := map[id]*entry{}
	for _, o := range mobjs {
		if !strings.HasSuffix(o.Key, ".json") {
			continue
		}
		body, err := r.readAll(ctx, o.Key)
		if err != nil {
			return nil, fail(ReasonSource, "reading manifest %s: %v", o.Key, err)
		}
		m, err := copier.DecodeManifest(body)
		if err != nil {
			r.Log.Warn("a manifest is not used", "key", o.Key, "error", err.Error())
			res.ManifestsInvalid++
			continue
		}
		res.Manifests++
		for _, v := range m.Versions {
			if err := check(v); err != nil {
				return nil, fail(ReasonManifest, "manifest %s: %v", o.Key, err)
			}
			k := id{v.Key, v.SourceVersionID}
			prev, ok := merged[k]
			if !ok {
				merged[k] = &entry{ManifestVersion: v, started: m.Started}
				continue
			}
			if prev.SHA256 != v.SHA256 || prev.Size != v.Size || prev.CopyKey != v.CopyKey || prev.Seq != v.Seq {
				return nil, fail(ReasonManifest, "manifest %s disagrees with another about %q version %s", o.Key, v.Key, v.SourceVersionID)
			}
			if m.Started >= prev.started { // the newest manifest's lock state is the latest recorded
				prev.LockMode, prev.RetainUntil, prev.LegalHold, prev.started = v.LockMode, v.RetainUntil, v.LegalHold, m.Started
			}
		}
	}
	if res.Manifests == 0 {
		return nil, fail(ReasonManifest, "no valid manifest under %q (%d unusable): wrong prefix or bucket, or the copy has no complete run", p+copier.ManifestsDir, res.ManifestsInvalid)
	}
	byCopyKey := map[string]*entry{}
	for _, e := range merged {
		byCopyKey[e.CopyKey] = e
	}
	// 2. The later lock states (_locks/<copy key>/<n>): the highest n of a version is its latest recorded lock.
	lobjs, err := r.Copy.List(ctx, p+copier.LocksDir)
	if err != nil {
		return nil, fail(ReasonSource, "listing lock states: %v", err)
	}
	high := map[string]int{}
	highKey := map[string]string{}
	for _, o := range lobjs {
		ck, n, ok := copier.ParseLockKey(strings.TrimPrefix(o.Key, p))
		if !ok {
			continue
		}
		if n > high[ck] {
			high[ck], highKey[ck] = n, o.Key
		}
	}
	for ck, key := range highKey {
		e, ok := byCopyKey[ck]
		if !ok {
			return nil, fail(ReasonManifest, "a lock state (%s) belongs to a version no manifest lists", key)
		}
		body, err := r.readAll(ctx, key)
		if err != nil {
			return nil, fail(ReasonSource, "reading lock state %s: %v", key, err)
		}
		var st copier.LockState
		if err := json.Unmarshal(body, &st); err != nil {
			return nil, fail(ReasonManifest, "lock state %s: %v", key, err)
		}
		e.LockMode, e.RetainUntil, e.LegalHold = st.Mode, st.RetainUntil, st.LegalHold
		if err := check(e.ManifestVersion); err != nil {
			return nil, fail(ReasonManifest, "lock state %s: %v", key, err)
		}
	}
	// 3. Coverage: every object of the copy is listed by a valid manifest, every listed version has its object, with its size.
	seen := map[string]bool{}
	var uncovered []string
	for _, dir := range []string{copier.ObjectsDir, copier.PrefixObjectDir} {
		objs, err := r.Copy.List(ctx, p+dir)
		if err != nil {
			return nil, fail(ReasonSource, "listing %s: %v", dir, err)
		}
		for _, o := range objs {
			ck := strings.TrimPrefix(o.Key, p)
			e, ok := byCopyKey[ck]
			if !ok {
				uncovered = append(uncovered, ck)
				continue
			}
			if o.Size != e.Size {
				return nil, fail(ReasonVerify, "%s has %d bytes, its manifest says %d", o.Key, o.Size, e.Size)
			}
			seen[ck] = true
		}
	}
	if len(uncovered) > 0 {
		sort.Strings(uncovered)
		shown := uncovered
		if len(shown) > 5 {
			shown = shown[:5]
		}
		return nil, fail(ReasonUncovered, "%d object(s) of the copy are in no valid manifest (the run that wrote them did not finish its manifest, and the copier has not run since): %s", len(uncovered), strings.Join(shown, ", "))
	}
	for ck := range byCopyKey {
		if !seen[ck] {
			return nil, fail(ReasonSource, "a manifest lists %s, which is not in the copy", ck)
		}
	}
	// 4. The target keys, and the order: per key by seq, the order the source gave, never a timestamp.
	out := make([]entry, 0, len(merged))
	for _, e := range merged {
		switch {
		case e.Key == "" && r.Conf.DstPrefix == "":
			return nil, fail(ReasonRefused, "the copy holds the source's prefix object (an empty key): pass DST_PREFIX so it has a key to be restored to")
		case e.Key == "":
			e.dstKey = r.Conf.DstPrefix
		default:
			e.dstKey = r.Conf.DstPrefix + e.Key
		}
		if len(e.dstKey) > copier.MaxKeyBytes {
			return nil, fail(ReasonRefused, "the restored key of %q would be %d bytes, S3 keys end at %d", e.Key, len(e.dstKey), copier.MaxKeyBytes)
		}
		out = append(out, *e)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Key != out[j].Key {
			return out[i].Key < out[j].Key
		}
		if out[i].Seq != out[j].Seq {
			return out[i].Seq < out[j].Seq
		}
		return out[i].SourceVersionID < out[j].SourceVersionID
	})
	for i := 1; i < len(out); i++ {
		if out[i].Key == out[i-1].Key && out[i].Seq == out[i-1].Seq {
			return nil, fail(ReasonManifest, "two versions of %q have the same order number %d", out[i].Key, out[i].Seq)
		}
	}
	// 5. Read every copy object and compare it with its manifest digest. The one irreversible step comes after this.
	for _, e := range out {
		rc, err := r.Copy.Get(ctx, p+e.CopyKey)
		if err != nil {
			return nil, fail(ReasonSource, "%s: %v", p+e.CopyKey, err)
		}
		got, err := hashOf(rc, e.Size)
		if err != nil {
			return nil, fail(ReasonSource, "%s: %v", p+e.CopyKey, err)
		}
		if got != e.SHA256 {
			return nil, fail(ReasonVerify, "%s: the copy's content is not the manifest's sha256", p+e.CopyKey)
		}
	}
	return out, nil
}

// check validates one manifest entry: the copy key is the one CopyKey makes of its key and version, the digest is a SHA-256, and the lock is
// something S3 accepts.
func check(v copier.ManifestVersion) error {
	if v.SourceVersionID == "" {
		return errors.New("an entry has no source version id")
	}
	if v.CopyKey != copier.CopyKey(v.Key, v.SourceVersionID) {
		return fmt.Errorf("%q version %s: copy_key %q is not the key of that version", v.Key, v.SourceVersionID, v.CopyKey)
	}
	if b, err := hex.DecodeString(v.SHA256); err != nil || len(b) != sha256.Size {
		return fmt.Errorf("%q version %s: sha256 is not a SHA-256", v.Key, v.SourceVersionID)
	}
	if v.Size < 0 || v.Seq < 0 {
		return fmt.Errorf("%q version %s: negative size or order", v.Key, v.SourceVersionID)
	}
	switch v.LockMode {
	case "":
		if v.RetainUntil != "" {
			return fmt.Errorf("%q version %s: a retain_until without a lock_mode", v.Key, v.SourceVersionID)
		}
	case "COMPLIANCE", "GOVERNANCE":
		if _, err := time.Parse(time.RFC3339, v.RetainUntil); err != nil {
			return fmt.Errorf("%q version %s: lock_mode %s needs a retain_until: %v", v.Key, v.SourceVersionID, v.LockMode, err)
		}
	default:
		return fmt.Errorf("%q version %s: unknown lock_mode %q", v.Key, v.SourceVersionID, v.LockMode)
	}
	switch v.LegalHold {
	case "", "ON", "OFF":
	default:
		return fmt.Errorf("%q version %s: unknown legal_hold %q", v.Key, v.SourceVersionID, v.LegalHold)
	}
	return nil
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
	ret := store.Retention{Mode: e.LockMode, LegalHold: e.LegalHold}
	if e.LockMode != "" {
		until, _ := time.Parse(time.RFC3339, e.RetainUntil)
		ret.Until = until.UTC()
		if !ret.Until.After(r.now().Add(RetentionMargin)) {
			// S3 refuses a retain-until in the past: the lock has run out at the source as well, so the version is restored without
			// one. This is said per version here and in the result line (lock_expired), never silently.
			r.Log.Warn("retention already over: restored WITHOUT its lock", "key", e.Key, "version", e.SourceVersionID, "lock_mode", e.LockMode, "retain_until", e.RetainUntil)
			ret.Mode, ret.Until = "", time.Time{}
			res.LockExpired++
		}
	}
	rc, err := r.Copy.Get(ctx, src)
	if err != nil {
		return fail(ReasonSource, "%s: %v", src, err)
	}
	defer rc.Close()
	h := sha256.New()
	hr := &hashingReader{r: rc, h: h}
	ver, err := r.Target.PutLocked(ctx, e.dstKey, hr, e.Size, ret)
	if err != nil {
		return fail(ReasonTarget, "put %s: %v", e.dstKey, err)
	}
	if hex.EncodeToString(h.Sum(nil)) != e.SHA256 || hr.n != e.Size {
		return fail(ReasonVerify, "%s: the copy changed between its check and its restore", src)
	}
	if ver == "" {
		return fail(ReasonTarget, "%s: the target returned no version id: it is not versioned", e.dstKey)
	}
	back, err := r.Target.GetVersion(ctx, e.dstKey, ver)
	if err != nil {
		return fail(ReasonVerify, "read back %s version %s: %v", e.dstKey, ver, err)
	}
	gotBack, err := hashOf(back, e.Size)
	if err != nil {
		return fail(ReasonVerify, "read back %s version %s: %v", e.dstKey, ver, err)
	}
	if gotBack != e.SHA256 {
		return fail(ReasonVerify, "%s version %s read back from the target differs from the manifest", e.dstKey, ver)
	}
	res.Restored++
	res.Bytes += e.Size
	return nil
}
