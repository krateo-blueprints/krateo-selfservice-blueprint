package store

import (
	"context"
	"errors"
	"fmt"
	"github.com/minio/minio-go/v7"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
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
	var vs []Version
	err := s.ListVersions(context.Background(), "p/", func(v Version) error { vs = append(vs, v); return nil })
	if err != nil || len(vs) != 3 {
		t.Fatalf("%v %v", vs, err)
	}
	if vs[0].VersionID != "v2" || vs[0].Size != 6 || vs[0].ETag != "e2" || vs[0].DeleteMarker || vs[1].VersionID != "v1" || !vs[2].DeleteMarker || vs[2].VersionID != "m1" {
		t.Fatalf("%+v", vs)
	}
}

func TestIfNoneMatchModeIsOneSinglePutWithTheHeaderUpToThePartSize(t *testing.T) {
	srv, puts := fake403(t)
	s, err := NewS3(Endpoint{URL: srv.URL, Bucket: "bkt", Region: "us-east-1", PathStyle: true, AccessKey: "a", SecretKey: "s", ConditionalWrite: CondIfNoneMatch})
	if err != nil {
		t.Fatal(err)
	}
	// 40 MiB is above minio-go's own multipart threshold and below this copier's part size: one PUT, with the header
	if err := s.Put(context.Background(), "k", io.LimitReader(zeros{}, 40<<20), 40<<20, nil); err != nil {
		t.Fatal(err)
	}
	if len(*puts) != 1 || (*puts)[0].Get("If-None-Match") != "*" {
		t.Fatalf("%d requests, If-None-Match %q", len(*puts), (*puts)[0].Get("If-None-Match"))
	}
	if s.MaxPutBytes() != 0 {
		t.Error("ifNoneMatch has no size limit: it goes multipart")
	}
}

// fakeMultipart is an S3 that records a multipart upload request by request.
type fakeMultipart struct {
	reqs            []string
	completeHeaders http.Header
	completeStatus  int
	parts           int
	aborted         bool
}

func (f *fakeMultipart) handler(t *testing.T) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.Copy(io.Discard, r.Body)
		q := r.URL.Query()
		switch {
		case r.Method == http.MethodPost && q.Has("uploads"):
			f.reqs = append(f.reqs, "initiate")
			_, _ = io.WriteString(w, `<InitiateMultipartUploadResult><Bucket>bkt</Bucket><Key>k</Key><UploadId>u1</UploadId></InitiateMultipartUploadResult>`)
		case r.Method == http.MethodPut && q.Has("partNumber"):
			f.reqs = append(f.reqs, "part "+q.Get("partNumber"))
			f.parts++
			w.Header().Set("ETag", `"p`+q.Get("partNumber")+`"`)
		case r.Method == http.MethodPost && q.Get("uploadId") == "u1":
			f.reqs = append(f.reqs, "complete")
			f.completeHeaders = r.Header.Clone()
			if f.completeStatus != 0 {
				w.WriteHeader(f.completeStatus)
				_, _ = io.WriteString(w, `<Error><Code>PreconditionFailed</Code><Message>At least one of the pre-conditions you specified did not hold</Message></Error>`)
				return
			}
			_, _ = io.WriteString(w, `<CompleteMultipartUploadResult><Bucket>bkt</Bucket><Key>k</Key><ETag>"final-2"</ETag></CompleteMultipartUploadResult>`)
		case r.Method == http.MethodDelete && q.Get("uploadId") == "u1":
			f.reqs = append(f.reqs, "abort")
			f.aborted = true
			w.WriteHeader(http.StatusNoContent)
		default:
			t.Errorf("unexpected request %s %s", r.Method, r.URL)
		}
	})
}

func TestIfNoneMatchModeMultipartCarriesTheHeaderOnCompleteAndOnlyThere(t *testing.T) {
	f := &fakeMultipart{}
	srv := httptest.NewServer(f.handler(t))
	defer srv.Close()
	s, _ := NewS3(Endpoint{URL: srv.URL, Bucket: "bkt", Region: "us-east-1", PathStyle: true, AccessKey: "a", SecretKey: "s", ConditionalWrite: CondIfNoneMatch})
	s.part = 1 << 20
	if err := s.Put(context.Background(), "k", io.LimitReader(zeros{}, 5<<19), 5<<19, map[string]string{"x": "y"}); err != nil { // 2.5 parts
		t.Fatal(err)
	}
	if got := strings.Join(f.reqs, ","); got != "initiate,part 1,part 2,part 3,complete" {
		t.Fatalf("requests: %s", got)
	}
	if f.completeHeaders.Get("If-None-Match") != "*" {
		t.Errorf("CompleteMultipartUpload carries If-None-Match %q: the store must be the one to refuse a replacement", f.completeHeaders.Get("If-None-Match"))
	}
}

func TestIfNoneMatchModeMultipart412OnCompleteIsErrExistsAndTheUploadIsAborted(t *testing.T) {
	f := &fakeMultipart{completeStatus: http.StatusPreconditionFailed}
	srv := httptest.NewServer(f.handler(t))
	defer srv.Close()
	s, _ := NewS3(Endpoint{URL: srv.URL, Bucket: "bkt", Region: "us-east-1", PathStyle: true, AccessKey: "a", SecretKey: "s", ConditionalWrite: CondIfNoneMatch})
	s.part = 1 << 20
	err := s.Put(context.Background(), "k", io.LimitReader(zeros{}, 2<<20), 2<<20, nil)
	if !errors.Is(err, ErrExists) || !f.aborted {
		t.Fatalf("err %v aborted %v requests %v", err, f.aborted, f.reqs)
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

// ---- finding 14: the mapping of "no Object Lock" answers ----

func TestNoLockMapsOnlyTheAnswersThatSayNothingIsSet(t *testing.T) {
	er := func(code, msg string) error { return minio.ErrorResponse{Code: code, Message: msg} }
	for name, tc := range map[string]struct {
		err  error
		want bool
	}{
		"AWS: no configuration":       {er("NoSuchObjectLockConfiguration", ""), true},
		"MinIO/RustFS: not found":     {er("ObjectLockConfigurationNotFoundError", ""), true},
		"InvalidRequest naming lock":  {er("InvalidRequest", "Bucket is missing Object Lock Configuration"), true},
		"InvalidRequest, other cause": {er("InvalidRequest", "the request is malformed"), false},
		"access denied":               {er("AccessDenied", "Access Denied"), false},
		"no such version":             {er("NoSuchVersion", "object lock"), false},
		"a plain error":               {errors.New("object lock"), false},
		"nil":                         {nil, false},
	} {
		if got := noLock(tc.err); got != tc.want {
			t.Errorf("%s: noLock = %v, want %v", name, got, tc.want)
		}
	}
}

func TestRetentionOfAVersionWithoutLockIsEmptyButAForbiddenReadIsAnError(t *testing.T) {
	status, code, msg := 400, "InvalidRequest", "Bucket is missing Object Lock Configuration"
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(status)
		_, _ = io.WriteString(w, `<Error><Code>`+code+`</Code><Message>`+msg+`</Message></Error>`)
	}))
	defer srv.Close()
	s, _ := NewS3(Endpoint{URL: srv.URL, Bucket: "bkt", Region: "us-east-1", PathStyle: true, AccessKey: "a", SecretKey: "s"})
	if r, err := s.Retention(context.Background(), "k", "v1"); err != nil || r != (Retention{}) {
		t.Fatalf("no lock configuration: %+v %v", r, err)
	}
	status, code, msg = 403, "AccessDenied", "Access Denied"
	if _, err := s.Retention(context.Background(), "k", "v1"); err == nil {
		t.Fatal("a 403 must never be read as 'no retention'")
	}
}

// ---- finding 15: listings that span several pages ----

type listItem struct {
	key, ver          string
	latest, delMarker bool
}

// pagedS3 serves ListObjectVersions and ListObjectsV2 for the given items with at most pageSize entries per page, and counts requests.
type pagedS3 struct {
	items    []listItem
	pageSize int
	requests int
}

func (p *pagedS3) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	p.requests++
	q := r.URL.Query()
	prefix := q.Get("prefix")
	var m []listItem
	for _, it := range p.items {
		if strings.HasPrefix(it.key, prefix) {
			m = append(m, it)
		}
	}
	w.Header().Set("Content-Type", "application/xml")
	if q.Has("versions") {
		start := 0
		if km := q.Get("key-marker"); km != "" {
			for i, it := range m {
				if it.key == km && it.ver == q.Get("version-id-marker") {
					start = i + 1
				}
			}
		}
		end := min(start+p.pageSize, len(m))
		var b strings.Builder
		b.WriteString(`<ListVersionsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>bkt</Name>`)
		for _, it := range m[start:end] {
			tag := "Version"
			if it.delMarker {
				tag = "DeleteMarker"
			}
			fmt.Fprintf(&b, `<%s><Key>%s</Key><VersionId>%s</VersionId><IsLatest>%v</IsLatest><LastModified>2026-12-01T10:00:00.000Z</LastModified><ETag>"e"</ETag><Size>1</Size></%s>`, tag, it.key, it.ver, it.latest, tag)
		}
		if end < len(m) {
			fmt.Fprintf(&b, `<IsTruncated>true</IsTruncated><NextKeyMarker>%s</NextKeyMarker><NextVersionIdMarker>%s</NextVersionIdMarker>`, m[end-1].key, m[end-1].ver)
		} else {
			b.WriteString(`<IsTruncated>false</IsTruncated>`)
		}
		b.WriteString(`</ListVersionsResult>`)
		_, _ = io.WriteString(w, b.String())
		return
	}
	start := 0
	if tok := q.Get("continuation-token"); tok != "" {
		fmt.Sscanf(tok, "%d", &start)
	}
	end := min(start+p.pageSize, len(m))
	var b strings.Builder
	b.WriteString(`<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>bkt</Name>`)
	for _, it := range m[start:end] {
		fmt.Fprintf(&b, `<Contents><Key>%s</Key><LastModified>2026-12-01T10:00:00.000Z</LastModified><ETag>"e"</ETag><Size>1</Size></Contents>`, it.key)
	}
	if end < len(m) {
		fmt.Fprintf(&b, `<IsTruncated>true</IsTruncated><NextContinuationToken>%d</NextContinuationToken>`, end)
	} else {
		b.WriteString(`<IsTruncated>false</IsTruncated>`)
	}
	b.WriteString(`</ListBucketResult>`)
	_, _ = io.WriteString(w, b.String())
}

func pagedStore(t *testing.T, items []listItem) (*S3, *pagedS3) {
	t.Helper()
	p := &pagedS3{items: items, pageSize: 2}
	srv := httptest.NewServer(p)
	t.Cleanup(srv.Close)
	s, err := NewS3(Endpoint{URL: srv.URL, Bucket: "bkt", Region: "us-east-1", PathStyle: true, AccessKey: "a", SecretKey: "s"})
	if err != nil {
		t.Fatal(err)
	}
	return s, p
}

func TestListingsFollowEveryPageForManifestsLocksCoversObjectsAndVersions(t *testing.T) {
	var items []listItem
	want := map[string]int{}
	for _, dir := range []string{"_covers/", "_locks/", "_manifests/", "objects/"} {
		n := 7 // 4 pages of 2 for each
		for i := 0; i < n; i++ {
			items = append(items, listItem{key: fmt.Sprintf("p/%s%03d", dir, i), ver: "v", latest: true})
		}
		want["p/"+dir] = n
	}
	s, p := pagedStore(t, items)
	for prefix, n := range want {
		before := p.requests
		got, err := s.List(context.Background(), prefix)
		if err != nil || len(got) != n {
			t.Fatalf("%s: %d objects, %v, want %d", prefix, len(got), err, n)
		}
		if p.requests-before < 4 {
			t.Errorf("%s: %d requests for %d items in pages of 2: not every page was asked for", prefix, p.requests-before, n)
		}
		if got[0].Key != prefix+"000" || got[n-1].Key != fmt.Sprintf("%s%03d", prefix, n-1) {
			t.Errorf("%s: first %s last %s", prefix, got[0].Key, got[n-1].Key)
		}
	}
}

func TestListVersionsFollowsPagesAndKeepsAKeysVersionsTogetherAcrossAPageBreak(t *testing.T) {
	items := []listItem{
		{"a", "a3", true, false}, {"a", "a2", false, false}, // page 1
		{"a", "a1", false, false}, {"b", "m1", true, true}, // page 2: a's third version, then a delete marker
		{"c", "c2", true, false}, {"c", "c1", false, false}, // page 3
		{"d", "d1", true, false}, // page 4
	}
	s, p := pagedStore(t, items)
	var got []string
	err := s.ListVersions(context.Background(), "", func(v Version) error {
		got = append(got, v.Key+":"+v.VersionID)
		if v.Key == "b" && !v.DeleteMarker {
			t.Error("a delete marker lost its flag")
		}
		return nil
	})
	if err != nil || strings.Join(got, ",") != "a:a3,a:a2,a:a1,b:m1,c:c2,c:c1,d:d1" {
		t.Fatalf("%v %v", got, err)
	}
	if p.requests < 4 {
		t.Errorf("%d requests: not every page was asked for", p.requests)
	}
	// an error from the callback stops the listing: the rest of the bucket is not read into memory
	before := p.requests
	n := 0
	stop := errors.New("stop")
	if err := s.ListVersions(context.Background(), "", func(Version) error { n++; return stop }); !errors.Is(err, stop) || n != 1 {
		t.Fatalf("%v after %d", err, n)
	}
	if p.requests-before > 2 {
		t.Errorf("%d requests after the callback stopped the listing", p.requests-before)
	}
}

func TestOldestFirstUsesOnlyIsLatestAndNeverAssumes(t *testing.T) {
	v := func(id string, latest bool) Version { return Version{Key: "k", VersionID: id, IsLatest: latest} }
	ids := func(in []Version) string {
		var s []string
		for _, x := range in {
			s = append(s, x.VersionID)
		}
		return strings.Join(s, ",")
	}
	if out, ok := OldestFirst([]Version{v("c", true), v("b", false), v("a", false)}); !ok || ids(out) != "a,b,c" {
		t.Errorf("newest first: %v %v", ids(out), ok)
	}
	if out, ok := OldestFirst([]Version{v("a", false), v("b", false), v("c", true)}); !ok || ids(out) != "a,b,c" {
		t.Errorf("oldest first: %v %v", ids(out), ok)
	}
	for name, g := range map[string][]Version{
		"no version is flagged":      {v("c", false), v("b", false), v("a", false)},
		"a single unflagged version": {v("a", false)},
		"the flag is in the middle":  {v("c", false), v("b", true), v("a", false)},
		"two are flagged":            {v("b", true), v("a", true)},
		"nothing":                    nil,
	} {
		if _, ok := OldestFirst(g); ok {
			t.Errorf("%s: an order was assumed", name)
		}
	}
}

// ---- Retention reads the retention and the legal hold independently, through the real S3 error mapping ----

func TestRetentionReadsTheLegalHoldEvenWhenTheRetentionAnswersNoLock(t *testing.T) {
	const noRet = `<Error><Code>NoSuchObjectLockConfiguration</Code><Message>The specified object does not have a ObjectLock configuration</Message></Error>`
	const ret = `<Retention xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Mode>COMPLIANCE</Mode><RetainUntilDate>2027-06-01T00:00:00.000Z</RetainUntilDate></Retention>`
	hold := func(st string) string {
		return `<LegalHold xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Status>` + st + `</Status></LegalHold>`
	}
	until := time.Date(2027, 6, 1, 0, 0, 0, 0, time.UTC)
	for name, tc := range map[string]struct {
		retBody, holdBody string // "" = the store's 404 "nothing set"
		want              Retention
	}{
		"legal hold only (S3 answers 404 to the retention)": {"", hold("ON"), Retention{LegalHold: "ON"}},
		"retention only":  {ret, "", Retention{Mode: "COMPLIANCE", Until: until}},
		"both":            {ret, hold("ON"), Retention{Mode: "COMPLIANCE", Until: until, LegalHold: "ON"}},
		"neither":         {"", "", Retention{}},
		"a released hold": {ret, hold("OFF"), Retention{Mode: "COMPLIANCE", Until: until, LegalHold: "OFF"}},
	} {
		t.Run(name, func(t *testing.T) {
			var asked []string
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				q := r.URL.Query()
				body, kind := tc.retBody, "retention"
				if q.Has("legal-hold") {
					body, kind = tc.holdBody, "legal-hold"
				}
				asked = append(asked, kind)
				if body == "" {
					w.WriteHeader(http.StatusNotFound)
					body = noRet
				}
				_, _ = io.WriteString(w, body)
			}))
			defer srv.Close()
			s, _ := NewS3(Endpoint{URL: srv.URL, Bucket: "bkt", Region: "us-east-1", PathStyle: true, AccessKey: "a", SecretKey: "s"})
			got, err := s.Retention(context.Background(), "k", "v1")
			if err != nil || got != tc.want {
				t.Fatalf("%+v %v, want %+v", got, err, tc.want)
			}
			if strings.Join(asked, ",") != "retention,legal-hold" {
				t.Errorf("both facts must be read, in any case: %v", asked)
			}
		})
	}
}

// refusing answers every request in the first `window` after the first one with an S3 error (`status`, `code`), and then like a store that
// is well: a PUT is stored, a HEAD finds a 3-byte object. A negative window refuses for good. It counts the answers and keeps what was stored.
func refusing(t *testing.T, status int, code string, window time.Duration) (*httptest.Server, func() (int, time.Duration), func() []string) {
	t.Helper()
	var mu sync.Mutex
	var n int
	var first time.Time
	var stored []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		mu.Lock()
		n++
		if first.IsZero() {
			first = time.Now()
		}
		refuse := window < 0 || time.Since(first) < window
		if !refuse && r.Method == http.MethodPut {
			stored = append(stored, string(body))
		}
		mu.Unlock()
		if refuse {
			w.Header().Set("Content-Type", "application/xml")
			w.WriteHeader(status)
			if r.Method != http.MethodHead {
				_, _ = io.WriteString(w, `<?xml version="1.0" encoding="UTF-8"?><Error><Code>`+code+`</Code><Message>refused</Message><RequestId>1</RequestId></Error>`)
			}
			return
		}
		w.Header().Set("ETag", `"d41d8cd98f00b204e9800998ecf8427e"`)
		w.Header().Set("Content-Length", "3")
		w.Header().Set("Last-Modified", time.Now().UTC().Format(http.TimeFormat))
	}))
	t.Cleanup(srv.Close)
	return srv, func() (int, time.Duration) {
			mu.Lock()
			defer mu.Unlock()
			return n, time.Since(first)
		}, func() []string {
			mu.Lock()
			defer mu.Unlock()
			return append([]string(nil), stored...)
		}
}

func putClient(t *testing.T, srv *httptest.Server) *S3 {
	t.Helper()
	s, err := NewS3(Endpoint{URL: srv.URL, Bucket: "bkt", Region: "us-east-1", PathStyle: true, AccessKey: "a", SecretKey: "s"})
	if err != nil {
		t.Fatal(err)
	}
	return s
}

// What the in-cluster store answers when its key service is away (measured: 344 refusals of an encrypted PutObject): 503 ServiceUnavailable,
// "Please retry". A request must outlast it.
func TestServiceUnavailableFor15SecondsIsSurvivedAndTheObjectIsStored(t *testing.T) {
	if testing.Short() {
		t.Skip("takes about 15 s of wall clock")
	}
	srv, seen, stored := refusing(t, http.StatusServiceUnavailable, "ServiceUnavailable", 15*time.Second)
	s := putClient(t, srv)
	start := time.Now()
	if err := s.Put(context.Background(), "k", strings.NewReader("abc"), 3, nil); err != nil {
		n, _ := seen()
		t.Fatalf("a store that refuses with 503 ServiceUnavailable for 15 s failed the write after %v and %d answers: %v", time.Since(start), n, err)
	}
	n, _ := seen()
	took := time.Since(start)
	t.Logf("survived a 15 s refusal: the write took %v and %d answers", took.Round(time.Millisecond), n)
	if took < 15*time.Second {
		t.Errorf("the write returned before the refusal ended")
	}
	// Over plain http minio-go sends the body in signed chunks ("3;chunk-signature=...\r\nabc\r\n0;..."): the object is whole when the one
	// stored write holds the chunk with all three bytes.
	if got := stored(); len(got) != 1 || !strings.Contains(got[0], "\r\nabc\r\n") {
		t.Errorf("the writes stored are %q, want exactly one, holding abc whole (the body must be sent whole on every try)", got)
	}
}

func TestAStoreThatStaysDownFailsTheRequestInBoundedTime(t *testing.T) {
	if testing.Short() {
		t.Skip("takes up to 90 s of wall clock")
	}
	srv, seen, _ := refusing(t, http.StatusServiceUnavailable, "ServiceUnavailable", -1)
	s := putClient(t, srv)
	start := time.Now()
	err := s.Put(context.Background(), "k", strings.NewReader("abc"), 3, nil)
	took := time.Since(start)
	n, _ := seen()
	if err == nil {
		t.Fatal("a store that stays down accepted the write")
	}
	t.Logf("a store that stays down fails the write after %v and %d answers: %v", took.Round(time.Millisecond), n, err)
	if took > 90*time.Second {
		t.Errorf("the failure took %v, more than the 90 s bound", took)
	}
	if n != retryTries {
		t.Errorf("%d answers, want %d (one per try)", n, retryTries)
	}
}

// AccessDenied is what the store sends when its key service itself refuses: a real refusal. It is never retried.
func TestAccessDeniedFailsAtOnceWithoutARetry(t *testing.T) {
	for _, tc := range []struct {
		status int
		code   string
	}{{http.StatusForbidden, "AccessDenied"}, {http.StatusBadRequest, "InvalidRequest"}} {
		srv, seen, _ := refusing(t, tc.status, tc.code, -1)
		s := putClient(t, srv)
		start := time.Now()
		if err := s.Put(context.Background(), "k", strings.NewReader("abc"), 3, nil); err == nil {
			t.Fatalf("%s answered", tc.code)
		}
		if n, _ := seen(); n != 1 {
			t.Errorf("%d %s was tried %d times, want 1", tc.status, tc.code, n)
		}
		if took := time.Since(start); took > 2*time.Second {
			t.Errorf("%s took %v to fail, want at once", tc.code, took)
		}
	}
}
