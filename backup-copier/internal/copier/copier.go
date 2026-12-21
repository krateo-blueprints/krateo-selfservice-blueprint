// Package copier keeps a write-once destination bucket a faithful copy of a source bucket.
//
// The rules, each one tested:
//   - an object is never overwritten and never deleted at the destination (the Destination interface has no Delete, and Put is only
//     reached after Stat said the key is free);
//   - an object that exists with the same size and the same content is skipped; one that exists with other content fails the run
//     (reason mismatch);
//   - every object written is read back from the destination and its SHA-256 compared with the source's (reason verify);
//   - the destination is never listed: existence is a per-object Stat.
package copier

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"strings"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/store"
)

// Reason is the closed set of failure reasons of the result line.
type Reason string

const (
	ReasonNone        Reason = "none"
	ReasonSource      Reason = "source"
	ReasonDestination Reason = "destination"
	ReasonMismatch    Reason = "mismatch"
	ReasonVerify      Reason = "verify"
	ReasonOrder       Reason = "order"        // locked-versions: the store does not say which version of a key is the newest
	ReasonSize        Reason = "size"         // a version above the single-PUT limit of a conditional write: it cannot be copied
	ReasonSourceEmpty Reason = "source-empty" // the source has no version now, and had some before: it vanished
	ReasonKey         Reason = "key"          // a version whose destination key would exceed the S3 limit: it cannot be copied
	ReasonConcurrent  Reason = "concurrent"   // locked-versions: another run of this job holds the lease: this run writes nothing
	ReasonLease       Reason = "lease"        // locked-versions: the lease could not be acquired or kept for a reason other than a holder
	ReasonIndex       Reason = "index"        // locked-versions: the index of a key is damaged or could not be written: nothing of that key is copied
)

// The user metadata the copier writes with every object. They are an optimisation, never the authority: an object without them is
// compared by reading it.
const (
	MetaSHA256  = "krateo-copy-sha256"
	MetaSrcETag = "krateo-copy-src-etag"
)

// Layout names how a source prefix is read.
type Layout string

const (
	LayoutBarman Layout = "barman"
	LayoutPlain  Layout = "plain"
	// LayoutLockedVersions is declared in locked.go.
)

// Config is one job's run.
type Config struct {
	Job       string
	RunID     string
	Layout    Layout
	SrcPrefix string // "" or "a/b/": the part of the source key that is not copied
	DstPrefix string // "" or "x/y/": prepended to every destination key
	MaxErrors int    // the run stops after this many failed objects (0: 10)
	// locked-versions checkpoints: the run's manifest is written in parts, after this many entries (0: 500) or this long since the last
	// part (0: one minute), so a run that is stopped (SIGTERM, the deadline) loses at most the part in progress.
	CheckpointEntries  int
	CheckpointInterval time.Duration
	LeaseName          string // locked-versions: the Lease that serialises the runs of this job (see Locker)
}

// Result is the one JSON line of a run. Field order is the line's key order (the Alerts match the start of the line).
type Result struct {
	Event   string `json:"event"`
	Job     string `json:"job"`
	Result  string `json:"result"`
	Reason  Reason `json:"reason"`
	Copied  int    `json:"copied"`
	Skipped int    `json:"skipped"`
	Bytes   int64  `json:"bytes"`
	Newest  string `json:"newest"`
	RunID   string `json:"run_id"`
	// LockUpdates is the number of already copied versions whose lock state at the source changed and was recorded (locked-versions).
	LockUpdates int `json:"lock_updates,omitempty"`
	// Unrecorded is the number of versions written to the destination that no valid manifest lists because the final manifest part could
	// not be written (locked-versions). The run is failed; the next run records those the source still lists.
	Unrecorded int `json:"unrecorded,omitempty"`
}

// Event is the value of Result.Event.
const Event = "krateo.backup.copy"

type opError struct {
	reason Reason
	key    string
	err    error
}

func (e *opError) Error() string { return fmt.Sprintf("%s: %s: %v", e.reason, e.key, e.err) }
func (e *opError) Unwrap() error { return e.err }

// Locker takes the lease of a job. Acquire returns *HeldError when another holder has it and it has not expired.
type Locker interface {
	Acquire(ctx context.Context, name, holder string) (Lock, error)
}

// Lock is a lease held. Lost is closed when the lease can no longer be kept (another holder took it, or renewals kept failing).
type Lock interface {
	Lost() <-chan struct{}
	Release(ctx context.Context) error
}

// HeldError says another run holds the lease.
type HeldError struct{ Name, Holder string }

func (e *HeldError) Error() string {
	return fmt.Sprintf("the lease %q is held by %q", e.Name, e.Holder)
}

// Copier runs one job.
type Copier struct {
	Src  store.Source
	Dst  store.Destination
	Log  *slog.Logger
	Conf Config
	Now  func() time.Time // the clock of the manifest name; nil: time.Now
	// Locker makes two runs of one job against one destination impossible (locked-versions): the run holds the job's lease while it runs.
	// nil: no coordination (a run embedded in a test).
	Locker Locker

	copied, skipped int
	lockUpdates     int
	unrecorded      int
	bytes           int64
	newest          time.Time
	firstReason     Reason
	newestFilter    func(key string) bool // when set, only these source keys count for `newest`
	failures        int
}

func normPrefix(p string) string {
	p = strings.Trim(p, "/")
	if p == "" {
		return ""
	}
	return p + "/"
}

// Run copies and returns the result line's content. It returns an error only when the run could not start at all; every other
// failure is in Result.
func (c *Copier) Run(ctx context.Context) Result {
	c.Conf.SrcPrefix = normPrefix(c.Conf.SrcPrefix)
	c.Conf.DstPrefix = normPrefix(c.Conf.DstPrefix)
	if c.Conf.MaxErrors <= 0 {
		c.Conf.MaxErrors = 10
	}
	var err error
	switch c.Conf.Layout {
	case LayoutBarman:
		err = c.runBarman(ctx)
	case LayoutPlain:
		err = c.runPlain(ctx)
	case LayoutLockedVersions:
		err = c.runLocked(ctx)
	default:
		err = &opError{ReasonSource, "", fmt.Errorf("unknown layout %q", c.Conf.Layout)}
	}
	if err != nil {
		c.fail(err)
	}
	return c.result()
}

func (c *Copier) result() Result {
	r := Result{Event: Event, Job: c.Conf.Job, Result: "ok", Reason: ReasonNone, Copied: c.copied, Skipped: c.skipped, Bytes: c.bytes, RunID: c.Conf.RunID, LockUpdates: c.lockUpdates, Unrecorded: c.unrecorded}
	if c.firstReason != "" {
		r.Result, r.Reason = "failed", c.firstReason
	}
	if !c.newest.IsZero() {
		r.Newest = c.newest.UTC().Format(time.RFC3339)
	}
	return r
}

func (c *Copier) fail(err error) {
	c.failures++
	reason := ReasonDestination
	var oe *opError
	if errors.As(err, &oe) {
		reason = oe.reason
	}
	if c.firstReason == "" {
		c.firstReason = reason
	}
	c.Log.Error("object failed", "reason", string(reason), "error", err.Error())
}

func (c *Copier) tooMany() bool { return c.failures >= c.Conf.MaxErrors }

func (c *Copier) dstKey(srcKey string) string {
	return c.Conf.DstPrefix + strings.TrimPrefix(srcKey, c.Conf.SrcPrefix)
}

func (c *Copier) seen(o store.Object) {
	if c.newestFilter != nil && !c.newestFilter(o.Key) {
		return
	}
	if o.LastModified.After(c.newest) {
		c.newest = o.LastModified
	}
}

func (c *Copier) listSource(ctx context.Context, rel string) ([]store.Object, error) {
	objs, err := c.Src.List(ctx, c.Conf.SrcPrefix+rel)
	if err != nil {
		return nil, &opError{ReasonSource, c.Conf.SrcPrefix + rel, fmt.Errorf("list: %w", err)}
	}
	return objs, nil
}

func (c *Copier) runPlain(ctx context.Context) error {
	objs, err := c.listSource(ctx, "")
	if err != nil {
		return err
	}
	c.copyAll(ctx, objs)
	return nil
}

// copyAll copies each object; it reports whether every one is now at the destination with the right content.
func (c *Copier) copyAll(ctx context.Context, objs []store.Object) bool {
	ok := true
	for _, o := range objs {
		if ctx.Err() != nil {
			c.fail(&opError{ReasonDestination, o.Key, ctx.Err()})
			return false
		}
		if c.tooMany() {
			c.Log.Error("too many failed objects, the run stops", "max", c.Conf.MaxErrors)
			return false
		}
		if err := c.copyOne(ctx, o, nil); err != nil {
			c.fail(err)
			ok = false
		}
	}
	return ok
}

// hashSource reads a source object end to end and returns its SHA-256.
func (c *Copier) hashSource(ctx context.Context, o store.Object) (string, error) {
	rc, err := c.Src.Get(ctx, o.Key)
	if err != nil {
		return "", &opError{ReasonSource, o.Key, err}
	}
	defer rc.Close()
	h := sha256.New()
	n, err := io.Copy(h, rc)
	if err != nil {
		return "", &opError{ReasonSource, o.Key, err}
	}
	if n != o.Size {
		return "", &opError{ReasonSource, o.Key, fmt.Errorf("read %d bytes, the listing said %d: the source changed", n, o.Size)}
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func (c *Copier) hashDest(ctx context.Context, key string, size int64) (string, error) {
	rc, err := c.Dst.Get(ctx, key)
	if err != nil {
		return "", &opError{ReasonDestination, key, err}
	}
	defer rc.Close()
	h := sha256.New()
	n, err := io.Copy(h, rc)
	if err != nil {
		return "", &opError{ReasonDestination, key, err}
	}
	if n != size {
		return "", &opError{ReasonVerify, key, fmt.Errorf("read back %d bytes, expected %d", n, size)}
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// hashingReader hashes what flows through it, so the second read of the source (the upload) is checked against the first.
type hashingReader struct {
	r io.Reader
	h interface {
		io.Writer
		Sum([]byte) []byte
	}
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

// copyOne makes one object exist at the destination with the source's content, or says why it cannot. wantSHA, when not nil, is the
// SHA-256 the caller already knows the source object must have (backup.info, read earlier to decide the backup is DONE).
func (c *Copier) copyOne(ctx context.Context, o store.Object, wantSHA *string) error {
	key := c.dstKey(o.Key)
	info, err := c.Dst.Stat(ctx, key)
	switch {
	case err == nil:
		return c.existing(ctx, o, key, info, wantSHA)
	case errors.Is(err, store.ErrNotFound):
		return c.write(ctx, o, key, wantSHA)
	default:
		return &opError{ReasonDestination, key, fmt.Errorf("stat: %w", err)}
	}
}

// existing decides between "already there" and "there with other content". The object is never touched.
func (c *Copier) existing(ctx context.Context, o store.Object, key string, info store.Info, wantSHA *string) error {
	if info.Size != o.Size {
		return &opError{ReasonMismatch, key, fmt.Errorf("exists with %d bytes, the source has %d", info.Size, o.Size)}
	}
	// Fast path: the copier itself wrote this object from this very source object (same ETag), nothing to read.
	if wantSHA == nil && o.ETag != "" && info.User[MetaSrcETag] == o.ETag {
		return c.skip(o)
	}
	srcSHA, err := c.hashSource(ctx, o)
	if err != nil {
		return err
	}
	if wantSHA != nil && *wantSHA != srcSHA {
		return &opError{ReasonSource, o.Key, errors.New("the source object changed after it was inspected")}
	}
	dstSHA := info.User[MetaSHA256]
	if dstSHA == "" { // not written by this copier (or by an older one): the content is the only evidence
		if dstSHA, err = c.hashDest(ctx, key, info.Size); err != nil {
			return err
		}
	}
	if dstSHA != srcSHA {
		return &opError{ReasonMismatch, key, errors.New("exists with other content than the source (the object is left as it is)")}
	}
	return c.skip(o)
}

func (c *Copier) skip(o store.Object) error {
	c.skipped++
	c.seen(o)
	return nil
}

func (c *Copier) write(ctx context.Context, o store.Object, key string, wantSHA *string) error {
	srcSHA, err := c.hashSource(ctx, o)
	if err != nil {
		return err
	}
	if wantSHA != nil && *wantSHA != srcSHA {
		return &opError{ReasonSource, o.Key, errors.New("the source object changed after it was inspected")}
	}
	rc, err := c.Src.Get(ctx, o.Key)
	if err != nil {
		return &opError{ReasonSource, o.Key, err}
	}
	defer rc.Close()
	hr := &hashingReader{r: rc, h: sha256.New()}
	meta := map[string]string{MetaSHA256: srcSHA}
	if o.ETag != "" {
		meta[MetaSrcETag] = o.ETag
	}
	if err := c.Dst.Put(ctx, key, hr, o.Size, meta); err != nil {
		return &opError{ReasonDestination, key, fmt.Errorf("put: %w", err)}
	}
	if got := hex.EncodeToString(hr.h.Sum(nil)); got != srcSHA || hr.n != o.Size {
		// The source moved between the two reads. The copy is written and cannot be replaced: the read-back below says whether it
		// still equals the first read; either way the run fails, loudly.
		c.Log.Error("the source changed while it was copied", "key", o.Key)
	}
	// Verify: read the object back from the destination and compare the content, not the store's word for it.
	info, err := c.Dst.Stat(ctx, key)
	if err != nil {
		return &opError{ReasonVerify, key, fmt.Errorf("stat after write: %w", err)}
	}
	if info.Size != o.Size {
		return &opError{ReasonVerify, key, fmt.Errorf("written with %d bytes, the source has %d", info.Size, o.Size)}
	}
	dstSHA, err := c.hashDest(ctx, key, info.Size)
	if err != nil {
		var oe *opError
		if errors.As(err, &oe) && oe.reason == ReasonDestination {
			return &opError{ReasonVerify, key, oe.err}
		}
		return err
	}
	if dstSHA != srcSHA {
		return &opError{ReasonVerify, key, errors.New("the object read back from the destination differs from the source")}
	}
	c.copied++
	c.bytes += o.Size
	c.seen(o)
	return nil
}
