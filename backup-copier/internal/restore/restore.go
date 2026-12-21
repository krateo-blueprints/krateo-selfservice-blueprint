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
	ReasonUncovered Reason = "uncovered" // an object of the copy that no valid manifest lists (with uncovered: refuse): nothing was written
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
// passed (each is a WARN in the log): a restore with lock_expired above 0 is ok, and says so. result is "ok", "partial" (with
// uncovered: skip, objects of the copy that no valid manifest lists were left out: skipped_keys names every one) or "failed".
// legal_hold_from_union counts the versions restored with a legal hold ON although the NEWEST recorded lock state says OFF: a hold is
// applied when any recorded state says ON, so an older ON that was later released at the source is kept (each is a WARN in the log,
// and the hold is released in the target by whoever may). already_present counts the versions a resumed restore found in the target, verified, and did not write again.
type Result struct {
	Event              string   `json:"event"`
	Result             string   `json:"result"`
	Reason             Reason   `json:"reason"`
	Manifests          int      `json:"manifests"`
	ManifestsInvalid   int      `json:"manifests_invalid"`
	LockStatesIgnored  int      `json:"lock_states_ignored"`
	Restored           int      `json:"restored"`
	AlreadyPresent     int      `json:"already_present"`
	LockExpired        int      `json:"lock_expired"`
	LegalHoldFromUnion int      `json:"legal_hold_from_union"`
	Skipped            int      `json:"skipped"`
	SkippedKeys        []string `json:"skipped_keys,omitempty"`
	Bytes              int64    `json:"bytes"`
}

// What a restore does with an object of the copy that no valid manifest lists.
const (
	UncoveredRefuse = "refuse" // the default: nothing is written, reason uncovered
	UncoveredSkip   = "skip"   // restore everything that is covered, list every skipped key, end "partial"
)

// Config is one restore.
type Config struct {
	SrcPrefix string // the copy's prefix (the job's destination prefix)
	DstPrefix string // prepended to every restored key: pass the source prefix to get the source's own keys back
	Uncovered string // UncoveredRefuse (default) or UncoveredSkip: the disaster-recovery choice when the source is gone and the copier cannot cover an orphan
	Resume    bool   // accept a target that holds part of this restore (an earlier run failed midway): verified versions are kept, the rest are written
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
	} else if res.Skipped > 0 {
		res.Result = "partial"
	}
	return res
}

type entry struct {
	copier.ManifestVersion
	started    string // the start of the manifest that gave the lock state
	latestN    int    // the highest lock state number seen (0: the entry's own)
	latestHold string // the legal hold that state says
	dstKey     string
}

type id struct{ key, ver string }

type lockID struct {
	key, ver string
	n        int
}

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
	if any && !r.Conf.Resume {
		return fail(ReasonRefused, "the target bucket is not empty: a restore writes into a fresh bucket only (a restore that failed midway is continued with resume)")
	}
	switch r.Conf.Uncovered {
	case "", UncoveredRefuse, UncoveredSkip:
	default:
		return fail(ReasonRefused, "uncovered must be %s or %s, not %q", UncoveredRefuse, UncoveredSkip, r.Conf.Uncovered)
	}
	// Pass 1: read and check everything. Nothing is written.
	entries, err := r.plan(ctx, res)
	if err != nil {
		return err
	}
	// A target that holds part of this restore: every version in it must be one of the plan's, in order, with its content and lock.
	var have map[string]int
	if any {
		if have, err = r.matchTarget(ctx, entries, res); err != nil {
			return err
		}
	}
	// Pass 2: write. By now every manifest is valid, every copy object is listed by one and has its digest, every key fits the target.
	r.Log.Info("the copy is complete and verified; writing", "versions", len(entries), "already_in_target", res.AlreadyPresent)
	seen := map[string]int{}
	for _, e := range entries {
		if seen[e.dstKey]++; seen[e.dstKey] <= have[e.dstKey] {
			continue
		}
		if err := r.restoreOne(ctx, e, res); err != nil {
			return fmt.Errorf("%w (nothing is lost: the versions written so far are verified, and the same restore with resume continues from here)", err)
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
	listedLocks := map[lockID]string{}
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
			if v.Status == copier.StatusLockUpdate {
				listedLocks[lockID{v.Key, v.SourceVersionID, v.LockN}] = v.LockSHA
			}
			k := id{v.Key, v.SourceVersionID}
			prev, ok := merged[k]
			if !ok {
				merged[k] = &entry{ManifestVersion: v, started: m.Started, latestN: v.LockN, latestHold: v.LegalHold}
				continue
			}
			if prev.SHA256 != v.SHA256 || prev.Size != v.Size || prev.CopyKey != v.CopyKey {
				return nil, fail(ReasonManifest, "manifest %s disagrees with another about %q version %s", o.Key, v.Key, v.SourceVersionID)
			}
			// The order key is the one the version was first recorded with (manifests come oldest first); a later manifest that says
			// otherwise is a defect of the writer, not a reason to refuse the whole restore.
			if prev.Order != v.Order {
				r.Log.Warn("a manifest gives another order key for a version: the first recorded one is used", "manifest", o.Key, "key", v.Key, "version", v.SourceVersionID)
			}
			// Every lock state a valid manifest lists counts, and a lock is never shortened by a restore: the retention is the LONGEST
			// retain-until among them, a legal hold is applied when any of them says ON.
			if v.LockN >= prev.latestN {
				prev.latestN, prev.latestHold = v.LockN, v.LegalHold
			}
			mergeLock(&prev.ManifestVersion, v)
		}
	}
	if res.Manifests == 0 {
		return nil, fail(ReasonManifest, "no valid manifest under %q (%d unusable): wrong prefix or bucket, or the copy has no complete run", p+copier.ManifestsDir, res.ManifestsInvalid)
	}
	byCopyKey := map[string]*entry{}
	for _, e := range merged {
		if e.LegalHold == "ON" && e.latestHold != "ON" {
			res.LegalHoldFromUnion++
			r.Log.Warn("a legal hold is restored ON although the newest recorded state says it is released: a hold from any recorded state is kept", "key", e.Key, "version", e.SourceVersionID)
		}
		byCopyKey[e.CopyKey] = e
	}
	// 2. The later lock states (_locks/<copy key>/<n>) are applied from the manifests that list them (above). The objects are only a
	// cross-check: one that no valid manifest lists with the SHA-256 of what is stored (a run that died before its manifest, or a
	// corrupt body) is ignored and counted.
	lobjs, err := r.Copy.List(ctx, p+copier.LocksDir)
	if err != nil {
		return nil, fail(ReasonSource, "listing lock states: %v", err)
	}
	copyKeyToID := map[string]id{}
	for k, e := range merged {
		copyKeyToID[e.CopyKey] = k
	}
	for _, o := range lobjs {
		ck, n, ok := copier.ParseLockKey(strings.TrimPrefix(o.Key, p))
		if !ok {
			continue
		}
		k, known := copyKeyToID[ck]
		want, listed := listedLocks[lockID{k.key, k.ver, n}]
		trusted := false
		if known && listed {
			if body, err := r.readAll(ctx, o.Key); err == nil {
				sum := sha256.Sum256(body)
				trusted = hex.EncodeToString(sum[:]) == want
			}
		}
		if !trusted {
			r.Log.Warn("a lock state is not listed by any valid manifest, or is corrupt: ignored", "key", o.Key)
			res.LockStatesIgnored++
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
		if r.Conf.Uncovered != UncoveredSkip {
			shown := uncovered
			if len(shown) > 5 {
				shown = shown[:5]
			}
			return nil, fail(ReasonUncovered, "%d object(s) of the copy are in no valid manifest (the run that wrote them did not finish its manifest, and the copier has not run since): %s (uncovered: skip restores the rest and lists these)", len(uncovered), strings.Join(shown, ", "))
		}
		for _, ck := range uncovered {
			r.Log.Warn("skipped: an object of the copy that no valid manifest lists", "key", p+ck)
			res.SkippedKeys = append(res.SkippedKeys, p+ck)
		}
		res.Skipped = len(uncovered)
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
	// Per key by the order key the copier recorded, and by nothing else (not the version id, not the position in any listing). Two
	// versions can share one only when one of them is older than an already expired, already copied version: then the source's
	// last-modified time, then the version id, decide.
	sort.Slice(out, func(i, j int) bool {
		if out[i].Key != out[j].Key {
			return out[i].Key < out[j].Key
		}
		if out[i].Order != out[j].Order {
			return out[i].Order < out[j].Order
		}
		if li, lj := mustTimeNano(out[i].LastModified), mustTimeNano(out[j].LastModified); !li.Equal(lj) {
			return li.Before(lj) // parsed: "…:05Z" and "…:05.5Z" do not compare as strings
		}
		return out[i].SourceVersionID < out[j].SourceVersionID
	})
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
	if v.Size < 0 {
		return fmt.Errorf("%q version %s: negative size", v.Key, v.SourceVersionID)
	}
	if !copier.ValidOrder(v.Order) {
		return fmt.Errorf("%q version %s: order %q is not a well-formed order key", v.Key, v.SourceVersionID, v.Order)
	}
	if v.Status == copier.StatusLockUpdate && (v.LockN < 2 || v.LockSHA == "") {
		return fmt.Errorf("%q version %s: a lock-update entry without its state number and sha256", v.Key, v.SourceVersionID)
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
	ret, expired := r.lockFor(e)
	if expired {
		// S3 refuses a retain-until in the past: the lock has run out at the source as well, so the version is restored without
		// one. This is said per version here and in the result line (lock_expired), never silently.
		r.Log.Warn("retention already over: restored WITHOUT its lock", "key", e.Key, "version", e.SourceVersionID, "lock_mode", e.LockMode, "retain_until", e.RetainUntil)
		res.LockExpired++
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

// lockFor is the lock a version is written with: its recorded one, or none when the retain-until is past (within RetentionMargin).
func (r *Restorer) lockFor(e entry) (ret store.Retention, expired bool) {
	ret = store.Retention{Mode: e.LockMode, LegalHold: e.LegalHold}
	if e.LockMode == "" {
		return ret, false
	}
	until, _ := time.Parse(time.RFC3339, e.RetainUntil)
	ret.Until = until.UTC()
	if !ret.Until.After(r.now().Add(RetentionMargin)) {
		return store.Retention{LegalHold: e.LegalHold}, true
	}
	return ret, false
}

// matchTarget checks a target that is not empty against the plan. It is accepted only as the target of THIS restore, that failed
// midway: every key in it is a planned key, its versions are the first ones of that key in the plan's order, each with the content
// the manifest gives and the lock it would be written with. Anything else (a foreign object, a delete marker, a version with other
// content or another lock, more versions than planned) refuses the restore and nothing is written. It returns, per target key, how
// many versions are already there. The target's keys and versions are held in memory: one small record each, bounded by the plan.
func (r *Restorer) matchTarget(ctx context.Context, plan []entry, res *Result) (map[string]int, error) {
	byKey := map[string][]entry{}
	for _, e := range plan {
		byKey[e.dstKey] = append(byKey[e.dstKey], e) // plan order = order key order
	}
	var groups [][]store.Version
	var cur []store.Version
	flush := func() {
		if len(cur) > 0 {
			groups = append(groups, cur)
			cur = nil
		}
	}
	err := r.Target.ListVersions(ctx, "", func(v store.Version) error {
		if len(cur) > 0 && cur[0].Key != v.Key {
			flush()
		}
		cur = append(cur, v)
		return nil
	})
	flush()
	if err != nil {
		return nil, fail(ReasonTarget, "listing the target: %v", err)
	}
	have := map[string]int{}
	for _, g := range groups {
		key := g[0].Key
		planned, ok := byKey[key]
		if !ok {
			return nil, fail(ReasonRefused, "the target holds %q, which is not part of this copy: a restore continues only into its own target", key)
		}
		vers, ok := store.OldestFirst(g)
		if !ok {
			return nil, fail(ReasonRefused, "the target's listing of %q does not say which version is the newest: it cannot be matched", key)
		}
		if len(vers) > len(planned) {
			return nil, fail(ReasonRefused, "the target holds %d versions of %q, the copy has %d", len(vers), key, len(planned))
		}
		for i, tv := range vers {
			e := planned[i]
			if tv.DeleteMarker {
				return nil, fail(ReasonRefused, "the target holds a delete marker for %q", key)
			}
			if tv.Size != e.Size {
				return nil, fail(ReasonRefused, "the target's version %d of %q has %d bytes, the manifest says %d", i+1, key, tv.Size, e.Size)
			}
			rc, err := r.Target.GetVersion(ctx, key, tv.VersionID)
			if err != nil {
				return nil, fail(ReasonTarget, "reading %q version %s: %v", key, tv.VersionID, err)
			}
			got, err := hashOf(rc, e.Size)
			if err != nil {
				return nil, fail(ReasonTarget, "reading %q version %s: %v", key, tv.VersionID, err)
			}
			if got != e.SHA256 {
				return nil, fail(ReasonRefused, "the target's version %d of %q is not the content of the copy's", i+1, key)
			}
			rt, err := r.Target.Retention(ctx, key, tv.VersionID)
			if err != nil {
				return nil, fail(ReasonTarget, "reading the lock of %q version %s: %v", key, tv.VersionID, err)
			}
			if !r.sameLockAsPlanned(e, rt) {
				return nil, fail(ReasonRefused, "the target's version %d of %q has another lock than the manifest's (%s until %s, legal hold %q)", i+1, key, e.LockMode, e.RetainUntil, e.LegalHold)
			}
		}
		have[key] = len(vers)
		res.AlreadyPresent += len(vers)
	}
	return have, nil
}

// sameLockAsPlanned: the version in the target has the lock the plan gives it now. A lock that has run out since the earlier run is
// then absent in the plan and may be present in the target (it was written while still in the future), and the other way round never.
func (r *Restorer) sameLockAsPlanned(e entry, got store.Retention) bool {
	want, expired := r.lockFor(e)
	hold := func(s string) string {
		if s == "OFF" {
			return ""
		}
		return s
	}
	if hold(got.LegalHold) != hold(want.LegalHold) {
		return false
	}
	if got.Mode == "" {
		return want.Mode == ""
	}
	if expired {
		want.Mode, want.Until = e.LockMode, mustTime(e.RetainUntil)
	}
	return got.Mode == want.Mode && got.Until.Unix() == want.Until.Unix()
}

func mustTime(s string) time.Time { t, _ := time.Parse(time.RFC3339, s); return t.UTC() }

// mergeLock folds one more recorded lock state of the same version into dst: the longest retention wins (COMPLIANCE over GOVERNANCE on
// the same date), and the legal hold is ON when any state says so.
func mergeLock(dst *copier.ManifestVersion, v copier.ManifestVersion) {
	if v.LockMode != "" {
		du, vu := mustTime(dst.RetainUntil), mustTime(v.RetainUntil)
		if dst.LockMode == "" || vu.After(du) || (vu.Equal(du) && v.LockMode == "COMPLIANCE") {
			dst.LockMode, dst.RetainUntil = v.LockMode, v.RetainUntil
		}
	}
	if v.LegalHold == "ON" || dst.LegalHold == "" {
		dst.LegalHold = v.LegalHold
	}
	if v.LockN > dst.LockN {
		dst.LockN = v.LockN
	}
}

func mustTimeNano(s string) time.Time { t, _ := time.Parse(time.RFC3339Nano, s); return t.UTC() }
