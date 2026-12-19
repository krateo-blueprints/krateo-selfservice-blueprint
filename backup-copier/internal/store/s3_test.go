package store

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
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
