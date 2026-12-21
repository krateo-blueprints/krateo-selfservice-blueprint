package copier

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"strings"
	"time"
)

const (
	// ManifestFormat is the "format" of every manifest; restore refuses anything else.
	ManifestFormat = "krateo.backup.manifest/v1"

	// The directories of the destination prefix. Nothing else is ever written.
	ObjectsDir      = "objects/"       // one object per source version
	PrefixObjectDir = "prefix-object/" // the version of the source key that equals the source prefix itself (an empty relative key)
	ManifestsDir    = "_manifests/"    // one write-once manifest per run that had something to say
	LocksDir        = "_locks/"        // later lock states of a copied version, numbered from 2 (state 1 is the manifest's)
	StateDir        = "_state/"        // one marker: this job has seen versions at its source
	CoversDir       = "_covers/"       // for a version recovered after its own manifest failed: the manifest that lists it now
	MaxKeyBytes     = 1024             // the longest object key S3 accepts

	// User metadata of a version copy. Never the authority for content: a version counts as copied only when a manifest that passes
	// its integrity check lists it with the digest, and the destination was read back when that manifest was written.
	MetaSrcVersion = "krateo-copy-src-version"
	MetaManifest   = "krateo-copy-manifest"

	StatusCopied     = "copied"      // written and verified by this run
	StatusPresent    = "present"     // at the destination already, in no valid manifest: read back and verified by this run
	StatusLockUpdate = "lock-update" // already copied; its lock state at the source differs from the last recorded one
)

// Manifest is the JSON document of one run. Integrity is the SHA-256 of the document written with Integrity empty: a manifest that
// was cut short or altered fails it, and is not trusted by the copier or the restore.
type Manifest struct {
	Format       string            `json:"format"`
	Job          string            `json:"job"`
	RunID        string            `json:"run_id"`
	Started      string            `json:"started"`
	SourcePrefix string            `json:"source_prefix"`
	Versions     []ManifestVersion `json:"versions"`
	// Peers are versions of the keys this manifest lists that EARLIER manifests recorded (they are not repeated in Versions): their
	// order keys and times. A version copied late is placed among every recorded version of its key, including the ones that have
	// expired at the source since, and this is where it finds them: the destination cannot be listed.
	Peers     []ManifestPeer `json:"peers,omitempty"`
	Integrity string         `json:"integrity"`
}

// ManifestPeer is a version recorded by an earlier manifest.
type ManifestPeer struct {
	Key             string `json:"key"`
	SourceVersionID string `json:"source_version_id"`
	Order           string `json:"order"`
	LastModified    string `json:"last_modified"`
}

// ManifestVersion is one version. Key is relative to the source prefix ("" for the key that equals it), CopyKey to the destination
// prefix. Order is the version's order key among the versions of its key (see order.go): assigned once, when the version is first
// recorded, and never changed; a restore sorts by it alone. LockN and LockSHA say which numbered _locks/ state a lock-update entry
// records and the SHA-256 of that state's body: a state is trusted only when a valid manifest lists it so.
type ManifestVersion struct {
	Key             string `json:"key"`
	SourceVersionID string `json:"source_version_id"`
	CopyKey         string `json:"copy_key"`
	SHA256          string `json:"sha256"`
	Size            int64  `json:"size"`
	LastModified    string `json:"last_modified"` // RFC 3339 with nanoseconds, informational
	Order           string `json:"order"`
	IsLatest        bool   `json:"is_latest"`
	LockMode        string `json:"lock_mode"`    // COMPLIANCE, GOVERNANCE or "" (none)
	RetainUntil     string `json:"retain_until"` // RFC 3339 UTC, "" when there is no retention
	LegalHold       string `json:"legal_hold"`   // ON, OFF or "" (none set)
	Status          string `json:"status"`
	LockN           int    `json:"lock_n,omitempty"`      // lock-update only: the number of the _locks/ state (state 1 is the entry's own)
	LockSHA         string `json:"lock_sha256,omitempty"` // lock-update only
}

// LockState is the lock of one version as the source reported it. It is the body of a _locks/ object.
type LockState struct {
	Mode        string `json:"lock_mode"`
	RetainUntil string `json:"retain_until"`
	LegalHold   string `json:"legal_hold"`
	Seen        string `json:"seen"` // the run start that recorded it
}

func (m ManifestVersion) lock() LockState {
	return LockState{Mode: m.LockMode, RetainUntil: m.RetainUntil, LegalHold: m.LegalHold}
}

func sameLock(a, b LockState) bool {
	return a.Mode == b.Mode && a.RetainUntil == b.RetainUntil && a.LegalHold == b.LegalHold
}

// EncodeManifest returns the bytes of m with its Integrity set.
func EncodeManifest(m Manifest) ([]byte, error) {
	m.Integrity = ""
	plain, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return nil, err
	}
	sum := sha256.Sum256(plain)
	m.Integrity = "sha256:" + hex.EncodeToString(sum[:])
	return json.MarshalIndent(m, "", "  ")
}

// DecodeManifest parses a manifest and checks its format and integrity.
func DecodeManifest(b []byte) (Manifest, error) {
	var m Manifest
	if err := json.Unmarshal(b, &m); err != nil {
		return Manifest{}, err
	}
	if m.Format != ManifestFormat {
		return Manifest{}, fmt.Errorf("format %q, expected %q", m.Format, ManifestFormat)
	}
	want := m.Integrity
	re, err := EncodeManifest(m)
	if err != nil {
		return Manifest{}, err
	}
	var back Manifest
	_ = json.Unmarshal(re, &back)
	if want == "" || back.Integrity != want {
		return Manifest{}, errors.New("integrity check failed: the manifest is not the document that was written")
	}
	return m, nil
}

// CopyKey is the destination key of one source version, relative to the destination prefix: objects/<source key relative to the source
// prefix>/<version id, path-escaped>. The version id is the last path segment and never contains "/", so the pair (key, version) is
// recovered from the key unambiguously and no two versions share a key. The source key that equals the source prefix has an empty
// relative key; it is kept apart as prefix-object/<version id> (no real key can start with "objects/" and be that).
func CopyKey(relKey, versionID string) string {
	if relKey == "" {
		return PrefixObjectDir + url.PathEscape(versionID)
	}
	return ObjectsDir + relKey + "/" + url.PathEscape(versionID)
}

// ParseCopyKey is the inverse of CopyKey.
func ParseCopyKey(copyKey string) (relKey, versionID string, ok bool) {
	if rest, found := strings.CutPrefix(copyKey, PrefixObjectDir); found {
		v, err := url.PathUnescape(rest)
		if err != nil || rest == "" || strings.Contains(rest, "/") {
			return "", "", false
		}
		return "", v, true
	}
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

// LockKey is the destination key (relative) of lock state n (n >= 2) of the version stored at copyKey.
func LockKey(copyKey string, n int) string { return fmt.Sprintf("%s%s/%06d", LocksDir, copyKey, n) }

// ParseLockKey is the inverse of LockKey.
func ParseLockKey(k string) (copyKey string, n int, ok bool) {
	rest, found := strings.CutPrefix(k, LocksDir)
	if !found {
		return "", 0, false
	}
	i := strings.LastIndex(rest, "/")
	if i <= 0 {
		return "", 0, false
	}
	if _, err := fmt.Sscanf(rest[i+1:], "%d", &n); err != nil || n < 2 {
		return "", 0, false
	}
	return rest[:i], n, true
}

// ManifestPartKey is the key of part n (n >= 1) of a run's manifest: part 1 is the run's ManifestKey, later parts sort after it
// ("json" < "p002" at the position after the dot).
func ManifestPartKey(t time.Time, runID string, n int) string {
	if n <= 1 {
		return ManifestKey(t, runID)
	}
	return strings.TrimSuffix(ManifestKey(t, runID), ".json") + fmt.Sprintf(".p%03d.json", n)
}

// ManifestKey is the destination key (relative to the prefix) of the manifest of a run started at t.
func ManifestKey(t time.Time, runID string) string {
	return ManifestsDir + t.UTC().Format("20060102T150405Z") + "-" + url.PathEscape(runID) + ".json"
}
