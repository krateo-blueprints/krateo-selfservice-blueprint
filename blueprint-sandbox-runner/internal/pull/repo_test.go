package pull

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/reason"
)

func hexSum(b []byte) string { h := sha256.Sum256(b); return hex.EncodeToString(h[:]) }

// fakeRepo is a Helm repository over TLS: /charts/index.yaml and the archives it lists.
type fakeRepo struct {
	srv   *httptest.Server
	mu    sync.Mutex
	index string            // served at /charts/index.yaml
	files map[string][]byte // path -> bytes
	codes map[string]int    // path -> status
	hits  map[string]int
}

func newFakeRepo(t *testing.T) *fakeRepo {
	r := &fakeRepo{files: map[string][]byte{}, codes: map[string]int{}, hits: map[string]int{}}
	r.srv = httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		r.mu.Lock()
		defer r.mu.Unlock()
		r.hits[req.URL.Path]++
		if c, ok := r.codes[req.URL.Path]; ok {
			w.WriteHeader(c)
			return
		}
		if req.URL.Path == "/charts/index.yaml" {
			_, _ = w.Write([]byte(r.index))
			return
		}
		if b, ok := r.files[req.URL.Path]; ok {
			_, _ = w.Write(b)
			return
		}
		w.WriteHeader(404)
	}))
	t.Cleanup(r.srv.Close)
	return r
}

func (r *fakeRepo) fetcher() *RepoFetcher {
	return &RepoFetcher{Client: r.srv.Client(), Sleep: func(context.Context, time.Duration) error { return nil }}
}

func (r *fakeRepo) pin(chart string) string { return r.srv.URL + "/charts/" + chart }

func entry(name, version, digest, url string) string {
	return fmt.Sprintf("apiVersion: v1\nentries:\n  %s:\n  - name: %s\n    version: %s\n    digest: %s\n    urls:\n    - %s\n", name, name, version, digest, url)
}

var tgz = []byte("not really a chart, the runner hashes it before it reads it")

func TestRepoPullMatches(t *testing.T) {
	cases := []struct {
		name, url string
		path      string
		digestFmt func(string) string
	}{
		{"relative url", "web-1.0.0.tgz", "/charts/web-1.0.0.tgz", func(h string) string { return h }},
		{"relative url in a subdirectory", "files/web-1.0.0.tgz", "/charts/files/web-1.0.0.tgz", func(h string) string { return h }},
		{"root-relative url", "/dl/web-1.0.0.tgz", "/dl/web-1.0.0.tgz", func(h string) string { return h }},
		{"index digest in upper case", "web-1.0.0.tgz", "/charts/web-1.0.0.tgz", strings.ToUpper},
		{"index digest with the sha256: prefix", "web-1.0.0.tgz", "/charts/web-1.0.0.tgz", func(h string) string { return "sha256:" + h }},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r := newFakeRepo(t)
			r.index = entry("web", "1.0.0", tc.digestFmt(hexSum(tgz)), tc.url)
			r.files[tc.path] = tgz
			pin := "sha256:" + hexSum(tgz)
			res, err := r.fetcher().Pull(context.Background(), r.pin("web"), "1.0.0", pin)
			if err != nil {
				t.Fatal(err)
			}
			if string(res.Archive) != string(tgz) || res.ArchiveDigest != pin || res.ManifestDigest != "" {
				t.Errorf("result: %+v", res)
			}
		})
	}
}

func TestRepoPullAbsoluteURL(t *testing.T) {
	r := newFakeRepo(t)
	r.index = entry("web", "1.0.0", hexSum(tgz), r.srv.URL+"/elsewhere/web.tgz")
	r.files["/elsewhere/web.tgz"] = tgz
	if _, err := r.fetcher().Pull(context.Background(), r.pin("web"), "1.0.0", "sha256:"+hexSum(tgz)); err != nil {
		t.Fatal(err)
	}
}

func refused(t *testing.T, err error, token string, contains ...string) {
	t.Helper()
	if err == nil {
		t.Fatal("expected a refusal")
	}
	re, ok := err.(*reason.Error)
	if !ok || re.Token != token {
		t.Fatalf("want reason %s, got %T %v", token, err, err)
	}
	for _, c := range contains {
		if !strings.Contains(err.Error(), c) {
			t.Errorf("error %q lacks %q", err, c)
		}
	}
}

func TestRepoPullAlteredBytesRefused(t *testing.T) {
	r := newFakeRepo(t)
	r.index = entry("web", "1.0.0", hexSum(tgz), "web-1.0.0.tgz")
	altered := append(append([]byte{}, tgz...), '!')
	r.files["/charts/web-1.0.0.tgz"] = altered
	pin := "sha256:" + hexSum(tgz)
	_, err := r.fetcher().Pull(context.Background(), r.pin("web"), "1.0.0", pin)
	refused(t, err, reason.DigestMoved, "hashes to sha256:"+hexSum(altered), "the pin is "+pin)
}

func TestRepoPullIndexDigestDisagreesWithPin(t *testing.T) {
	r := newFakeRepo(t)
	other := hexSum([]byte("another archive"))
	r.index = entry("web", "1.0.0", other, "web-1.0.0.tgz")
	r.files["/charts/web-1.0.0.tgz"] = tgz // the bytes match the pin; the index still disagrees, and that refuses
	pin := "sha256:" + hexSum(tgz)
	_, err := r.fetcher().Pull(context.Background(), r.pin("web"), "1.0.0", pin)
	refused(t, err, reason.DigestMoved, "sha256:"+other, "the pin is "+pin)
	if r.hits["/charts/web-1.0.0.tgz"] != 0 {
		t.Error("the archive was downloaded although the index disagrees with the pin")
	}
}

func TestRepoPullMissingVersionAndChart(t *testing.T) {
	r := newFakeRepo(t)
	r.index = entry("web", "1.0.0", hexSum(tgz), "web-1.0.0.tgz")
	_, err := r.fetcher().Pull(context.Background(), r.pin("web"), "2.0.0", "sha256:"+hexSum(tgz))
	refused(t, err, reason.PullDigestNotFound, "web version 2.0.0")
	_, err = r.fetcher().Pull(context.Background(), r.pin("api"), "1.0.0", "sha256:"+hexSum(tgz))
	refused(t, err, reason.PullDigestNotFound, "api version 1.0.0")
}

func TestRepoPullOversizeRefused(t *testing.T) {
	r := newFakeRepo(t)
	r.index = entry("web", "1.0.0", hexSum(tgz), "web-1.0.0.tgz")
	big := make([]byte, maxChartBytes+1)
	r.files["/charts/web-1.0.0.tgz"] = big
	_, err := r.fetcher().Pull(context.Background(), r.pin("web"), "1.0.0", "sha256:"+hexSum(tgz))
	refused(t, err, reason.NotAChart, "limit")
}

func TestRepoPullRefusesNonHTTPSArchive(t *testing.T) {
	r := newFakeRepo(t)
	r.index = entry("web", "1.0.0", hexSum(tgz), "http://example.com/web.tgz")
	_, err := r.fetcher().Pull(context.Background(), r.pin("web"), "1.0.0", "sha256:"+hexSum(tgz))
	refused(t, err, reason.NotAChart, "only https")
}

func TestRepoPullCredentialsNotSupported(t *testing.T) {
	r := newFakeRepo(t)
	r.codes["/charts/index.yaml"] = 401
	_, err := r.fetcher().Pull(context.Background(), r.pin("web"), "1.0.0", "sha256:"+hexSum(tgz))
	refused(t, err, reason.PullDigestNotFound, "private Helm repositories are not supported")
}

func TestRepoPullRetriesATransientFailure(t *testing.T) {
	r := newFakeRepo(t)
	r.codes["/charts/index.yaml"] = 503
	_, err := r.fetcher().Pull(context.Background(), r.pin("web"), "1.0.0", "sha256:"+hexSum(tgz))
	if err == nil || r.hits["/charts/index.yaml"] != attempts {
		t.Errorf("err %v, hits %d", err, r.hits["/charts/index.yaml"])
	}
}

func TestRepoPullRefusesAMalformedPin(t *testing.T) {
	r := newFakeRepo(t)
	for _, d := range []string{"", hexSum(tgz), "sha256:" + strings.ToUpper(hexSum(tgz)), "sha256:abc", "sha512:" + hexSum(tgz)} {
		if _, err := r.fetcher().Pull(context.Background(), r.pin("web"), "1.0.0", d); err == nil || !strings.Contains(err.Error(), "sha256:<64 lowercase hex>") {
			t.Errorf("pin %q: %v", d, err)
		}
	}
	if len(r.hits) != 0 {
		t.Error("the repository was contacted for a malformed pin")
	}
}

func TestRepoPullRefusesAPlainHTTPURL(t *testing.T) {
	_, err := (&RepoFetcher{}).Pull(context.Background(), "http://example.com/charts/web", "1.0.0", "sha256:"+hexSum(tgz))
	if err == nil || !strings.Contains(err.Error(), "not an https:// chart URL") {
		t.Errorf("%v", err)
	}
}

func TestRouter(t *testing.T) {
	var got []string
	mk := func(n string) Puller { return pullerFunc(func(u string) { got = append(got, n+" "+u) }) }
	r := Router{OCI: mk("oci"), Repo: mk("repo")}
	for _, u := range []string{"oci://h/p/c", "https://h/p/c"} {
		if _, err := r.Pull(context.Background(), u, "1.0.0", "d"); err != nil {
			t.Fatal(err)
		}
	}
	if strings.Join(got, ",") != "oci oci://h/p/c,repo https://h/p/c" {
		t.Errorf("%v", got)
	}
	for _, u := range []string{"http://h/p/c", "ftp://h/c", ""} {
		if _, err := r.Pull(context.Background(), u, "1.0.0", "d"); err == nil {
			t.Errorf("%q was routed", u)
		}
	}
}

type pullerFunc func(string)

func (f pullerFunc) Pull(_ context.Context, u, _, _ string) (*Result, error) {
	f(u)
	return &Result{}, nil
}
