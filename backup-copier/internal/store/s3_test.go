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

func TestAlwaysConditionalSendsIfNoneMatchWithoutForbiddenIsAbsent(t *testing.T) {
	srv, puts := fake403(t)
	s, _ := NewS3(Endpoint{URL: srv.URL, Bucket: "bkt", Region: "us-east-1", PathStyle: true, AccessKey: "a", SecretKey: "s", AlwaysConditional: true})
	if err := s.Put(context.Background(), "k", strings.NewReader("x"), 1, nil); err != nil {
		t.Fatal(err)
	}
	if (*puts)[0].Get("If-None-Match") != "*" {
		t.Fatalf("If-None-Match: %q", (*puts)[0].Get("If-None-Match"))
	}
	// a 403 is still not "absent" here: that is ForbiddenIsAbsent's decision alone
	if _, err := s.Stat(context.Background(), "k"); err == nil || errors.Is(err, ErrNotFound) {
		t.Fatalf("Stat on a 403 = %v", err)
	}
}
