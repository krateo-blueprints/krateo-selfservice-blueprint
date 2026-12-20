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
	"net/url"
	"sort"
	"strings"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/store"
)

// Layout locked-versions: a versioned, Object Lock source whose every VERSION is copied to a write-once destination.
//
//   - Each version is copied once, to a key that encodes the version (CopyKey), so two versions of one key never collide and a re-run
//     finds each by a HEAD: the destination is still never listed.
//   - Each write is verified like every other layout (SHA-256 of the bytes read back).
//   - Each run that wrote something writes ONE manifest, itself write-once, that says for every version: key, source version id,
//     sha256, size, source lock mode and retain-until. A version that is at the destination but in no manifest (the run that wrote it
//     died before its manifest) is put in the next run's manifest, so `restore` never misses one.
//   - Delete markers are not copied: the copy holds content, and a restore makes every version present.
const (
	// LayoutLockedVersions is the value of LAYOUT / the chart's `layout`.
	LayoutLockedVersions Layout = "locked-versions"

	// ManifestFormat is the "format" of every manifest; restore refuses anything else.
	ManifestFormat = "krateo.backup.manifest/v1"

	// ObjectsDir and ManifestsDir are the two directories of the destination prefix. Nothing else is written.
	ObjectsDir   = "objects/"
	ManifestsDir = "_manifests/"

	// Extra user metadata of a version copy. Like MetaSHA256 they are written with the object, never the authority for content.
	MetaSrcVersion  = "krateo-copy-src-version"
	MetaManifest    = "krateo-copy-manifest"
	MetaLockMode    = "krateo-copy-lock-mode"
	MetaRetainUntil = "krateo-copy-retain-until"
	MetaLegalHold   = "krateo-copy-legal-hold"
)

// CopyKey is the destination key of one source version, relative to the destination prefix: objects/<source key relative to the source
// prefix>/<version id, path-escaped>. The version id is the last path segment and never contains "/", so the pair (key, version) is
// recovered from the key unambiguously and no two versions share a key.
func CopyKey(relKey, versionID string) string {
	return ObjectsDir + relKey + "/" + url.PathEscape(versionID)
}

// ParseCopyKey is the inverse of CopyKey.
func ParseCopyKey(copyKey string) (relKey, versionID string, ok bool) {
	rest, found := strings.CutPrefix(copyKey, ObjectsDir)
	if !found {
		return "", "", false
	}
	i := strings.LastIndex(rest, "/")
	if i <= 0 || i == len(rest)-1 {
		return "", "", false
	}
	v, err := url.PathUnescape(rest[i+1:])
	if err != nil {
		return "", "", false
	}
	return rest[:i], v, true
}

// Manifest is the JSON document of one run.
type Manifest struct {
	Format   string            `json:"format"`
	Job      string            `json:"job"`
	RunID    string            `json:"run_id"`
	Started  string            `json:"started"`
	Versions []ManifestVersion `json:"versions"`
}

// ManifestVersion is one copied version. Key is relative to the source prefix, CopyKey to the destination prefix.
type ManifestVersion struct {
	Key             string `json:"key"`
	SourceVersionID string `json:"source_version_id"`
	CopyKey         string `json:"copy_key"`
	SHA256          string `json:"sha256"`
	Size            int64  `json:"size"`
	LastModified    string `json:"last_modified"`
	LockMode        string `json:"lock_mode"`    // COMPLIANCE, GOVERNANCE or "" (none)
	RetainUntil     string `json:"retain_until"` // RFC 3339 UTC, "" when there is no lock
	LegalHold       string `json:"legal_hold"`   // ON, OFF or "" (none set): recorded, not re-applied by restore
	Status          string `json:"status"`       // "copied" by this run, "present": at the destination already, in no earlier manifest
}

// ManifestKey is the destination key (relative to the prefix) of the manifest of a run started at t.
func ManifestKey(t time.Time, runID string) string {
	return ManifestsDir + t.UTC().Format("20060102T150405Z") + "-" + url.PathEscape(runID) + ".json"
}

func (c *Copier) now() time.Time {
	if c.Now != nil {
		return c.Now()
	}
	return time.Now()
}

func (c *Copier) runLocked(ctx context.Context) error {
	vs, ok := c.Src.(store.VersionSource)
	if !ok {
		return &opError{ReasonSource, "", errors.New("the source cannot list versions")}
	}
	started := c.now().UTC()
	manifestKey := c.Conf.DstPrefix + ManifestKey(started, c.Conf.RunID)
	vers, err := vs.ListVersions(ctx, c.Conf.SrcPrefix)
	if err != nil {
		return &opError{ReasonSource, c.Conf.SrcPrefix, fmt.Errorf("list versions: %w", err)}
	}
	sort.SliceStable(vers, func(i, j int) bool {
		if vers[i].Key != vers[j].Key {
			return vers[i].Key < vers[j].Key
		}
		if !vers[i].LastModified.Equal(vers[j].LastModified) {
			return vers[i].LastModified.Before(vers[j].LastModified)
		}
		return vers[i].VersionID < vers[j].VersionID
	})
	m := Manifest{Format: ManifestFormat, Job: c.Conf.Job, RunID: c.Conf.RunID, Started: started.Format(time.RFC3339), Versions: []ManifestVersion{}}
	manifested := map[string]bool{} // manifest key -> exists at the destination (a HEAD each, cached)
	for _, v := range vers {
		if ctx.Err() != nil {
			c.fail(&opError{ReasonDestination, v.Key, ctx.Err()})
			break
		}
		if c.tooMany() {
			c.Log.Error("too many failed objects, the run stops", "max", c.Conf.MaxErrors)
			break
		}
		if v.DeleteMarker {
			c.Log.Info("delete marker not copied", "key", v.Key, "version", v.VersionID)
			continue
		}
		mv, err := c.copyVersion(ctx, vs, v, manifestKey, manifested)
		if err != nil {
			c.fail(err)
			continue
		}
		if mv != nil {
			m.Versions = append(m.Versions, *mv)
		}
	}
	if len(m.Versions) == 0 {
		return nil
	}
	return c.writeManifest(ctx, m, manifestKey)
}

// copyVersion makes one version exist at the destination. It returns its manifest entry when this run must list it (copied now, or
// present but in no manifest), nil when it is present and an earlier manifest lists it.
func (c *Copier) copyVersion(ctx context.Context, vs store.VersionSource, v store.Version, manifestKey string, manifested map[string]bool) (*ManifestVersion, error) {
	rel := strings.TrimPrefix(v.Key, c.Conf.SrcPrefix)
	ck := CopyKey(rel, v.VersionID)
	dkey := c.Conf.DstPrefix + ck
	o := store.Object{Key: v.Key, Size: v.Size, ETag: v.ETag, LastModified: v.LastModified}
	mv := &ManifestVersion{Key: rel, SourceVersionID: v.VersionID, CopyKey: ck, Size: v.Size, LastModified: v.LastModified.UTC().Format(time.RFC3339)}

	info, err := c.Dst.Stat(ctx, dkey)
	switch {
	case err == nil:
		sha, err := c.existingVersion(ctx, vs, v, dkey, info)
		if err != nil {
			return nil, err
		}
		mv.SHA256, mv.Status = sha, "present"
		listed := info.User[MetaManifest]
		if listed != "" && listed != manifestKey {
			ok, known := manifested[listed]
			if !known {
				if _, err := c.Dst.Stat(ctx, listed); err == nil {
					ok = true
				} else if !errors.Is(err, store.ErrNotFound) {
					return nil, &opError{ReasonDestination, listed, fmt.Errorf("stat: %w", err)}
				}
				manifested[listed] = ok
			}
			if ok {
				_ = c.skip(o)
				return nil, nil
			}
		}
		// In no manifest: say what lock the copy was made under (its own metadata), or read it from the source.
		if mode, until := info.User[MetaLockMode], info.User[MetaRetainUntil]; mode != "" || until != "" {
			mv.LockMode, mv.RetainUntil, mv.LegalHold = mode, until, info.User[MetaLegalHold]
		} else if err := c.fillRetention(ctx, vs, v, mv); err != nil {
			return nil, err
		}
		_ = c.skip(o)
		return mv, nil
	case errors.Is(err, store.ErrNotFound):
		if err := c.fillRetention(ctx, vs, v, mv); err != nil {
			return nil, err
		}
		sha, err := c.writeVersion(ctx, vs, v, o, dkey, manifestKey, mv)
		if err != nil {
			return nil, err
		}
		mv.SHA256, mv.Status = sha, "copied"
		return mv, nil
	default:
		return nil, &opError{ReasonDestination, dkey, fmt.Errorf("stat: %w", err)}
	}
}

func (c *Copier) fillRetention(ctx context.Context, vs store.VersionSource, v store.Version, mv *ManifestVersion) error {
	r, err := vs.Retention(ctx, v.Key, v.VersionID)
	if err != nil {
		return &opError{ReasonSource, v.Key, fmt.Errorf("retention of version %s: %w", v.VersionID, err)}
	}
	mv.LockMode, mv.LegalHold = r.Mode, r.LegalHold
	if !r.Until.IsZero() {
		mv.RetainUntil = r.Until.UTC().Format(time.RFC3339)
	}
	return nil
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

// existingVersion is `existing` for a version: same size and same SHA-256, or a mismatch. It returns the SHA-256.
func (c *Copier) existingVersion(ctx context.Context, vs store.VersionSource, v store.Version, dkey string, info store.Info) (string, error) {
	if info.Size != v.Size {
		return "", &opError{ReasonMismatch, dkey, fmt.Errorf("exists with %d bytes, the source version has %d", info.Size, v.Size)}
	}
	if info.User[MetaSHA256] != "" && v.ETag != "" && info.User[MetaSrcETag] == v.ETag && info.User[MetaSrcVersion] == v.VersionID {
		return info.User[MetaSHA256], nil
	}
	srcSHA, err := c.hashVersion(ctx, vs, v)
	if err != nil {
		return "", err
	}
	dstSHA := info.User[MetaSHA256]
	if dstSHA == "" {
		if dstSHA, err = c.hashDest(ctx, dkey, info.Size); err != nil {
			return "", err
		}
	}
	if dstSHA != srcSHA {
		return "", &opError{ReasonMismatch, dkey, errors.New("exists with other content than the source version (the object is left as it is)")}
	}
	return srcSHA, nil
}

func (c *Copier) writeVersion(ctx context.Context, vs store.VersionSource, v store.Version, o store.Object, dkey, manifestKey string, mv *ManifestVersion) (string, error) {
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
	if mv.LockMode != "" {
		meta[MetaLockMode] = mv.LockMode
	}
	if mv.LegalHold != "" {
		meta[MetaLegalHold] = mv.LegalHold
	}
	if mv.RetainUntil != "" {
		meta[MetaRetainUntil] = mv.RetainUntil
	}
	if err := c.Dst.Put(ctx, dkey, hr, v.Size, meta); err != nil {
		return "", &opError{ReasonDestination, dkey, fmt.Errorf("put: %w", err)}
	}
	if got := hex.EncodeToString(hr.h.Sum(nil)); got != srcSHA || hr.n != v.Size {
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
// and compared.
func (c *Copier) writeManifest(ctx context.Context, m Manifest, key string) error {
	body, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return &opError{ReasonDestination, key, err}
	}
	if _, err := c.Dst.Stat(ctx, key); err == nil {
		return &opError{ReasonDestination, key, errors.New("the manifest of this run exists already; it is not replaced")}
	} else if !errors.Is(err, store.ErrNotFound) {
		return &opError{ReasonDestination, key, fmt.Errorf("stat: %w", err)}
	}
	sum := sha256.Sum256(body)
	sha := hex.EncodeToString(sum[:])
	if err := c.Dst.Put(ctx, key, bytes.NewReader(body), int64(len(body)), map[string]string{MetaSHA256: sha}); err != nil {
		return &opError{ReasonDestination, key, fmt.Errorf("put manifest: %w", err)}
	}
	return c.verify(ctx, key, int64(len(body)), sha)
}
