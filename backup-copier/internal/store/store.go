// Package store is the copier's view of an S3-compatible bucket. The two ends are two different interfaces on purpose: Source can
// list, Destination cannot. The destination credential of a write-once copy cannot list the bucket (listing is bucket-level and its
// IAM is conditioned on a prefix), so the code that talks to it has no way to ask for a listing: existence is a per-object Stat.
package store

import (
	"context"
	"errors"
	"io"
	"time"
)

// ErrNotFound is what Stat returns for a key that does not exist (404 / NoSuchKey). Any other failure, a 403 included, is an
// error: a copier that took "forbidden" for "absent" would write where it must not.
var ErrNotFound = errors.New("object not found")

// ErrExists is what Put returns when the store refused the write because the key exists (412 Precondition Failed on a conditional
// write). The object is untouched; a later run compares it with the source.
var ErrExists = errors.New("object already exists (precondition failed)")

// The create-only precondition a destination is asked to enforce on every write (Endpoint.ConditionalWrite).
const (
	// CondIfNoneMatch sends `If-None-Match: *` (the S3 conditional write; 412 when the key exists).
	CondIfNoneMatch = "ifNoneMatch"
	// CondGCSGeneration sends `x-goog-if-generation-match: 0` (Google Cloud Storage's create-only precondition; 412 when a live object
	// exists), signed with the request. GCS does not use If-None-Match on a PUT.
	CondGCSGeneration = "gcsGeneration"
)

// MaxSinglePutBytes is the largest object a gcsGeneration write accepts: the GCS XML API takes no precondition on a multipart upload, so
// its conditional write is one PUT (S3 itself limits a single PUT to 5 GiB). In ifNoneMatch mode a larger object is a multipart upload
// whose CompleteMultipartUpload carries the header, and there is no limit but the store's.
const MaxSinglePutBytes int64 = 5 << 30

// PutLimiter is implemented by a Destination that cannot write an object above some size (MaxPutBytes <= 0: no limit).
type PutLimiter interface{ MaxPutBytes() int64 }

// OldestFirst orders the versions of ONE key oldest first, using only the store's own statement of which is the newest: exactly one
// version is flagged IsLatest and it is the first or the last of the listing. ok is false when that is not so (a store that does not
// set IsLatest): the order is then unknown and nothing is assumed. Timestamps are never compared.
func OldestFirst(g []Version) (out []Version, ok bool) {
	n := 0
	for _, v := range g {
		if v.IsLatest {
			n++
		}
	}
	if len(g) == 0 || n != 1 {
		return nil, false
	}
	out = append([]Version(nil), g...)
	switch {
	case out[len(out)-1].IsLatest:
		return out, true
	case out[0].IsLatest:
		for a, b := 0, len(out)-1; a < b; a, b = a+1, b-1 {
			out[a], out[b] = out[b], out[a]
		}
		return out, true
	}
	return nil, false
}

// Object is one entry of a source listing.
type Object struct {
	Key          string
	Size         int64
	ETag         string // as the store reports it, quotes removed; an MD5 only for a single-part upload
	LastModified time.Time
}

// Info is the answer of a per-object HEAD at the destination.
type Info struct {
	Size         int64
	ETag         string
	LastModified time.Time
	User         map[string]string // user metadata, keys lower-cased, without the x-amz-meta- prefix
}

// Source is the bucket that is copied from.
type Source interface {
	// List returns every object whose key starts with prefix, recursively, in key order.
	List(ctx context.Context, prefix string) ([]Object, error)
	Get(ctx context.Context, key string) (io.ReadCloser, error)
}

// Destination is the write-once bucket. There is no List and no Delete in this interface, and none must be added.
type Destination interface {
	Stat(ctx context.Context, key string) (Info, error)
	Get(ctx context.Context, key string) (io.ReadCloser, error)
	// Put writes a new object of exactly size bytes. The caller has already established, with Stat, that the key is free.
	Put(ctx context.Context, key string, r io.Reader, size int64, userMeta map[string]string) error
}

// Version is one version of one source object (layout locked-versions). A delete marker has no content: it is listed so the copier
// can say it skipped it, never read.
type Version struct {
	Key          string
	VersionID    string // "null" for an object written before versioning was enabled
	Size         int64
	ETag         string
	LastModified time.Time
	IsLatest     bool
	DeleteMarker bool
}

// Retention is the Object Lock retention of one version: Mode is COMPLIANCE or GOVERNANCE, "" for none.
type Retention struct {
	Mode      string
	Until     time.Time
	LegalHold string // "ON", "OFF" or "" (not set / not readable on this store)
}

// VersionSource is a Source that can also list and read every version of every object, and say how each is retained. Like Source it
// has no write: the copier reaches the source only through it.
type VersionSource interface {
	// ListVersions calls fn with every version (delete markers included) of every object whose key starts with prefix, in the store's
	// listing order, page after page: the versions of one key are consecutive, and nothing but the current page is held in memory.
	ListVersions(ctx context.Context, prefix string, fn func(Version) error) error
	GetVersion(ctx context.Context, key, versionID string) (io.ReadCloser, error)
	Retention(ctx context.Context, key, versionID string) (Retention, error)
}

// Target is the fresh, Object Lock enabled bucket a `restore` writes into. It is not a Destination: it is written once by a person
// who asked for it, and a restore checks it is empty first.
type Target interface {
	// LockEnabled reports whether the bucket was created with Object Lock (and so versioning).
	LockEnabled(ctx context.Context) (bool, error)
	// HasVersions reports whether the bucket holds any object, version or delete marker.
	HasVersions(ctx context.Context) (bool, error)
	// PutLocked writes a new version of key, retained as ret says (no lock headers when ret.Mode is ""), and returns its version id.
	PutLocked(ctx context.Context, key string, r io.Reader, size int64, ret Retention) (string, error)
	GetVersion(ctx context.Context, key, versionID string) (io.ReadCloser, error)
	// ListVersions and Retention let a restore into a target that already holds part of the copy recognise what is there.
	ListVersions(ctx context.Context, prefix string, fn func(Version) error) error
	Retention(ctx context.Context, key, versionID string) (Retention, error)
}
