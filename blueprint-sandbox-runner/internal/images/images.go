// Package images lists the container images a render references and probes them anonymously (design step 2.5). The
// probe is advisory: an anonymous client cannot see a private registry the nodes may pull from, and the closed
// reason list has no token for it. A pod that then cannot pull is caught by the readiness rule.
package images

import (
	"context"
	"sort"
	"time"

	"github.com/google/go-containerregistry/pkg/authn"
	"github.com/google/go-containerregistry/pkg/name"
	"github.com/google/go-containerregistry/pkg/v1/remote"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/chart"
)

// Probe is what the anonymous HEAD of one image reference answered.
type Probe struct {
	Ref    string `json:"ref"`
	Digest string `json:"resolvedDigest,omitempty"`
	Error  string `json:"error,omitempty"`
}

// perImageTimeout bounds one HEAD.
const perImageTimeout = 10 * time.Second

// podSpecPaths are where a kind carries a pod spec.
var podSpecPaths = map[string][]string{
	"Pod":         {"spec"},
	"Deployment":  {"spec", "template", "spec"},
	"StatefulSet": {"spec", "template", "spec"},
	"DaemonSet":   {"spec", "template", "spec"},
	"ReplicaSet":  {"spec", "template", "spec"},
	"Job":         {"spec", "template", "spec"},
	"CronJob":     {"spec", "jobTemplate", "spec", "template", "spec"},
}

// Collect returns the sorted, de-duplicated image references of every pod template in ms.
func Collect(ms []chart.Manifest) []string {
	seen := map[string]bool{}
	for _, m := range ms {
		kind, _ := m.Raw["kind"].(string)
		path, ok := podSpecPaths[kind]
		if !ok {
			continue
		}
		var cur any = m.Raw
		for _, p := range path {
			mm, _ := cur.(map[string]any)
			cur = mm[p]
		}
		spec, _ := cur.(map[string]any)
		for _, list := range []string{"containers", "initContainers", "ephemeralContainers"} {
			items, _ := spec[list].([]any)
			for _, it := range items {
				c, _ := it.(map[string]any)
				if img, _ := c["image"].(string); img != "" {
					seen[img] = true
				}
			}
		}
	}
	out := make([]string, 0, len(seen))
	for s := range seen {
		out = append(out, s)
	}
	sort.Strings(out)
	return out
}

// Prober resolves image references. The real one is HEAD over the registry API.
type Prober func(ctx context.Context, refs []string) []Probe

// Anonymous returns a Prober that sends no credential. A registry host that would be reached over plain HTTP is
// probed only if it is in plainHTTP.
func Anonymous(plainHTTP []string) Prober {
	allowed := map[string]bool{}
	for _, h := range plainHTTP {
		allowed[h] = true
	}
	return func(ctx context.Context, refs []string) []Probe {
		out := make([]Probe, 0, len(refs))
		for _, r := range refs {
			p := Probe{Ref: r}
			var opts []name.Option
			if ref, err := name.ParseReference(r); err == nil && allowed[ref.Context().RegistryStr()] {
				opts = append(opts, name.Insecure)
			}
			ref, err := name.ParseReference(r, opts...)
			switch {
			case err != nil:
				p.Error = "unparseable reference"
			case ref.Context().Scheme() == "http" && !allowed[ref.Context().RegistryStr()]:
				p.Error = "plain HTTP registry not probed"
			default:
				cctx, cancel := context.WithTimeout(ctx, perImageTimeout)
				d, err := remote.Head(ref, remote.WithContext(cctx), remote.WithAuth(authn.Anonymous))
				cancel()
				if err != nil {
					p.Error = err.Error()
				} else {
					p.Digest = d.Digest.String()
				}
			}
			out = append(out, p)
		}
		return out
	}
}
