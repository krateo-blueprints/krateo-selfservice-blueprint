// Package helmx is the runner's use of the Helm SDK: live capabilities, the render engine with a live lookup
// function, and the install itself. Helm's own readiness waiting is not used (its failure does not name the workload
// the reason token must carry); the runner's readiness package does that.
package helmx

import (
	"context"
	"encoding/json"
	"fmt"
	"time"

	"helm.sh/helm/v3/pkg/action"
	"helm.sh/helm/v3/pkg/chart"
	"helm.sh/helm/v3/pkg/chartutil"
	"helm.sh/helm/v3/pkg/engine"
	"k8s.io/cli-runtime/pkg/genericclioptions"
	"k8s.io/client-go/discovery"
	"k8s.io/client-go/rest"
)

// InstallRequest is one `helm install` into the run namespace.
type InstallRequest struct {
	Chart     *chart.Chart
	Release   string
	Namespace string
	// Values are what Helm merges over the chart's defaults (Values.User of the chart package).
	Values  map[string]any
	Timeout time.Duration
}

// Installer installs a chart. Real is the production one.
type Installer interface {
	// DryRun is `helm install --dry-run=server`: it builds every object against the API server's discovery and
	// reports what the server would not accept (a kind whose CRD is absent), without writing.
	DryRun(ctx context.Context, r InstallRequest) error
	// Install is `helm install` with no wait, CRDs skipped (a crds/ directory was refused before).
	Install(ctx context.Context, r InstallRequest) error
}

// Real installs through the Helm SDK with release records in Secrets of the run namespace.
type Real struct {
	// Config returns an initialised action.Configuration for namespace.
	Config func(namespace string) (*action.Configuration, error)
}

func (h Real) DryRun(ctx context.Context, r InstallRequest) error {
	return h.run(ctx, r, true)
}

func (h Real) Install(ctx context.Context, r InstallRequest) error {
	return h.run(ctx, r, false)
}

func (h Real) run(ctx context.Context, r InstallRequest, dry bool) error {
	cfg, err := h.Config(r.Namespace)
	if err != nil {
		return err
	}
	in := action.NewInstall(cfg)
	in.ReleaseName = r.Release
	in.Namespace = r.Namespace
	in.CreateNamespace = false
	in.SkipCRDs = true
	in.Timeout = r.Timeout
	// Hooks are always waited for by Helm. The release itself is not: readiness is the runner's.
	in.Wait = false
	in.WaitForJobs = true
	in.Atomic = false
	if dry {
		in.DryRun = true
		in.DryRunOption = "server"
	}
	// The chart is reloaded by the caller for each run: Install processes its dependencies in place.
	vals, err := copyMap(r.Values)
	if err != nil {
		return err
	}
	_, err = in.RunWithContext(ctx, r.Chart, vals)
	return err
}

func copyMap(m map[string]any) (map[string]any, error) {
	b, err := json.Marshal(m)
	if err != nil {
		return nil, err
	}
	out := map[string]any{}
	if err := json.Unmarshal(b, &out); err != nil {
		return nil, err
	}
	return out, nil
}

// Cluster is the runner's view of the API server's discovery.
type Cluster struct {
	Getter genericclioptions.RESTClientGetter
}

// Discovery returns the discovery client.
func (c Cluster) Discovery() (discovery.CachedDiscoveryInterface, error) {
	dc, err := c.Getter.ToDiscoveryClient()
	if err != nil {
		return nil, fmt.Errorf("discovery client: %w", err)
	}
	dc.Invalidate()
	return dc, nil
}

// Capabilities are what the cluster serves, as Helm's `.Capabilities`.
func (c Cluster) Capabilities() (*chartutil.Capabilities, error) {
	dc, err := c.Discovery()
	if err != nil {
		return nil, err
	}
	return CapabilitiesFrom(dc)
}

// CapabilitiesFrom builds Helm capabilities from a discovery client.
func CapabilitiesFrom(dc discovery.DiscoveryInterface) (*chartutil.Capabilities, error) {
	v, err := dc.ServerVersion()
	if err != nil {
		return nil, fmt.Errorf("server version: %w", err)
	}
	set, err := action.GetVersionSet(dc)
	if err != nil && !discovery.IsGroupDiscoveryFailedError(err) {
		return nil, err
	}
	return &chartutil.Capabilities{
		APIVersions: set,
		KubeVersion: chartutil.KubeVersion{Version: v.GitVersion, Major: v.Major, Minor: v.Minor},
		HelmVersion: chartutil.DefaultCapabilities.HelmVersion,
	}, nil
}

// RenderFunc is the Helm engine with `lookup` enabled against the API server under the runner's own, namespaced,
// credentials: it cannot read outside the run namespace.
func RenderFunc(cfg *rest.Config) func(*chart.Chart, chartutil.Values) (map[string]string, error) {
	return func(c *chart.Chart, v chartutil.Values) (map[string]string, error) {
		return engine.New(cfg).Render(c, v)
	}
}

// OfflineRenderFunc is the Helm engine without a cluster (lookup returns nothing). For tests.
func OfflineRenderFunc() func(*chart.Chart, chartutil.Values) (map[string]string, error) {
	return func(c *chart.Chart, v chartutil.Values) (map[string]string, error) {
		return engine.Engine{}.Render(c, v)
	}
}
