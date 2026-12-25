package pull

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"

	"sigs.k8s.io/yaml"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/config"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/reason"
)

const (
	// maxIndexBytes bounds a repository's index.yaml. Large public indexes are a few MiB.
	maxIndexBytes = 32 << 20
	// repoRequestTimeout bounds one HTTP request, on top of the caller's context.
	repoRequestTimeout = 60 * time.Second
)

var archiveDigestRe = regexp.MustCompile(`^sha256:[0-9a-f]{64}$`)

// RepoFetcher implements Puller for a Helm repository pin: an https:// chart URL (<repository URL>/<chart name>), a
// version, and the sha256 of the .tgz. The pin is authoritative. The index only says where the archive is, and its digest
// must agree with the pin; the downloaded bytes are hashed and compared with the pin before anything reads them.
//
// It never sends a credential and never follows a redirect to anything but https.
// TODO: private Helm repositories (basic auth or a token) are not supported; a 401 or 403 is refused with an error that
// says so, there is no other path.
type RepoFetcher struct {
	// Client overrides the HTTP client (tests). Nil means a client with a 60 s timeout that follows redirects only
	// to https URLs.
	Client *http.Client
	// Sleep and Backoff pace the retries of a transient failure; time-based defaults if unset.
	Sleep   func(context.Context, time.Duration) error
	Backoff time.Duration
}

type indexFile struct {
	Entries map[string][]struct {
		Version string   `json:"version"`
		URLs    []string `json:"urls"`
		Digest  string   `json:"digest"`
	} `json:"entries"`
}

func (f *RepoFetcher) client() *http.Client {
	if f.Client != nil {
		return f.Client
	}
	return &http.Client{Timeout: repoRequestTimeout, CheckRedirect: HTTPSOnlyRedirect}
}

// HTTPSOnlyRedirect is the CheckRedirect of a client that may only follow https redirects, at most 5.
func HTTPSOnlyRedirect(req *http.Request, via []*http.Request) error {
	if req.URL.Scheme != "https" {
		return fmt.Errorf("redirect to %s refused: only https is followed", req.URL.Scheme)
	}
	if len(via) >= 5 {
		return errors.New("stopped after 5 redirects")
	}
	return nil
}

// Pull implements Puller. digest is the pin: sha256:<64 lowercase hex> of the .tgz.
func (f *RepoFetcher) Pull(ctx context.Context, chartURL, version, digest string) (*Result, error) {
	if !archiveDigestRe.MatchString(digest) {
		return nil, fmt.Errorf("pinned archive digest %q is not sha256:<64 lowercase hex>", digest)
	}
	base, err := config.RepoBase(chartURL)
	if err != nil {
		return nil, err
	}
	name := config.ChartName(chartURL)

	// 1. The index, to find the chart and version.
	indexURL := base + "/index.yaml"
	body, err := f.get(ctx, indexURL, maxIndexBytes)
	if err != nil {
		return nil, err
	}
	var idx indexFile
	if err := yaml.Unmarshal(body, &idx); err != nil {
		return nil, reason.NotChart(fmt.Errorf("%s is not a Helm repository index: %w", indexURL, err))
	}
	var urls []string
	var indexDigest string
	found := false
	for _, e := range idx.Entries[name] {
		if e.Version == version {
			urls, indexDigest, found = e.URLs, e.Digest, true
			break
		}
	}
	if !found {
		return nil, reason.NotFound(fmt.Errorf("%s has no chart %s version %s", indexURL, name, version))
	}
	if len(urls) == 0 {
		return nil, reason.NotChart(fmt.Errorf("%s lists no url for %s %s", indexURL, name, version))
	}

	// 2. The index's own digest must name the pinned archive. The pin stays authoritative: a disagreement is a refusal,
	// never an adoption of the index's value. The index renders the digest as bare hex.
	if got := "sha256:" + strings.ToLower(strings.TrimPrefix(indexDigest, "sha256:")); got != digest {
		return nil, reason.Moved(fmt.Errorf("index %s lists %s %s with digest %s, the pin is %s", indexURL, name, version, got, digest))
	}

	// 3. The archive, from the entry's url (relative to the repository URL when it is not absolute).
	archiveURL, err := resolve(base, urls[0])
	if err != nil {
		return nil, reason.NotChart(err)
	}
	archive, err := f.get(ctx, archiveURL, maxChartBytes)
	if err != nil {
		return nil, err
	}

	// 4. The bytes against the pin, before anything untars or renders them.
	sum := sha256.Sum256(archive)
	if got := "sha256:" + hex.EncodeToString(sum[:]); got != digest {
		return nil, reason.Moved(fmt.Errorf("archive %s hashes to %s, the pin is %s", archiveURL, got, digest))
	}
	return &Result{Archive: archive, ArchiveDigest: digest}, nil
}

// resolve returns the https URL of an index entry's url against the repository URL.
func resolve(base, ref string) (string, error) {
	r, err := url.Parse(ref)
	if err != nil {
		return "", fmt.Errorf("index url %q: %w", ref, err)
	}
	b, err := url.Parse(base + "/")
	if err != nil {
		return "", err
	}
	u := b.ResolveReference(r)
	if u.Scheme != "https" || u.Host == "" || u.User != nil {
		return "", fmt.Errorf("index url %q resolves to %q: only https URLs without credentials are fetched", ref, u.Redacted())
	}
	return u.String(), nil
}

// get fetches u, retrying a transient failure; the body is capped at limit.
func (f *RepoFetcher) get(ctx context.Context, u string, limit int64) ([]byte, error) {
	var out []byte
	err := retry(ctx, f.Sleep, f.Backoff, func() (bool, error) {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
		if err != nil {
			return false, err
		}
		resp, err := f.client().Do(req)
		if err != nil {
			return true, err
		}
		defer resp.Body.Close()
		switch {
		case resp.StatusCode == 404:
			return false, reason.NotFound(fmt.Errorf("GET %s: HTTP 404", u))
		case resp.StatusCode == 401 || resp.StatusCode == 403:
			return false, reason.NotFound(fmt.Errorf("GET %s: HTTP %d: the repository wants credentials, and private Helm repositories are not supported yet", u, resp.StatusCode))
		case resp.StatusCode == 200:
			if resp.ContentLength > limit {
				return false, reason.NotChart(fmt.Errorf("GET %s: %d bytes is over the %d byte limit", u, resp.ContentLength, limit))
			}
			b, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
			if err != nil {
				return true, err
			}
			if int64(len(b)) > limit {
				return false, reason.NotChart(fmt.Errorf("GET %s: body is over the %d byte limit", u, limit))
			}
			out = b
			return false, nil
		case resp.StatusCode == 429 || resp.StatusCode >= 500:
			return true, fmt.Errorf("GET %s: HTTP %d", u, resp.StatusCode)
		default:
			return false, fmt.Errorf("GET %s: HTTP %d", u, resp.StatusCode)
		}
	})
	return out, err
}

// Router sends a pin to the puller of its shape: oci:// to OCI, https:// to Repo. Any other URL is refused.
type Router struct {
	OCI  Puller
	Repo Puller
}

// Pull implements Puller.
func (r Router) Pull(ctx context.Context, chartURL, version, digest string) (*Result, error) {
	switch config.Shape(chartURL) {
	case config.ShapeOCI:
		return r.OCI.Pull(ctx, chartURL, version, digest)
	case config.ShapeRepo:
		return r.Repo.Pull(ctx, chartURL, version, digest)
	}
	return nil, fmt.Errorf("chart URL %q is neither oci:// nor https://", chartURL)
}
