package pull

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/reason"
)

// fakeRegistry is a minimal OCI distribution server for one repository, with the faults the runner must tell apart.
type fakeRegistry struct {
	t     *testing.T
	srv   *httptest.Server
	mu    sync.Mutex
	blobs map[string][]byte // digest -> bytes served
	tags  map[string]string // tag -> manifest digest
	// manifests by digest. A test overrides what is SERVED for a digest through servedManifest.
	manifests      map[string][]byte
	servedManifest map[string][]byte
	status         map[string][]int // path suffix -> statuses to return, consumed one per request, then normal
	hits           map[string]int
	noDigestHeader bool
}

func newFakeRegistry(t *testing.T) *fakeRegistry {
	r := &fakeRegistry{t: t, blobs: map[string][]byte{}, tags: map[string]string{}, manifests: map[string][]byte{},
		servedManifest: map[string][]byte{}, status: map[string][]int{}, hits: map[string]int{}}
	r.srv = httptest.NewServer(http.HandlerFunc(r.handle))
	t.Cleanup(r.srv.Close)
	return r
}

func (r *fakeRegistry) host() string { return strings.TrimPrefix(r.srv.URL, "http://") }

func (r *fakeRegistry) url(chart string) string { return "oci://" + r.host() + "/charts/" + chart }

func (r *fakeRegistry) handle(w http.ResponseWriter, req *http.Request) {
	r.mu.Lock()
	defer r.mu.Unlock()
	p := req.URL.Path
	if p == "/v2/" || p == "/v2" {
		w.WriteHeader(200)
		return
	}
	const pfx = "/v2/charts/web/"
	if !strings.HasPrefix(p, pfx) {
		w.WriteHeader(404)
		return
	}
	rest := strings.TrimPrefix(p, pfx)
	r.hits[req.Method+" "+rest]++
	if st := r.status[rest]; len(st) > 0 {
		r.status[rest] = st[1:]
		if st[0] != 200 {
			w.WriteHeader(st[0])
			return
		}
	}
	switch {
	case strings.HasPrefix(rest, "blobs/"):
		b, ok := r.blobs[strings.TrimPrefix(rest, "blobs/")]
		if !ok {
			w.WriteHeader(404)
			return
		}
		w.Write(b)
	case strings.HasPrefix(rest, "manifests/"):
		ref := strings.TrimPrefix(rest, "manifests/")
		d := ref
		if dd, ok := r.tags[ref]; ok {
			d = dd
		}
		body, ok := r.manifests[d]
		if !ok {
			w.WriteHeader(404)
			return
		}
		if s, ok := r.servedManifest[ref]; ok {
			body = s
		}
		if !r.noDigestHeader || req.Method == http.MethodGet {
			if !r.noDigestHeader {
				w.Header().Set("Docker-Content-Digest", d)
			}
		}
		w.Header().Set("Content-Type", "application/vnd.oci.image.manifest.v1+json")
		if req.Method == http.MethodHead {
			w.Header().Set("Content-Length", fmt.Sprint(len(body)))
			return
		}
		w.Write(body)
	default:
		w.WriteHeader(404)
	}
}

// push stores a single-layer chart and returns the manifest digest and the layer bytes.
func (r *fakeRegistry) push(layer []byte, tag string) (manifestDigest string) {
	ld := Sum(layer)
	r.blobs[ld] = layer
	m := map[string]any{
		"schemaVersion": 2, "mediaType": "application/vnd.oci.image.manifest.v1+json",
		"config": map[string]any{"mediaType": ChartConfigMediaType, "digest": Sum([]byte("{}")), "size": 2},
		"layers": []any{map[string]any{"mediaType": ChartLayerMediaType, "digest": ld, "size": len(layer)}},
	}
	return r.pushManifest(m, tag)
}

func (r *fakeRegistry) pushManifest(m map[string]any, tag string) string {
	body, _ := json.Marshal(m)
	d := Sum(body)
	r.manifests[d] = body
	if tag != "" {
		r.tags[tag] = d
	}
	return d
}

func (r *fakeRegistry) fetcher() *Fetcher {
	return &Fetcher{PlainHTTP: []string{r.host()}, Sleep: func(context.Context, time.Duration) error { return nil }}
}

func wantReason(t *testing.T, err error, token string) {
	t.Helper()
	var re *reason.Error
	if !errors.As(err, &re) {
		t.Fatalf("err = %v, want reason %q", err, token)
	}
	if re.Token != token {
		t.Fatalf("reason = %q, want %q", re.Token, token)
	}
}

var chartBytes = []byte("not really a tarball; step 1 only checks bytes")

func TestPullVerifiesManifestLayerAndTag(t *testing.T) {
	r := newFakeRegistry(t)
	d := r.push(chartBytes, "1.4.2")
	res, err := r.fetcher().Pull(context.Background(), r.url("web"), "1.4.2", d)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(res.Archive, chartBytes) || res.ManifestDigest != d || res.LayerDigest != Sum(chartBytes) || res.TagResolvedTo != d {
		t.Fatalf("bad result %+v", res)
	}
	// The manifest was fetched by digest, never by tag, and the tag only with HEAD.
	if r.hits["GET manifests/1.4.2"] != 0 {
		t.Error("the tag was fetched with GET")
	}
}

func TestPullTagWithoutDigestHeaderIsHashed(t *testing.T) {
	r := newFakeRegistry(t)
	r.noDigestHeader = true
	d := r.push(chartBytes, "1.4.2")
	res, err := r.fetcher().Pull(context.Background(), r.url("web"), "1.4.2", d)
	if err != nil || res.TagResolvedTo != d {
		t.Fatalf("res=%+v err=%v", res, err)
	}
}

func TestPullRefusals(t *testing.T) {
	other := []byte("a different chart")
	cases := []struct {
		name  string
		setup func(r *fakeRegistry) (version, digest string)
		want  string
	}{
		{"digest never pushed", func(r *fakeRegistry) (string, string) {
			r.push(chartBytes, "1.4.2")
			return "1.4.2", "sha256:" + strings.Repeat("0", 64)
		}, reason.PullDigestNotFound},
		{"registry answers 401 for the digest", func(r *fakeRegistry) (string, string) {
			d := r.push(chartBytes, "1.4.2")
			r.status["manifests/"+d] = []int{401}
			return "1.4.2", d
		}, reason.PullDigestNotFound},
		{"registry answers 403 for the digest", func(r *fakeRegistry) (string, string) {
			d := r.push(chartBytes, "1.4.2")
			r.status["manifests/"+d] = []int{403}
			return "1.4.2", d
		}, reason.PullDigestNotFound},
		{"layer blob missing", func(r *fakeRegistry) (string, string) {
			d := r.push(chartBytes, "1.4.2")
			delete(r.blobs, Sum(chartBytes))
			return "1.4.2", d
		}, reason.PullDigestNotFound},
		{"registry serves other manifest bytes for the digest", func(r *fakeRegistry) (string, string) {
			d := r.push(chartBytes, "1.4.2")
			r.servedManifest[d] = []byte(`{"schemaVersion":2}`)
			return "1.4.2", d
		}, reason.DigestMoved},
		{"registry serves other layer bytes for the layer digest", func(r *fakeRegistry) (string, string) {
			d := r.push(chartBytes, "1.4.2")
			r.blobs[Sum(chartBytes)] = other
			return "1.4.2", d
		}, reason.DigestMoved},
		{"the tag was re-pushed to another chart", func(r *fakeRegistry) (string, string) {
			d := r.push(chartBytes, "1.4.2")
			r.push(other, "1.4.2")
			return "1.4.2", d
		}, reason.DigestMoved},
		{"two layers", func(r *fakeRegistry) (string, string) {
			ld := Sum(chartBytes)
			r.blobs[ld] = chartBytes
			l := map[string]any{"mediaType": ChartLayerMediaType, "digest": ld, "size": len(chartBytes)}
			return "1.4.2", r.pushManifest(map[string]any{
				"config": map[string]any{"mediaType": ChartConfigMediaType},
				"layers": []any{l, l},
			}, "1.4.2")
		}, reason.NameMismatch},
		{"not a helm chart (image config)", func(r *fakeRegistry) (string, string) {
			ld := Sum(chartBytes)
			r.blobs[ld] = chartBytes
			return "1.4.2", r.pushManifest(map[string]any{
				"config": map[string]any{"mediaType": "application/vnd.oci.image.config.v1+json"},
				"layers": []any{map[string]any{"mediaType": "application/vnd.oci.image.layer.v1.tar+gzip", "digest": ld, "size": len(chartBytes)}},
			}, "1.4.2")
		}, reason.NameMismatch},
		{"manifest is not JSON", func(r *fakeRegistry) (string, string) {
			body := []byte("<html>")
			d := Sum(body)
			r.manifests[d] = body
			return "1.4.2", d
		}, reason.NameMismatch},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			r := newFakeRegistry(t)
			v, d := c.setup(r)
			_, err := r.fetcher().Pull(context.Background(), r.url("web"), v, d)
			wantReason(t, err, c.want)
		})
	}
}

func TestPullMissingTagIsNotDrift(t *testing.T) {
	r := newFakeRegistry(t)
	d := r.push(chartBytes, "") // no tag at all
	res, err := r.fetcher().Pull(context.Background(), r.url("web"), "1.4.2", d)
	if err != nil {
		t.Fatal(err)
	}
	if res.TagResolvedTo != "" {
		t.Errorf("TagResolvedTo = %q", res.TagResolvedTo)
	}
}

func TestPullPlusInVersionIsAnUnderscoreTag(t *testing.T) {
	r := newFakeRegistry(t)
	d := r.push(chartBytes, "1.4.2_build5")
	res, err := r.fetcher().Pull(context.Background(), r.url("web"), "1.4.2+build5", d)
	if err != nil || res.TagResolvedTo != d {
		t.Fatalf("res=%+v err=%v", res, err)
	}
}

func TestPullRetriesTransientFaults(t *testing.T) {
	r := newFakeRegistry(t)
	d := r.push(chartBytes, "1.4.2")
	r.status["manifests/"+d] = []int{500, 503, 429}
	res, err := r.fetcher().Pull(context.Background(), r.url("web"), "1.4.2", d)
	if err != nil || res.ManifestDigest != d {
		t.Fatalf("res=%+v err=%v", res, err)
	}
	if n := r.hits["GET manifests/"+d]; n != 4 {
		t.Errorf("manifest fetched %d times, want 4", n)
	}
}

func TestPullPersistentFaultIsNotAStatementAboutTheChart(t *testing.T) {
	for _, code := range []int{500, 429} {
		r := newFakeRegistry(t)
		d := r.push(chartBytes, "1.4.2")
		r.status["manifests/"+d] = []int{code, code, code, code, code}
		_, err := r.fetcher().Pull(context.Background(), r.url("web"), "1.4.2", d)
		var re *reason.Error
		if err == nil || errors.As(err, &re) {
			t.Fatalf("HTTP %d: err = %v, want a plain (internal) error", code, err)
		}
		if n := r.hits["GET manifests/"+d]; n != 4 {
			t.Errorf("HTTP %d: %d attempts, want 4", code, n)
		}
	}
}

func TestPullOtherStatusIsInternal(t *testing.T) {
	r := newFakeRegistry(t)
	d := r.push(chartBytes, "1.4.2")
	r.status["manifests/"+d] = []int{418}
	_, err := r.fetcher().Pull(context.Background(), r.url("web"), "1.4.2", d)
	var re *reason.Error
	if err == nil || errors.As(err, &re) {
		t.Fatalf("err = %v", err)
	}
}

func TestPullRefusesUnlistedPlainHTTPRegistry(t *testing.T) {
	r := newFakeRegistry(t)
	d := r.push(chartBytes, "1.4.2")
	f := &Fetcher{Sleep: func(context.Context, time.Duration) error { return nil }}
	_, err := f.Pull(context.Background(), r.url("web"), "1.4.2", d)
	if err == nil || !strings.Contains(err.Error(), "PLAIN_HTTP_REGISTRIES") {
		t.Fatalf("err = %v", err)
	}
}

func TestPullRespectsContext(t *testing.T) {
	r := newFakeRegistry(t)
	d := r.push(chartBytes, "1.4.2")
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := r.fetcher().Pull(ctx, r.url("web"), "1.4.2", d); err == nil {
		t.Fatal("expected an error")
	}
}

func TestPullBadURL(t *testing.T) {
	if _, err := (&Fetcher{}).Pull(context.Background(), "https://x/y", "1.0.0", "sha256:"+strings.Repeat("0", 64)); err == nil {
		t.Fatal("expected an error")
	}
}

func TestSum(t *testing.T) {
	// sha256 of the empty input.
	if Sum(nil) != "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" {
		t.Fatal("wrong digest")
	}
}
