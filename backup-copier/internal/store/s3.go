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
	AccessKey         string
	SecretKey         string
}

// S3 implements both interfaces over minio-go, which speaks the S3 API to AWS, to MinIO-compatible stores and to the S3
// interoperability (XML) API of Google Cloud Storage.
type S3 struct {
	c           *minio.Client
	bucket      string
	forbidAbsnt bool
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
	return &S3{c: c, bucket: e.Bucket, forbidAbsnt: e.ForbiddenIsAbsent}, nil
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
	opts := minio.PutObjectOptions{UserMetadata: userMeta, ContentType: "application/octet-stream"}
	if s.forbidAbsnt {
		opts.SetMatchETagExcept("*")
	}
	_, err := s.c.PutObject(ctx, s.bucket, key, r, size, opts)
	return err
}
