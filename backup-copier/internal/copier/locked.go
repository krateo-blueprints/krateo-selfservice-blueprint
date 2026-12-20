package copier

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/store"
)

// Layout locked-versions: a versioned, Object Lock source whose every VERSION is copied to a write-once destination.
//
//   - Each version is copied once, to a key that encodes the version (CopyKey), so two versions of one key never collide and a re-run
//     finds each by a HEAD: the destination is still never listed.
//   - A version counts as copied only when it was read back from the destination and its SHA-256 matched, and a manifest that passes
//     its integrity check lists it. Metadata written with the object is never taken as proof: an object that is in no valid manifest
//     is read again (both sides) before it is listed, whatever its metadata says.
//   - Each run that has something to record writes ONE manifest, itself write-once and read back. It lists, for each version: key,
//     source version id, sha256, size, order (seq), lock mode, retain-until, legal hold.
//   - Lock changes at the source (an extension of a retention, a legal hold) are noticed on later runs for versions already copied and
//     recorded as numbered write-once states (_locks/), and in that run's manifest.
//   - Delete markers are not copied: the copy holds content, and a restore makes every copied version present.
const LayoutLockedVersions Layout = "locked-versions"

func (c *Copier) now() time.Time {
	if c.Now != nil {
		return c.Now()
	}
	return time.Now()
}

type verKey struct{ key, ver string }

type seqVersion struct {
	store.Version
	seq int
}

// orderVersions groups the listing by key (in listing order) and numbers the versions of each key oldest first. The order is the
// store's: the version flagged IsLatest is last; a listing that has the newest first (the S3 order) is reversed. Timestamps are never
// compared. Delete markers are dropped here; seq counts the others.
func orderVersions(in []store.Version) (out []seqVersion, markers int) {
	for i := 0; i < len(in); {
		j := i
		for j < len(in) && in[j].Key == in[i].Key {
			j++
		}
		g := append([]store.Version(nil), in[i:j]...)
		if !g[len(g)-1].IsLatest {
			for a, b := 0, len(g)-1; a < b; a, b = a+1, b-1 {
				g[a], g[b] = g[b], g[a]
			}
		}
		n := 0
		for _, v := range g {
			if v.DeleteMarker {
				markers++
				continue
			}
			out = append(out, seqVersion{v, n})
			n++
		}
		i = j
	}
	return out, markers
}

type runState struct {
	manifestKey string
	started     time.Time
	manifests   map[string]map[verKey]ManifestVersion // manifest key -> its entries; nil when it is absent or fails its integrity check
}

func (c *Copier) runLocked(ctx context.Context) error {
	vs, ok := c.Src.(store.VersionSource)
	if !ok {
		return &opError{ReasonSource, "", errors.New("the source cannot list versions")}
	}
	started := c.now().UTC()
	rs := &runState{manifestKey: c.Conf.DstPrefix + ManifestKey(started, c.Conf.RunID), started: started, manifests: map[string]map[verKey]ManifestVersion{}}
	listing, err := vs.ListVersions(ctx, c.Conf.SrcPrefix)
	if err != nil {
		return &opError{ReasonSource, c.Conf.SrcPrefix, fmt.Errorf("list versions: %w", err)}
	}
	vers, markers := orderVersions(listing)
	seenKey := c.Conf.DstPrefix + StateDir + "versions-seen"
	_, serr := c.Dst.Stat(ctx, seenKey)
	if serr != nil && !errors.Is(serr, store.ErrNotFound) {
		return &opError{ReasonDestination, seenKey, fmt.Errorf("stat: %w", serr)}
	}
	hadVersions := serr == nil
	if len(vers) == 0 {
		if hadVersions {
			return &opError{ReasonSourceEmpty, c.Conf.SrcPrefix, fmt.Errorf("the source has no version under the prefix (%d delete markers) and this job has copied versions from it before: it was emptied or the prefix is wrong", markers)}
		}
		c.Log.Warn("the source has no version under the prefix and this job has copied none yet: nothing to copy", "prefix", c.Conf.SrcPrefix, "delete_markers", markers)
	} else if !hadVersions {
		// From now on an empty source is a failure, not a quiet ok. Written before the first copy, so no run can have copied without it.
		if err := c.putVerified(ctx, seenKey, []byte(started.Format(time.RFC3339)+"\n")); err != nil {
			return err
		}
	}
	m := Manifest{Format: ManifestFormat, Job: c.Conf.Job, RunID: c.Conf.RunID, Started: started.Format(time.RFC3339), SourcePrefix: c.Conf.SrcPrefix, Versions: []ManifestVersion{}}
	for _, sv := range vers {
		if ctx.Err() != nil {
			c.fail(&opError{ReasonDestination, sv.Key, ctx.Err()})
			break
		}
		if c.tooMany() {
			c.Log.Error("too many failed objects, the run stops", "max", c.Conf.MaxErrors)
			break
		}
		es, err := c.copyVersion(ctx, vs, sv, rs)
		if err != nil {
			c.fail(err)
			continue
		}
		m.Versions = append(m.Versions, es...)
	}
	if len(m.Versions) == 0 {
		return nil
	}
	if err := c.writeManifest(ctx, m, rs.manifestKey); err != nil {
		return err
	}
	// The versions this manifest recovered are covered by it now: say so, so the next run does not read them again.
	for _, e := range m.Versions {
		if e.Status == StatusPresent {
			if err := c.writeCover(ctx, e.CopyKey, rs.manifestKey); err != nil {
				c.fail(err)
			}
		}
	}
	return nil
}

func (c *Copier) copyVersion(ctx context.Context, vs store.VersionSource, sv seqVersion, rs *runState) ([]ManifestVersion, error) {
	v := sv.Version
	rel := strings.TrimPrefix(v.Key, c.Conf.SrcPrefix)
	ck := CopyKey(rel, v.VersionID)
	dkey := c.Conf.DstPrefix + ck
	if len(dkey) > MaxKeyBytes {
		return nil, &opError{ReasonKey, v.Key, fmt.Errorf("the destination key of version %s would be %d bytes, S3 keys end at %d: the version cannot be copied", v.VersionID, len(dkey), MaxKeyBytes)}
	}
	if v.Size > store.MaxSinglePutBytes {
		return nil, &opError{ReasonSize, v.Key, fmt.Errorf("version %s is %d bytes, above the %d a conditional write can send in one PUT (a multipart upload cannot carry the precondition): it cannot be copied", v.VersionID, v.Size, store.MaxSinglePutBytes)}
	}
	o := store.Object{Key: v.Key, Size: v.Size, ETag: v.ETag, LastModified: v.LastModified}
	base := ManifestVersion{Key: rel, SourceVersionID: v.VersionID, CopyKey: ck, Size: v.Size,
		LastModified: v.LastModified.UTC().Format(time.RFC3339Nano), Seq: sv.seq, IsLatest: v.IsLatest}

	info, err := c.Dst.Stat(ctx, dkey)
	switch {
	case err == nil:
		if info.Size != v.Size {
			return nil, &opError{ReasonMismatch, dkey, fmt.Errorf("exists with %d bytes, the source version has %d", info.Size, v.Size)}
		}
		e, covered, err := c.covering(ctx, rs, info.User[MetaManifest], ck, verKey{rel, v.VersionID})
		if err != nil {
			return nil, err
		}
		if covered && e.SHA256 == info.User[MetaSHA256] && e.Size == v.Size {
			// Verified by the run whose valid manifest lists it. Nothing to read; only its lock state is looked at again.
			_ = c.skip(o)
			cur, err := c.currentLock(ctx, vs, v)
			if err != nil {
				return nil, err
			}
			u, err := c.lockUpdate(ctx, e, cur, rs)
			if err != nil || u == nil {
				return nil, err
			}
			return []ManifestVersion{*u}, nil
		}
		// In no valid manifest: whatever its metadata says, both sides are read before the version is listed.
		srcSHA, err := c.hashVersion(ctx, vs, v)
		if err != nil {
			return nil, err
		}
		dstSHA, err := c.hashDest(ctx, dkey, info.Size)
		if err != nil {
			return nil, err
		}
		if dstSHA != srcSHA {
			return nil, &opError{ReasonMismatch, dkey, errors.New("exists with other content than the source version (the object is left as it is, and is in no manifest)")}
		}
		cur, err := c.currentLock(ctx, vs, v)
		if err != nil {
			return nil, err
		}
		base.SHA256, base.Status = srcSHA, StatusPresent
		base.LockMode, base.RetainUntil, base.LegalHold = cur.Mode, cur.RetainUntil, cur.LegalHold
		_ = c.skip(o)
		return []ManifestVersion{base}, nil
	case errors.Is(err, store.ErrNotFound):
		cur, err := c.currentLock(ctx, vs, v)
		if err != nil {
			return nil, err
		}
		base.LockMode, base.RetainUntil, base.LegalHold = cur.Mode, cur.RetainUntil, cur.LegalHold
		sha, err := c.writeVersion(ctx, vs, v, o, dkey, rs.manifestKey, base)
		if err != nil {
			return nil, err
		}
		base.SHA256, base.Status = sha, StatusCopied
		return []ManifestVersion{base}, nil
	default:
		return nil, &opError{ReasonDestination, dkey, fmt.Errorf("stat: %w", err)}
	}
}

// covering finds the entry of a version in a valid manifest: the one the object's metadata names, or the one a _covers/ object
// names. A manifest that is missing, unreadable or fails its integrity check lists nothing.
func (c *Copier) covering(ctx context.Context, rs *runState, metaManifest, ck string, id verKey) (ManifestVersion, bool, error) {
	try := func(mkey string) (ManifestVersion, bool, error) {
		if mkey == "" {
			return ManifestVersion{}, false, nil
		}
		idx, known := rs.manifests[mkey]
		if !known {
			body, err := c.readAll(ctx, mkey)
			switch {
			case errors.Is(err, store.ErrNotFound):
			case err != nil:
				return ManifestVersion{}, false, &opError{ReasonDestination, mkey, fmt.Errorf("read manifest: %w", err)}
			default:
				if m, derr := DecodeManifest(body); derr != nil {
					c.Log.Warn("a manifest is not trusted", "key", mkey, "error", derr.Error())
				} else {
					idx = map[verKey]ManifestVersion{}
					for _, e := range m.Versions {
						if e.Status != StatusLockUpdate {
							idx[verKey{e.Key, e.SourceVersionID}] = e
						}
					}
				}
			}
			rs.manifests[mkey] = idx
		}
		e, ok := idx[id]
		return e, ok, nil
	}
	if e, ok, err := try(metaManifest); err != nil || ok {
		return e, ok, err
	}
	body, err := c.readAll(ctx, c.Conf.DstPrefix+CoversDir+ck)
	switch {
	case errors.Is(err, store.ErrNotFound):
		return ManifestVersion{}, false, nil
	case err != nil:
		return ManifestVersion{}, false, &opError{ReasonDestination, CoversDir + ck, err}
	}
	return try(strings.TrimSpace(string(body)))
}

func (c *Copier) readAll(ctx context.Context, key string) ([]byte, error) {
	if _, err := c.Dst.Stat(ctx, key); err != nil {
		return nil, err
	}
	rc, err := c.Dst.Get(ctx, key)
	if err != nil {
		return nil, err
	}
	defer rc.Close()
	return io.ReadAll(io.LimitReader(rc, 1<<30))
}

func (c *Copier) writeCover(ctx context.Context, ck, manifestKey string) error {
	key := c.Conf.DstPrefix + CoversDir + ck
	if _, err := c.Dst.Stat(ctx, key); err == nil {
		return nil // an earlier recovery recorded one; the newest valid manifest is read through the object metadata first
	} else if !errors.Is(err, store.ErrNotFound) {
		return &opError{ReasonDestination, key, fmt.Errorf("stat: %w", err)}
	}
	return c.putVerified(ctx, key, []byte(manifestKey))
}

// putVerified writes a small write-once object whose key was found free, and reads it back.
func (c *Copier) putVerified(ctx context.Context, key string, body []byte) error {
	sum := sha256.Sum256(body)
	sha := hex.EncodeToString(sum[:])
	if err := c.Dst.Put(ctx, key, bytes.NewReader(body), int64(len(body)), map[string]string{MetaSHA256: sha}); err != nil {
		return putError(key, err)
	}
	return c.verify(ctx, key, int64(len(body)), sha)
}

func (c *Copier) currentLock(ctx context.Context, vs store.VersionSource, v store.Version) (LockState, error) {
	r, err := vs.Retention(ctx, v.Key, v.VersionID)
	if err != nil {
		return LockState{}, &opError{ReasonSource, v.Key, fmt.Errorf("retention of version %s: %w", v.VersionID, err)}
	}
	st := LockState{Mode: r.Mode, LegalHold: r.LegalHold}
	if !r.Until.IsZero() {
		st.RetainUntil = r.Until.UTC().Format(time.RFC3339)
	}
	return st, nil
}

// lockUpdate compares the source's lock state of an already copied version with the last one recorded (the manifest's, then the
// numbered _locks/ states, found by HEAD one after another) and, when it differs, records the new state as the next write-once state
// and returns the manifest entry that says so.
func (c *Copier) lockUpdate(ctx context.Context, e ManifestVersion, cur LockState, rs *runState) (*ManifestVersion, error) {
	latest, last := e.lock(), 1
	for n := 2; ; n++ {
		key := c.Conf.DstPrefix + LockKey(e.CopyKey, n)
		if _, err := c.Dst.Stat(ctx, key); errors.Is(err, store.ErrNotFound) {
			break
		} else if err != nil {
			return nil, &opError{ReasonDestination, key, fmt.Errorf("stat: %w", err)}
		}
		body, err := c.readAll(ctx, key)
		if err != nil {
			return nil, &opError{ReasonDestination, key, err}
		}
		var st LockState
		if err := json.Unmarshal(body, &st); err != nil {
			return nil, &opError{ReasonMismatch, key, fmt.Errorf("not a lock state: %w", err)}
		}
		latest, last = st, n
	}
	if sameLock(cur, latest) {
		return nil, nil
	}
	cur.Seen = rs.started.Format(time.RFC3339)
	body, _ := json.Marshal(cur)
	if err := c.putVerified(ctx, c.Conf.DstPrefix+LockKey(e.CopyKey, last+1), body); err != nil {
		return nil, err
	}
	c.lockUpdates++
	e.LockMode, e.RetainUntil, e.LegalHold, e.Status = cur.Mode, cur.RetainUntil, cur.LegalHold, StatusLockUpdate
	return &e, nil
}

func (c *Copier) hashVersion(ctx context.Context, vs store.VersionSource, v store.Version) (string, error) {
	rc, err := vs.GetVersion(ctx, v.Key, v.VersionID)
	if err != nil {
		return "", &opError{ReasonSource, v.Key, err}
	}
	defer rc.Close()
	h := sha256.New()
	n, err := io.Copy(h, rc)
	if err != nil {
		return "", &opError{ReasonSource, v.Key, err}
	}
	if n != v.Size {
		return "", &opError{ReasonSource, v.Key, fmt.Errorf("version %s: read %d bytes, the listing said %d", v.VersionID, n, v.Size)}
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func (c *Copier) writeVersion(ctx context.Context, vs store.VersionSource, v store.Version, o store.Object, dkey, manifestKey string, e ManifestVersion) (string, error) {
	srcSHA, err := c.hashVersion(ctx, vs, v)
	if err != nil {
		return "", err
	}
	rc, err := vs.GetVersion(ctx, v.Key, v.VersionID)
	if err != nil {
		return "", &opError{ReasonSource, v.Key, err}
	}
	defer rc.Close()
	hr := &hashingReader{r: rc, h: sha256.New()}
	meta := map[string]string{MetaSHA256: srcSHA, MetaSrcVersion: v.VersionID, MetaManifest: manifestKey}
	if v.ETag != "" {
		meta[MetaSrcETag] = v.ETag
	}
	if err := c.Dst.Put(ctx, dkey, hr, v.Size, meta); err != nil {
		return "", putError(dkey, err)
	}
	if got := hex.EncodeToString(hr.h.Sum(nil)); got != srcSHA || hr.n != v.Size {
		// The upload was not the bytes first read: the object is written and cannot be replaced, the read-back below fails the run, and
		// every later run finds the object in no valid manifest and compares it with the source again.
		c.Log.Error("the source version changed while it was copied", "key", v.Key, "version", v.VersionID)
	}
	if err := c.verify(ctx, dkey, v.Size, srcSHA); err != nil {
		return "", err
	}
	c.copied++
	c.bytes += v.Size
	c.seen(o)
	return srcSHA, nil
}

// verify reads dkey back from the destination and compares size and SHA-256 (reason verify).
func (c *Copier) verify(ctx context.Context, dkey string, size int64, want string) error {
	info, err := c.Dst.Stat(ctx, dkey)
	if err != nil {
		return &opError{ReasonVerify, dkey, fmt.Errorf("stat after write: %w", err)}
	}
	if info.Size != size {
		return &opError{ReasonVerify, dkey, fmt.Errorf("written with %d bytes, expected %d", info.Size, size)}
	}
	got, err := c.hashDest(ctx, dkey, info.Size)
	if err != nil {
		var oe *opError
		if errors.As(err, &oe) && oe.reason == ReasonDestination {
			return &opError{ReasonVerify, dkey, oe.err}
		}
		return err
	}
	if got != want {
		return &opError{ReasonVerify, dkey, errors.New("the object read back from the destination differs from the source")}
	}
	return nil
}

// writeManifest writes the run's manifest under the same rules as an object: its key must be free, it is written once, read back
// and compared. A manifest that does not verify stays where it is (it cannot be replaced) and is not trusted by anything.
func (c *Copier) writeManifest(ctx context.Context, m Manifest, key string) error {
	body, err := EncodeManifest(m)
	if err != nil {
		return &opError{ReasonDestination, key, err}
	}
	if _, err := c.Dst.Stat(ctx, key); err == nil {
		return &opError{ReasonDestination, key, errors.New("the manifest of this run exists already; it is not replaced")}
	} else if !errors.Is(err, store.ErrNotFound) {
		return &opError{ReasonDestination, key, fmt.Errorf("stat: %w", err)}
	}
	return c.putVerified(ctx, key, body)
}

// putError names a refused write. A 412 means the key appeared after the HEAD (another run, a manual Job): the object is untouched, and
// the next run reads it back and compares it with the source like any object it finds.
func putError(key string, err error) error {
	if errors.Is(err, store.ErrExists) {
		return &opError{ReasonDestination, key, fmt.Errorf("the store refused the write: the key exists already (it appeared after the check; it is left as it is and the next run compares it): %w", err)}
	}
	return &opError{ReasonDestination, key, fmt.Errorf("put: %w", err)}
}
