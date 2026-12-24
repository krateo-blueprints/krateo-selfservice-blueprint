package store

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/minio/minio-go/v7"
	"github.com/minio/minio-go/v7/pkg/credentials"
	"github.com/minio/minio-go/v7/pkg/s3utils"
	"github.com/minio/minio-go/v7/pkg/signer"
)

// Endpoint is one S3 endpoint and one credential.
type Endpoint struct {
	URL       string // https://host[:port] or http://host[:port]; no path
	Bucket    string
	Region    string
	PathStyle bool
	// ForbiddenIsAbsent is for a destination whose credential cannot list the bucket: AWS S3 and several compatible stores answer 403,
	// not 404, to a HEAD of a key that does not exist when the caller lacks s3:ListBucket. With it set a 403 on Stat is "absent" and
	// every Put carries If-None-Match: *, so the store itself refuses to replace an object that was there after all (412).
	ForbiddenIsAbsent bool
	// ConditionalWrite makes every Put a single, create-only PUT that the store itself must refuse when the key exists: CondIfNoneMatch
	// or CondGCSGeneration (https only), or "" for none. It is explicit, never guessed from the endpoint host. The locked-versions
	// layout requires it. With it set, ForbiddenIsAbsent does not choose the header.
	ConditionalWrite string
	AccessKey        string
	SecretKey        string
}

// S3 implements both interfaces over minio-go, which speaks the S3 API to AWS, to MinIO-compatible stores and to the S3
// interoperability (XML) API of Google Cloud Storage.
type S3 struct {
	c           *minio.Client
	bucket      string
	forbidAbsnt bool
	cond        string
	part        int64 // 0: DefaultPartSize
	endpoint    *url.URL
	region      string
	pathStyle   bool
	accessKey   string
	secretKey   string
	hc          *http.Client // the conditional PUT of CondGCSGeneration, which minio-go cannot send
}

// The S3 client retries a request that the store refuses with a retryable answer (5xx, 429, a dropped connection) with growing, random
// pauses. minio-go's own defaults (10 tries, pauses capped at 1 s) give up after 8.4 s at most; an in-cluster store that restarts or loses
// its key service refuses for 10 to 15 s, so a run failed objects that the next second would have written. With a cap of 5 s and 20 tries
// the pauses add up to 41 s on average and 81 s at most, so one request survives a refusal of 15 s, and a store that stays down still ends
// the request in under 90 s (plus the time of the 20 answers). These are minio-go's package settings, set once, before any client exists.
const (
	retryTries = 20
	retryCap   = 5 * time.Second
)

func init() {
	minio.MaxRetry = retryTries
	minio.DefaultRetryCap = retryCap
}

// NewS3 builds a client. It makes no request.
func NewS3(e Endpoint) (*S3, error) {
	u, err := url.Parse(e.URL)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" || (u.Path != "" && u.Path != "/") {
		return nil, fmt.Errorf("endpoint %q is not http(s)://host[:port]", e.URL)
	}
	if e.Bucket == "" {
		return nil, errors.New("bucket is empty")
	}
	lookup := minio.BucketLookupAuto
	if e.PathStyle {
		lookup = minio.BucketLookupPath
	}
	tr := http.DefaultTransport.(*http.Transport).Clone()
	tr.ResponseHeaderTimeout = 2 * time.Minute
	c, err := minio.New(u.Host, &minio.Options{
		Creds:        credentials.NewStaticV4(e.AccessKey, e.SecretKey, ""),
		Secure:       u.Scheme == "https",
		Region:       e.Region,
		BucketLookup: lookup,
		Transport:    tr,
	})
	if err != nil {
		return nil, err
	}
	switch e.ConditionalWrite {
	case "", CondIfNoneMatch:
	case CondGCSGeneration:
		if u.Scheme != "https" {
			return nil, errors.New("conditionalWrite gcsGeneration needs an https endpoint")
		}
	default:
		return nil, fmt.Errorf("conditionalWrite %q is not %s or %s", e.ConditionalWrite, CondIfNoneMatch, CondGCSGeneration)
	}
	return &S3{c: c, bucket: e.Bucket, forbidAbsnt: e.ForbiddenIsAbsent, cond: e.ConditionalWrite, endpoint: u, region: e.Region,
		pathStyle: e.PathStyle, accessKey: e.AccessKey, secretKey: e.SecretKey, hc: &http.Client{Transport: tr}}, nil
}

func (s *S3) List(ctx context.Context, prefix string) ([]Object, error) {
	var out []Object
	for o := range s.c.ListObjects(ctx, s.bucket, minio.ListObjectsOptions{Prefix: prefix, Recursive: true}) {
		if o.Err != nil {
			return nil, o.Err
		}
		out = append(out, Object{Key: o.Key, Size: o.Size, ETag: strings.Trim(o.ETag, `"`), LastModified: o.LastModified})
	}
	return out, nil
}

func (s *S3) Get(ctx context.Context, key string) (io.ReadCloser, error) {
	o, err := s.c.GetObject(ctx, s.bucket, key, minio.GetObjectOptions{})
	if err != nil {
		return nil, err
	}
	// GetObject is lazy: force the request so a missing or forbidden key is an error here and not on the first Read.
	if _, err := o.Stat(); err != nil {
		_ = o.Close()
		return nil, err
	}
	return o, nil
}

// ListVersions lists every version of every object under prefix, in key order.
func (s *S3) ListVersions(ctx context.Context, prefix string, fn func(Version) error) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel() // an early return from fn stops the listing goroutine
	for o := range s.c.ListObjects(ctx, s.bucket, minio.ListObjectsOptions{Prefix: prefix, Recursive: true, WithVersions: true}) {
		if o.Err != nil {
			return o.Err
		}
		id := o.VersionID
		if id == "" {
			id = "null"
		}
		if err := fn(Version{Key: o.Key, VersionID: id, Size: o.Size, ETag: strings.Trim(o.ETag, `"`),
			LastModified: o.LastModified, IsLatest: o.IsLatest, DeleteMarker: o.IsDeleteMarker}); err != nil {
			return err
		}
	}
	return nil
}

func (s *S3) GetVersion(ctx context.Context, key, versionID string) (io.ReadCloser, error) {
	o, err := s.c.GetObject(ctx, s.bucket, key, minio.GetObjectOptions{VersionID: versionID})
	if err != nil {
		return nil, err
	}
	if _, err := o.Stat(); err != nil {
		_ = o.Close()
		return nil, err
	}
	return o, nil
}

// noLock reports whether err says "nothing is set / this bucket has no Object Lock configuration": the codes differ per store, and a
// generic InvalidRequest counts only when its message names Object Lock.
func noLock(err error) bool {
	var er minio.ErrorResponse
	if !errors.As(err, &er) {
		return false
	}
	switch er.Code {
	case "NoSuchObjectLockConfiguration", "ObjectLockConfigurationNotFoundError":
		return true
	case "InvalidRequest":
		return strings.Contains(strings.ToLower(er.Message), "object lock")
	}
	return false
}

// Retention reads the lock of one version: the retention and the legal hold are two separate facts, read separately, each with its own
// "nothing is set" mapping. S3 and MinIO answer GetObjectRetention with 404 NoSuchObjectLockConfiguration for a version that has a legal
// hold and no retention, so that answer must not end the read. A version with neither is Retention{}.
func (s *S3) Retention(ctx context.Context, key, versionID string) (Retention, error) {
	var r Retention
	mode, until, err := s.c.GetObjectRetention(ctx, s.bucket, key, versionID)
	switch {
	case err == nil:
		if mode != nil {
			r.Mode = string(*mode)
		}
		if until != nil {
			r.Until = until.UTC()
		}
	case noLock(err):
	default:
		return Retention{}, err
	}
	lh, err := s.c.GetObjectLegalHold(ctx, s.bucket, key, minio.GetObjectLegalHoldOptions{VersionID: versionID})
	switch {
	case err == nil:
		if lh != nil {
			r.LegalHold = string(*lh)
		}
	case noLock(err):
	default:
		return Retention{}, err
	}
	return r, nil
}

func (s *S3) LockEnabled(ctx context.Context) (bool, error) {
	lock, _, _, _, err := s.c.GetObjectLockConfig(ctx, s.bucket)
	if err != nil {
		var er minio.ErrorResponse
		if errors.As(err, &er) && er.Code == "ObjectLockConfigurationNotFoundError" {
			return false, nil
		}
		return false, err
	}
	return lock == "Enabled", nil
}

func (s *S3) HasVersions(ctx context.Context) (bool, error) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	for o := range s.c.ListObjects(ctx, s.bucket, minio.ListObjectsOptions{Recursive: true, WithVersions: true, MaxKeys: 1}) {
		if o.Err != nil {
			return false, o.Err
		}
		return true, nil
	}
	return false, nil
}

func (s *S3) PutLocked(ctx context.Context, key string, r io.Reader, size int64, ret Retention) (string, error) {
	opts := minio.PutObjectOptions{ContentType: "application/octet-stream"}
	if ret.Mode != "" {
		opts.Mode = minio.RetentionMode(ret.Mode)
		opts.RetainUntilDate = ret.Until
	}
	if ret.LegalHold == "ON" {
		opts.LegalHold = minio.LegalHoldEnabled
	}
	info, err := s.c.PutObject(ctx, s.bucket, key, r, size, opts)
	if err != nil {
		return "", err
	}
	return info.VersionID, nil
}

func (s *S3) Stat(ctx context.Context, key string) (Info, error) {
	o, err := s.c.StatObject(ctx, s.bucket, key, minio.StatObjectOptions{})
	if err != nil {
		var er minio.ErrorResponse
		if errors.As(err, &er) && (er.StatusCode == http.StatusNotFound || er.Code == "NoSuchKey" ||
			(s.forbidAbsnt && er.StatusCode == http.StatusForbidden)) {
			return Info{}, ErrNotFound
		}
		return Info{}, err
	}
	um := map[string]string{}
	for k, v := range o.UserMetadata {
		um[strings.ToLower(k)] = v
	}
	return Info{Size: o.Size, ETag: strings.Trim(o.ETag, `"`), LastModified: o.LastModified, User: um}, nil
}

// MaxPutBytes is the size above which a write is refused: only gcsGeneration has one (see MaxSinglePutBytes).
func (s *S3) MaxPutBytes() int64 {
	if s.cond == CondGCSGeneration {
		return MaxSinglePutBytes
	}
	return 0
}

// DefaultPartSize is the part size of a conditional multipart upload (10000 parts of it is far above any object a Job copies).
const DefaultPartSize int64 = 64 << 20

func (s *S3) Put(ctx context.Context, key string, r io.Reader, size int64, userMeta map[string]string) error {
	if lim := s.MaxPutBytes(); lim > 0 && size > lim {
		return fmt.Errorf("%d bytes is above the %d a gcsGeneration write can send in one PUT", size, lim)
	}
	if s.cond == CondGCSGeneration {
		return s.putGCS(ctx, key, r, size, userMeta)
	}
	if s.cond == CondIfNoneMatch && size > s.partSize() {
		return s.putMultipartIfNoneMatch(ctx, key, r, size, userMeta)
	}
	opts := minio.PutObjectOptions{UserMetadata: userMeta, ContentType: "application/octet-stream"}
	switch {
	case s.cond == CondIfNoneMatch:
		opts.SetMatchETagExcept("*")
		opts.DisableMultipart = true
	case s.forbidAbsnt: // the older layouts: the header only where a 403 is read as "absent"
		opts.SetMatchETagExcept("*")
	}
	_, err := s.c.PutObject(ctx, s.bucket, key, r, size, opts)
	return asExists(err)
}

func (s *S3) partSize() int64 {
	if s.part > 0 {
		return s.part
	}
	return DefaultPartSize
}

func asExists(err error) error {
	var er minio.ErrorResponse
	if errors.As(err, &er) && er.StatusCode == http.StatusPreconditionFailed {
		return fmt.Errorf("%w: %s", ErrExists, er.Code)
	}
	return err
}

// putMultipartIfNoneMatch is a multipart upload whose CompleteMultipartUpload carries `If-None-Match: *` (S3 honours the precondition
// there; the store, not the copier's HEAD, then decides whether the key is free). minio-go's own multipart path sends it on the
// initiate request only, so the parts are driven here. One part is held in memory at a time. An upload that fails is aborted.
func (s *S3) putMultipartIfNoneMatch(ctx context.Context, key string, r io.Reader, size int64, userMeta map[string]string) (err error) {
	core := minio.Core{Client: s.c}
	id, err := core.NewMultipartUpload(ctx, s.bucket, key, minio.PutObjectOptions{UserMetadata: userMeta, ContentType: "application/octet-stream"})
	if err != nil {
		return err
	}
	defer func() {
		if err != nil {
			_ = core.AbortMultipartUpload(context.WithoutCancel(ctx), s.bucket, key, id)
		}
	}()
	buf := make([]byte, s.partSize())
	var parts []minio.CompletePart
	for left, n := size, 1; left > 0; n++ {
		chunk := buf[:min(int64(len(buf)), left)]
		if _, err = io.ReadFull(r, chunk); err != nil {
			return fmt.Errorf("reading part %d: %w", n, err)
		}
		var p minio.ObjectPart
		if p, err = core.PutObjectPart(ctx, s.bucket, key, id, n, bytes.NewReader(chunk), int64(len(chunk)), minio.PutObjectPartOptions{}); err != nil {
			return err
		}
		parts = append(parts, minio.CompletePart{PartNumber: n, ETag: p.ETag})
		left -= int64(len(chunk))
	}
	opts := minio.PutObjectOptions{}
	opts.SetMatchETagExcept("*")
	_, err = core.CompleteMultipartUpload(ctx, s.bucket, key, id, parts, opts)
	return asExists(err)
}

// putGCS is a create-only PUT for Google Cloud Storage's S3-compatible API: one request, `x-goog-if-generation-match: 0`, signed with
// the others (SigV4 signs every header it is given). minio-go has no way to add that header, so the request is built here and signed
// with minio-go's own signer. 412 is ErrExists.
func (s *S3) putGCS(ctx context.Context, key string, r io.Reader, size int64, userMeta map[string]string) error {
	u := url.URL{Scheme: s.endpoint.Scheme, Host: s.endpoint.Host}
	p := "/" + s.bucket + "/" + key
	if !s.pathStyle && strings.HasSuffix(s.endpoint.Hostname(), "googleapis.com") {
		u.Host, p = s.bucket+"."+s.endpoint.Host, "/"+key
	}
	u.Path, u.RawPath = p, s3utils.EncodePath(p)
	var body io.Reader = r
	if size == 0 {
		body = http.NoBody
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPut, u.String(), body)
	if err != nil {
		return err
	}
	req.ContentLength = size
	req.Header.Set("Content-Type", "application/octet-stream")
	req.Header.Set("x-goog-if-generation-match", "0")
	req.Header.Set("X-Amz-Content-Sha256", "UNSIGNED-PAYLOAD")
	for k, v := range userMeta {
		req.Header.Set("x-amz-meta-"+k, v)
	}
	region := s.region
	if region == "" {
		region = "us-east-1"
	}
	signed := signer.SignV4(*req, s.accessKey, s.secretKey, "", region)
	resp, err := s.hc.Do(signed)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusOK, http.StatusCreated:
		return nil
	case http.StatusPreconditionFailed:
		return fmt.Errorf("%w: 412", ErrExists)
	}
	msg, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
	return fmt.Errorf("put %s: status %d %s", key, resp.StatusCode, strings.TrimSpace(string(msg)))
}
