package store

import (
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
	endpoint    *url.URL
	region      string
	pathStyle   bool
	accessKey   string
	secretKey   string
	hc          *http.Client // the conditional PUT of CondGCSGeneration, which minio-go cannot send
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
func (s *S3) ListVersions(ctx context.Context, prefix string) ([]Version, error) {
	var out []Version
	for o := range s.c.ListObjects(ctx, s.bucket, minio.ListObjectsOptions{Prefix: prefix, Recursive: true, WithVersions: true}) {
		if o.Err != nil {
			return nil, o.Err
		}
		id := o.VersionID
		if id == "" {
			id = "null"
		}
		out = append(out, Version{Key: o.Key, VersionID: id, Size: o.Size, ETag: strings.Trim(o.ETag, `"`),
			LastModified: o.LastModified, IsLatest: o.IsLatest, DeleteMarker: o.IsDeleteMarker})
	}
	return out, nil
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

// Retention reads the lock of one version. A version with no retention (or a bucket with no lock configuration) is Retention{}.
func (s *S3) Retention(ctx context.Context, key, versionID string) (Retention, error) {
	mode, until, err := s.c.GetObjectRetention(ctx, s.bucket, key, versionID)
	if err != nil {
		if noLock(err) {
			return Retention{}, nil
		}
		return Retention{}, err
	}
	var r Retention
	if mode != nil {
		r.Mode = string(*mode)
	}
	if until != nil {
		r.Until = until.UTC()
	}
	lh, err := s.c.GetObjectLegalHold(ctx, s.bucket, key, minio.GetObjectLegalHoldOptions{VersionID: versionID})
	if err != nil {
		if noLock(err) {
			return r, nil
		}
		return Retention{}, err
	}
	if lh != nil {
		r.LegalHold = string(*lh)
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

func (s *S3) Put(ctx context.Context, key string, r io.Reader, size int64, userMeta map[string]string) error {
	if s.cond != "" && size > MaxSinglePutBytes {
		return fmt.Errorf("%d bytes is above the %d a conditional write can send in one PUT", size, MaxSinglePutBytes)
	}
	if s.cond == CondGCSGeneration {
		return s.putGCS(ctx, key, r, size, userMeta)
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
	var er minio.ErrorResponse
	if errors.As(err, &er) && er.StatusCode == http.StatusPreconditionFailed {
		return fmt.Errorf("%w: %s", ErrExists, er.Code)
	}
	return err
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
