// Package pull fetches a Helm chart from an OCI registry by digest, anonymously, and proves that what arrived is
// what the digest names (design step 1). It never sends a credential, never resolves a tag to decide what to
// install, and refuses on any difference.
package pull

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/google/go-containerregistry/pkg/authn"
	"github.com/google/go-containerregistry/pkg/name"
	"github.com/google/go-containerregistry/pkg/v1/remote/transport"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/config"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/reason"
)

const (
	// ChartConfigMediaType and ChartLayerMediaType are the media types of a Helm chart in OCI.
	ChartConfigMediaType = "application/vnd.cncf.helm.config.v1+json"
	ChartLayerMediaType  = "application/vnd.cncf.helm.chart.content.v1.tar+gzip"

	maxManifestBytes = 1 << 20
	// maxChartBytes bounds the chart layer held in memory. A blueprint chart is a few hundred KiB.
	maxChartBytes = 64 << 20

	attempts = 4 // one try and three retries
)

var acceptManifests = strings.Join([]string{
	"application/vnd.oci.image.manifest.v1+json",
	"application/vnd.docker.distribution.manifest.v2+json",
}, ", ")

// Result is a chart that passed step 1.
type Result struct {
	Archive []byte // the chart archive (.tgz), verified against its digest
	// ArchiveDigest is the sha256 of Archive, sha256:<64 hex>. For an OCI pin it is the layer digest; for a Helm
	// repository pin it is the digest the pin names.
	ArchiveDigest string
	// ManifestDigest is the OCI manifest digest; empty for a Helm repository pin, which has no manifest.
	ManifestDigest string
	LayerDigest    string
	// TagResolvedTo is the digest the version tag resolved to, which equals ManifestDigest. Empty if the registry
	// holds no such tag (not drift: some registries collect tags).
	TagResolvedTo string
}

// Puller pulls a chart by digest. Fetcher is the real one.
type Puller interface {
	Pull(ctx context.Context, chartURL, version, digest string) (*Result, error)
}

// Fetcher implements Puller against an OCI registry over the distribution API.
type Fetcher struct {
	// PlainHTTP lists the registry hosts that may be reached without TLS. Any other host that would resolve to
	// plain HTTP is refused.
	PlainHTTP []string
	// Base is the HTTP transport under the registry's token handling; http.DefaultTransport if nil.
	Base http.RoundTripper
	// Sleep and Backoff pace the retries; time-based defaults if unset.
	Sleep   func(context.Context, time.Duration) error
	Backoff time.Duration
}

// errAbsent marks an answer that means "that digest is not there for an anonymous client": 404, 401 and 403. An
// anonymous client cannot tell an absent package from a private one (ghcr answers 401 or 404 for both).
var errAbsent = errors.New("not found for an anonymous client")

type manifest struct {
	SchemaVersion int    `json:"schemaVersion"`
	MediaType     string `json:"mediaType"`
	Config        struct {
		MediaType string `json:"mediaType"`
	} `json:"config"`
	Layers []struct {
		MediaType string `json:"mediaType"`
		Digest    string `json:"digest"`
		Size      int64  `json:"size"`
	} `json:"layers"`
}

// Pull implements Puller. Errors: *reason.Error for a statement about the chart (digest-not-found, digest-moved,
// not-a-chart for a wrong shape); any other error is a transient or platform fault.
func (f *Fetcher) Pull(ctx context.Context, chartURL, version, digest string) (*Result, error) {
	repoStr, err := config.RepositoryOf(chartURL)
	if err != nil {
		return nil, err
	}
	var opts []name.Option
	host := repoStr[:strings.Index(repoStr, "/")]
	plain := f.allowsPlain(host)
	if plain {
		opts = append(opts, name.Insecure)
	}
	repo, err := name.NewRepository(repoStr, opts...)
	if err != nil {
		return nil, fmt.Errorf("chart repository: %w", err)
	}
	if repo.Scheme() == "http" && !plain {
		return nil, fmt.Errorf("registry %s would be reached over plain HTTP and is not in PLAIN_HTTP_REGISTRIES", host)
	}
	base := f.Base
	if base == nil {
		base = http.DefaultTransport
	}
	rt, err := transport.NewWithContext(ctx, repo.Registry, authn.Anonymous, base, []string{repo.Scope(transport.PullScope)})
	if err != nil {
		var te *transport.Error
		if errors.As(err, &te) && (te.StatusCode == 401 || te.StatusCode == 403 || te.StatusCode == 404) {
			return nil, reason.NotFound(err)
		}
		return nil, fmt.Errorf("registry %s: %w", repo.RegistryStr(), err)
	}
	c := &client{http: &http.Client{Transport: rt}, scheme: repo.Scheme(), host: repo.RegistryStr(), repo: repo.RepositoryStr(), f: f}

	// 1. The manifest by digest.
	body, _, err := c.get(ctx, "manifests/"+digest, acceptManifests, maxManifestBytes)
	if errors.Is(err, errAbsent) {
		return nil, reason.NotFound(err)
	}
	if err != nil {
		return nil, err
	}
	// 2. The manifest bytes must hash to the digest asked for.
	if got := sum(body); got != digest {
		return nil, reason.Moved(fmt.Errorf("manifest %s hashes to %s", digest, got))
	}
	// 3. Exactly one chart layer, then the layer bytes against its own descriptor.
	var m manifest
	if err := json.Unmarshal(body, &m); err != nil {
		return nil, reason.NotChart(fmt.Errorf("manifest is not JSON: %w", err))
	}
	if m.Config.MediaType != ChartConfigMediaType || len(m.Layers) != 1 || m.Layers[0].MediaType != ChartLayerMediaType {
		return nil, reason.NotChart(errors.New("the manifest is not a single-layer Helm chart"))
	}
	layer := m.Layers[0]
	if layer.Size <= 0 || layer.Size > maxChartBytes {
		return nil, reason.NotChart(fmt.Errorf("chart layer size %d is outside 1..%d bytes", layer.Size, maxChartBytes))
	}
	archive, _, err := c.get(ctx, "blobs/"+layer.Digest, "", maxChartBytes)
	if errors.Is(err, errAbsent) {
		return nil, reason.NotFound(err)
	}
	if err != nil {
		return nil, err
	}
	if got := sum(archive); got != layer.Digest {
		return nil, reason.Moved(fmt.Errorf("chart layer %s hashes to %s", layer.Digest, got))
	}
	// 4. Tag drift. Helm turns '+' into '_' in a tag.
	res := &Result{Archive: archive, ArchiveDigest: layer.Digest, ManifestDigest: digest, LayerDigest: layer.Digest}
	tag := strings.ReplaceAll(version, "+", "_")
	resolved, err := c.resolveTag(ctx, tag)
	if err != nil {
		return nil, err
	}
	if resolved != "" && resolved != digest {
		return nil, reason.Moved(fmt.Errorf("tag %s now resolves to %s", tag, resolved))
	}
	res.TagResolvedTo = resolved
	return res, nil
}

func (f *Fetcher) allowsPlain(host string) bool {
	for _, h := range f.PlainHTTP {
		if h == host {
			return true
		}
	}
	return false
}

type client struct {
	http   *http.Client
	scheme string
	host   string
	repo   string
	f      *Fetcher
}

func (c *client) url(path string) string {
	return fmt.Sprintf("%s://%s/v2/%s/%s", c.scheme, c.host, c.repo, path)
}

// resolveTag returns the digest the tag points at, "" if there is no such tag.
func (c *client) resolveTag(ctx context.Context, tag string) (string, error) {
	var out string
	err := c.retry(ctx, func() (bool, error) {
		req, err := http.NewRequestWithContext(ctx, http.MethodHead, c.url("manifests/"+tag), nil)
		if err != nil {
			return false, err
		}
		req.Header.Set("Accept", acceptManifests)
		resp, err := c.http.Do(req)
		if err != nil {
			return true, err
		}
		defer resp.Body.Close()
		switch {
		case resp.StatusCode == 404 || resp.StatusCode == 401 || resp.StatusCode == 403:
			return false, nil
		case resp.StatusCode == 200:
			if d := resp.Header.Get("Docker-Content-Digest"); d != "" {
				out = d
				return false, nil
			}
			// No digest header: read the manifest and hash it.
			body, _, err := c.get(ctx, "manifests/"+tag, acceptManifests, maxManifestBytes)
			if errors.Is(err, errAbsent) {
				return false, nil
			}
			if err != nil {
				return false, err
			}
			out = sum(body)
			return false, nil
		case resp.StatusCode == 429 || resp.StatusCode >= 500:
			return true, fmt.Errorf("HEAD %s: HTTP %d", tag, resp.StatusCode)
		default:
			return false, fmt.Errorf("HEAD %s: HTTP %d", tag, resp.StatusCode)
		}
	})
	return out, err
}

// get fetches path, retrying a transient failure. 404, 401 and 403 are errAbsent; the body is capped at limit.
func (c *client) get(ctx context.Context, path, accept string, limit int64) ([]byte, http.Header, error) {
	var body []byte
	var hdr http.Header
	err := c.retry(ctx, func() (bool, error) {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.url(path), nil)
		if err != nil {
			return false, err
		}
		if accept != "" {
			req.Header.Set("Accept", accept)
		}
		resp, err := c.http.Do(req)
		if err != nil {
			var te *transport.Error
			if errors.As(err, &te) && (te.StatusCode == 401 || te.StatusCode == 403 || te.StatusCode == 404) {
				return false, errAbsent
			}
			return true, err
		}
		defer resp.Body.Close()
		switch {
		case resp.StatusCode == 404 || resp.StatusCode == 401 || resp.StatusCode == 403:
			return false, errAbsent
		case resp.StatusCode == 200:
			b, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
			if err != nil {
				return true, err
			}
			if int64(len(b)) > limit {
				return false, fmt.Errorf("GET %s: body over %d bytes", path, limit)
			}
			body, hdr = b, resp.Header
			return false, nil
		case resp.StatusCode == 429 || resp.StatusCode >= 500:
			return true, fmt.Errorf("GET %s: HTTP %d", path, resp.StatusCode)
		default:
			return false, fmt.Errorf("GET %s: HTTP %d", path, resp.StatusCode)
		}
	})
	return body, hdr, err
}

// retry runs fn up to attempts times while it reports a transient failure.
func (c *client) retry(ctx context.Context, fn func() (retry bool, err error)) error {
	return retry(ctx, c.f.Sleep, c.f.Backoff, fn)
}

func retry(ctx context.Context, sleep func(context.Context, time.Duration) error, backoff time.Duration, fn func() (bool, error)) error {
	if sleep == nil {
		sleep = func(ctx context.Context, d time.Duration) error {
			t := time.NewTimer(d)
			defer t.Stop()
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-t.C:
				return nil
			}
		}
	}
	if backoff == 0 {
		backoff = time.Second
	}
	var err error
	for i := 0; i < attempts; i++ {
		var again bool
		if again, err = fn(); err == nil || !again {
			return err
		}
		if i < attempts-1 {
			if serr := sleep(ctx, backoff<<i); serr != nil {
				return serr
			}
		}
	}
	return fmt.Errorf("after %d attempts: %w", attempts, err)
}

func sum(b []byte) string {
	h := sha256.Sum256(b)
	return "sha256:" + hex.EncodeToString(h[:])
}

// Sum is the OCI digest of b.
func Sum(b []byte) string { return sum(b) }
