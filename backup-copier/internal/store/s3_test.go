package store

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestNewS3RejectsBadEndpoints(t *testing.T) {
	for _, u := range []string{"", "s3.example", "ftp://x", "http://x/path", "http://"} {
		if _, err := NewS3(Endpoint{URL: u, Bucket: "b"}); err == nil {
			t.Errorf("%q accepted", u)
		}
	}
	if _, err := NewS3(Endpoint{URL: "https://storage.googleapis.com", Bucket: "b", AccessKey: "a", SecretKey: "s"}); err != nil {
		t.Fatal(err)
	}
	if _, err := NewS3(Endpoint{URL: "http://minio:9000", Bucket: ""}); err == nil {
		t.Error("empty bucket accepted")
	}
}

func fake403(t *testing.T) (*httptest.Server, *[]http.Header) {
	t.Helper()
	var puts []http.Header
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodHead:
			w.WriteHeader(http.StatusForbidden)
		case http.MethodPut:
			_, _ = io.Copy(io.Discard, r.Body)
			puts = append(puts, r.Header.Clone())
			w.Header().Set("ETag", `"d41d8cd98f00b204e9800998ecf8427e"`)
		}
	}))
	t.Cleanup(srv.Close)
	return srv, &puts
}

func TestForbiddenIsAbsentOnlyWhenAsked(t *testing.T) {
	srv, _ := fake403(t)
	for _, tc := range []struct {
		flag bool
		want error
	}{{false, nil}, {true, ErrNotFound}} {
		s, err := NewS3(Endpoint{URL: srv.URL, Bucket: "bkt", Region: "us-east-1", PathStyle: true, AccessKey: "a", SecretKey: "s", ForbiddenIsAbsent: tc.flag})
		if err != nil {
			t.Fatal(err)
		}
		_, err = s.Stat(context.Background(), "k")
		if tc.flag && !errors.Is(err, ErrNotFound) {
			t.Errorf("flag set: Stat = %v, want ErrNotFound", err)
		}
		if !tc.flag && (err == nil || errors.Is(err, ErrNotFound)) {
			t.Errorf("flag unset: a 403 must stay an error, got %v", err)
		}
	}
}

func TestPutIsConditionalOnlyWithForbiddenIsAbsent(t *testing.T) {
	srv, puts := fake403(t)
	for _, flag := range []bool{false, true} {
		s, _ := NewS3(Endpoint{URL: srv.URL, Bucket: "bkt", Region: "us-east-1", PathStyle: true, AccessKey: "a", SecretKey: "s", ForbiddenIsAbsent: flag})
		if err := s.Put(context.Background(), "k", strings.NewReader("x"), 1, map[string]string{"krateo-copy-sha256": "00"}); err != nil {
			t.Fatal(err)
		}
	}
	if len(*puts) != 2 {
		t.Fatalf("%d puts", len(*puts))
	}
	if (*puts)[0].Get("If-None-Match") != "" || (*puts)[1].Get("If-None-Match") != "*" {
		t.Fatalf("If-None-Match: %q then %q", (*puts)[0].Get("If-None-Match"), (*puts)[1].Get("If-None-Match"))
	}
	if (*puts)[1].Get("X-Amz-Meta-Krateo-Copy-Sha256") != "00" {
		t.Fatalf("user metadata not sent: %v", (*puts)[1])
	}
}

func TestPutLockedSendsTheLockHeadersAndReturnsTheVersion(t *testing.T) {
	var got []http.Header
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.Copy(io.Discard, r.Body)
		got = append(got, r.Header.Clone())
		w.Header().Set("ETag", `"d41d8cd98f00b204e9800998ecf8427e"`)
		w.Header().Set("x-amz-version-id", "ver-"+string(rune('0'+len(got))))
	}))
	defer srv.Close()
	s, _ := NewS3(Endpoint{URL: srv.URL, Bucket: "bkt", Region: "us-east-1", PathStyle: true, AccessKey: "a", SecretKey: "s"})
	until := time.Date(2027, 6, 1, 12, 30, 0, 0, time.UTC)
	v, err := s.PutLocked(context.Background(), "k", strings.NewReader("x"), 1, Retention{Mode: "COMPLIANCE", Until: until})
	if err != nil || v != "ver-1" {
		t.Fatalf("%q %v", v, err)
	}
	if got[0].Get("X-Amz-Object-Lock-Mode") != "COMPLIANCE" || got[0].Get("X-Amz-Object-Lock-Retain-Until-Date") != "2027-06-01T12:30:00Z" {
		t.Fatalf("lock headers: %v", got[0])
	}
	if _, err := s.PutLocked(context.Background(), "k2", strings.NewReader("x"), 1, Retention{}); err != nil {
		t.Fatal(err)
	}
	if got[1].Get("X-Amz-Object-Lock-Mode") != "" || got[1].Get("X-Amz-Object-Lock-Retain-Until-Date") != "" {
		t.Fatalf("an unlocked write carried lock headers: %v", got[1])
	}
	if got[0].Get("If-None-Match") != "" {
		t.Error("restore writes are not conditional")
	}
}

func TestListVersionsParsesVersionsAndDeleteMarkers(t *testing.T) {
	const body = `<?xml version="1.0" encoding="UTF-8"?><ListVersionsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>bkt</Name><Prefix>p/</Prefix><IsTruncated>false</IsTruncated>` +
		`<Version><Key>p/a</Key><VersionId>v2</VersionId><IsLatest>true</IsLatest><LastModified>2026-12-01T11:00:00.000Z</LastModified><ETag>"e2"</ETag><Size>6</Size></Version>` +
		`<Version><Key>p/a</Key><VersionId>v1</VersionId><IsLatest>false</IsLatest><LastModified>2026-12-01T10:00:00.000Z</LastModified><ETag>"e1"</ETag><Size>5</Size></Version>` +
		`<DeleteMarker><Key>p/b</Key><VersionId>m1</VersionId><IsLatest>true</IsLatest><LastModified>2026-12-01T10:00:00.000Z</LastModified></DeleteMarker></ListVersionsResult>`
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if _, ok := r.URL.Query()["versions"]; !ok {
			t.Errorf("not a ListObjectVersions request: %s", r.URL)
		}
		w.Header().Set("Content-Type", "application/xml")
		_, _ = io.WriteString(w, body)
	}))
	defer srv.Close()
	s, _ := NewS3(Endpoint{URL: srv.URL, Bucket: "bkt", Region: "us-east-1", PathStyle: true, AccessKey: "a", SecretKey: "s"})
	vs, err := s.ListVersions(context.Background(), "p/")
	if err != nil || len(vs) != 3 {
		t.Fatalf("%v %v", vs, err)
	}
	if vs[0].VersionID != "v2" || vs[0].Size != 6 || vs[0].ETag != "e2" || vs[0].DeleteMarker || vs[1].VersionID != "v1" || !vs[2].DeleteMarker || vs[2].VersionID != "m1" {
		t.Fatalf("%+v", vs)
	}
}

func TestIfNoneMatchModeIsOneSinglePutWithTheHeaderEvenForALargeObject(t *testing.T) {
	srv, puts := fake403(t)
	s, err := NewS3(Endpoint{URL: srv.URL, Bucket: "bkt", Region: "us-east-1", PathStyle: true, AccessKey: "a", SecretKey: "s", ConditionalWrite: CondIfNoneMatch})
	if err != nil {
		t.Fatal(err)
	}
	// 40 MiB is well above minio-go's multipart threshold: a conditional write must still be one PUT
	if err := s.Put(context.Background(), "k", io.LimitReader(zeros{}, 40<<20), 40<<20, nil); err != nil {
		t.Fatal(err)
	}
	if len(*puts) != 1 || (*puts)[0].Get("If-None-Match") != "*" {
		t.Fatalf("%d requests, If-None-Match %q", len(*puts), (*puts)[0].Get("If-None-Match"))
	}
	if err := s.Put(context.Background(), "k", strings.NewReader("x"), MaxSinglePutBytes+1, nil); err == nil {
		t.Error("an object above the single-PUT limit was accepted")
	}
}

type zeros struct{}

func (zeros) Read(p []byte) (int, error) { clear(p); return len(p), nil }

func TestA412IsErrExists(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.Copy(io.Discard, r.Body)
		w.WriteHeader(http.StatusPreconditionFailed)
		_, _ = io.WriteString(w, `<Error><Code>PreconditionFailed</Code></Error>`)
	}))
	defer srv.Close()
	s, _ := NewS3(Endpoint{URL: srv.URL, Bucket: "bkt", Region: "us-east-1", PathStyle: true, AccessKey: "a", SecretKey: "s", ConditionalWrite: CondIfNoneMatch})
	if err := s.Put(context.Background(), "k", strings.NewReader("x"), 1, nil); !errors.Is(err, ErrExists) {
		t.Fatalf("%v", err)
	}
}

type gcsCall struct {
	method, path, auth string
	hdr                http.Header
	body               string
}

func fakeGCS(t *testing.T, status int) (*S3, *[]gcsCall) {
	t.Helper()
	var calls []gcsCall
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		calls = append(calls, gcsCall{r.Method, r.URL.EscapedPath(), r.Header.Get("Authorization"), r.Header.Clone(), string(b)})
		w.WriteHeader(status)
	}))
	t.Cleanup(srv.Close)
	s, err := NewS3(Endpoint{URL: srv.URL, Bucket: "bkt", Region: "auto", PathStyle: true, AccessKey: "AKIDEXAMPLE", SecretKey: "secret", ConditionalWrite: CondGCSGeneration})
	if err != nil {
		t.Fatal(err)
	}
	s.hc = srv.Client()
	return s, &calls
}

func TestGCSGenerationModeSendsTheSignedCreateOnlyHeader(t *testing.T) {
	s, calls := fakeGCS(t, http.StatusOK)
	if err := s.Put(context.Background(), "dir/a b.bin", strings.NewReader("hello"), 5, map[string]string{"krateo-copy-sha256": "00"}); err != nil {
		t.Fatal(err)
	}
	if len(*calls) != 1 {
		t.Fatalf("%d requests: a conditional write is one PUT", len(*calls))
	}
	c := (*calls)[0]
	if c.method != "PUT" || c.path != "/bkt/dir/a%20b.bin" || c.body != "hello" {
		t.Errorf("%+v", c)
	}
	if c.hdr.Get("x-goog-if-generation-match") != "0" || c.hdr.Get("If-None-Match") != "" {
		t.Errorf("headers: %v", c.hdr)
	}
	if c.hdr.Get("X-Amz-Meta-Krateo-Copy-Sha256") != "00" {
		t.Errorf("user metadata: %v", c.hdr)
	}
	// the precondition is part of what the signature covers
	i := strings.Index(c.auth, "SignedHeaders=")
	if !strings.HasPrefix(c.auth, "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/") || i < 0 {
		t.Fatalf("not a SigV4 Authorization: %q", c.auth)
	}
	signed := strings.SplitN(c.auth[i+len("SignedHeaders="):], ",", 2)[0]
	if !strings.Contains(";"+signed+";", ";x-goog-if-generation-match;") {
		t.Errorf("x-goog-if-generation-match is not among the signed headers: %s", signed)
	}
	if !strings.Contains(c.auth, "/auto/s3/aws4_request") {
		t.Errorf("credential scope: %q", c.auth)
	}
}

func TestGCSGenerationMode412IsErrExistsAndOtherStatusesAreErrors(t *testing.T) {
	s, _ := fakeGCS(t, http.StatusPreconditionFailed)
	if err := s.Put(context.Background(), "k", strings.NewReader("x"), 1, nil); !errors.Is(err, ErrExists) {
		t.Fatalf("412: %v", err)
	}
	s, _ = fakeGCS(t, http.StatusBadRequest)
	if err := s.Put(context.Background(), "k", strings.NewReader("x"), 1, nil); err == nil || errors.Is(err, ErrExists) {
		t.Fatalf("400: %v", err)
	}
	s, calls := fakeGCS(t, http.StatusOK)
	if err := s.Put(context.Background(), "k", strings.NewReader(""), 0, nil); err != nil || len(*calls) != 1 {
		t.Fatalf("empty object: %v", err)
	}
	if err := s.Put(context.Background(), "k", strings.NewReader("x"), MaxSinglePutBytes+1, nil); err == nil || len(*calls) != 1 {
		t.Error("an object above the single-PUT limit was sent")
	}
}

func TestConditionalWriteIsValidatedAndGCSNeedsHTTPS(t *testing.T) {
	if _, err := NewS3(Endpoint{URL: "http://x:9000", Bucket: "bkt", ConditionalWrite: CondGCSGeneration}); err == nil {
		t.Error("gcsGeneration over http accepted")
	}
	if _, err := NewS3(Endpoint{URL: "https://x", Bucket: "bkt", ConditionalWrite: "guess"}); err == nil {
		t.Error("an unknown precondition accepted")
	}
}
