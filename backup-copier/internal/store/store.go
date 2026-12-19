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
