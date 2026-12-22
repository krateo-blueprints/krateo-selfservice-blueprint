// Package chart opens a pulled chart, checks what it is (design step 2.1), builds its sandbox values (2.2) and
// renders it with the Helm engine (2.3). Nothing here writes to the cluster.
package chart

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"path"
	"sort"
	"strings"

	"helm.sh/helm/v3/pkg/chart"
	"helm.sh/helm/v3/pkg/chart/loader"
	"helm.sh/helm/v3/pkg/chartutil"
	"helm.sh/helm/v3/pkg/releaseutil"
	"sigs.k8s.io/yaml"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/contract"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/config"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/reason"
)

// Both come from contract/sandbox-values.json, the single source of truth for the rule.
var (
	// SandboxValuesFile is the file at a chart's root that holds the values the sandbox installs it with.
	SandboxValuesFile = contract.SandboxValuesRule.FileName
	// MaxSandboxValuesBytes bounds that file; a file of exactly this size is accepted.
	MaxSandboxValuesBytes = contract.SandboxValuesRule.MaxBytes
)

// Load opens a chart archive. A chart that does not load is not the chart the record names.
func Load(archive []byte) (*chart.Chart, error) {
	c, err := loader.LoadArchive(bytes.NewReader(archive))
	if err != nil {
		return nil, reason.NotChart(fmt.Errorf("not a loadable Helm chart: %w", err))
	}
	return c, nil
}

// CheckIdentity requires Chart.yaml's type to be application (otherwise preflight:not-a-chart) and its name to be the
// last segment of chartURL and its version to be version (otherwise preflight:name-mismatch).
func CheckIdentity(c *chart.Chart, chartURL, version string) error {
	if c.Metadata == nil {
		return reason.NotChart(errors.New("chart has no Chart.yaml"))
	}
	if t := c.Metadata.Type; t != "" && t != "application" {
		return reason.NotChart(fmt.Errorf("chart type is %q, not application", t))
	}
	if want := config.ChartName(chartURL); c.Metadata.Name != want {
		return reason.Mismatch(fmt.Errorf("chart is named %q, the URL names %q", c.Metadata.Name, want))
	}
	if c.Metadata.Version != version {
		return reason.Mismatch(fmt.Errorf("chart is version %q, the record names %q", c.Metadata.Version, version))
	}
	return nil
}

// UserValues is what the sandbox supplies on top of the chart's own values.yaml: the chart's sandbox-values.yaml,
// if present, then the platform keys no chart may set (global.compositionId).
func UserValues(c *chart.Chart, runID string) (map[string]any, error) {
	return UserValuesTyped(c, runID, nil)
}

// UserValuesTyped is UserValues with the values a person typed in the portal merged over the chart's sandbox-values.yaml.
// The order, in one place: chart values.yaml < the chart's sandbox-values.yaml < typed values < global.compositionId.
// typed is the bytes of the run's own copy (read once by the caller); nil, empty or comments only means none.
func UserValuesTyped(c *chart.Chart, runID string, typed []byte) (map[string]any, error) {
	vals := map[string]any{}
	for _, f := range c.Files {
		if f.Name != SandboxValuesFile {
			continue
		}
		if len(f.Data) > MaxSandboxValuesBytes {
			return nil, reason.Values(reason.ValuesOversize, fmt.Errorf("%d bytes", len(f.Data)))
		}
		var doc any
		if err := yaml.Unmarshal(f.Data, &doc); err != nil {
			return nil, reason.Values(reason.ValuesNotYAML, err)
		}
		switch v := doc.(type) {
		case nil: // an empty file or only comments: no overrides
		case map[string]any:
			vals = v
		default:
			return nil, reason.Values(reason.ValuesNotAMap, fmt.Errorf("the document is a %T", doc))
		}
	}
	tv, err := ParseTyped(typed)
	if err != nil {
		return nil, err
	}
	vals = MergeValues(vals, tv)
	// The platform injects global.compositionId for every composition; a chart must not choose it.
	g, _ := vals["global"].(map[string]any)
	if g == nil {
		g = map[string]any{}
	}
	g["compositionId"] = runID
	vals["global"] = g
	return vals, nil
}

// ParseTyped parses the bytes of the typed values: nil, empty or comments only is no values (nil map).
// Nothing is templated: "{{", "$(" and "${" are plain text.
func ParseTyped(b []byte) (map[string]any, error) {
	if len(b) > MaxSandboxValuesBytes {
		return nil, reason.Values(reason.ValuesOversize, fmt.Errorf("%d bytes", len(b)))
	}
	var doc any
	if err := yaml.Unmarshal(b, &doc); err != nil {
		return nil, reason.Values(reason.ValuesNotYAML, err)
	}
	switch v := doc.(type) {
	case nil:
		return nil, nil
	case map[string]any:
		return v, nil
	default:
		return nil, reason.Values(reason.ValuesNotAMap, fmt.Errorf("the document is a %T", doc))
	}
}

// MergeValues merges b over a by Helm's own rules for two -f files (helm.sh/helm/v3/pkg/cli/values mergeMaps, which is
// not exported): maps are merged key by key, everything else, a list included, is replaced whole, and a null in b is
// kept as a null so that Helm's coalescing against the chart's defaults then removes that key. Neither input is changed.
func MergeValues(a, b map[string]any) map[string]any {
	out := make(map[string]any, len(a))
	for k, v := range a {
		out[k] = v
	}
	for k, v := range b {
		if bm, ok := v.(map[string]any); ok {
			if am, ok := out[k].(map[string]any); ok {
				out[k] = MergeValues(am, bm)
				continue
			}
		}
		out[k] = v
	}
	return out
}

// SandboxFileSha256 is the sha256 (lowercase hex) of the bytes of the chart's own sandbox-values.yaml, or the literal
// "absent" when the chart has none.
func SandboxFileSha256(c *chart.Chart) string {
	for _, f := range c.Files {
		if f.Name == SandboxValuesFile {
			h := sha256.Sum256(f.Data)
			return hex.EncodeToString(h[:])
		}
	}
	return "absent"
}

// Values is a chart's values ready to render and to install.
type Values struct {
	// User is what Helm takes as the install's values (it merges them over the chart's defaults itself).
	User map[string]any
	// Render is the merged map, validated against the chart's values.schema.json.
	Render chartutil.Values
	// Sha256 identifies the merged values in the descriptor.
	Sha256 string
}

// BuildValues merges user over the chart's defaults and validates the result against the chart's schema (and its
// subcharts'). The chart's defaults failing their own schema, with no overrides, is the same failure.
// It processes the chart's dependency conditions, so it changes c.
func BuildValues(c *chart.Chart, user map[string]any, release, namespace string, caps *chartutil.Capabilities) (*Values, error) {
	// Helm mutates the map it is given (and the chart's subchart list); keep User pristine for the install.
	work, err := deepCopy(user)
	if err != nil {
		return nil, reason.Values(reason.ValuesNotAMap, err)
	}
	if err := chartutil.ProcessDependenciesWithMerge(c, work); err != nil {
		return nil, reason.Values(reason.ValuesSchema, err)
	}
	rv, err := chartutil.ToRenderValuesWithSchemaValidation(c, work, chartutil.ReleaseOptions{
		Name: release, Namespace: namespace, Revision: 1, IsInstall: true,
	}, caps, false)
	if err != nil {
		return nil, reason.Values(reason.ValuesSchema, err)
	}
	b, _ := json.Marshal(rv["Values"]) // json.Marshal sorts map keys: stable
	h := sha256.Sum256(b)
	return &Values{User: user, Render: rv, Sha256: hex.EncodeToString(h[:])}, nil
}

func deepCopy(m map[string]any) (map[string]any, error) {
	b, err := json.Marshal(m)
	if err != nil {
		return nil, err
	}
	var out map[string]any
	if err := json.Unmarshal(b, &out); err != nil {
		return nil, err
	}
	if out == nil {
		out = map[string]any{}
	}
	return out, nil
}

// Renderer renders a chart's templates to files. The real one is helm's engine with a live lookup function; a
// test passes engine.Engine{}.Render.
type Renderer func(c *chart.Chart, v chartutil.Values) (map[string]string, error)

// Manifest is one rendered object.
type Manifest struct {
	Raw map[string]any
	// Hook is true for an object annotated helm.sh/hook.
	Hook bool
	// CRD is true for an object of the chart's crds/ directory.
	CRD bool
}

// Render renders c and returns every object it would create, hooks and the crds/ directory included, "List"
// kinds expanded, in a deterministic order.
func Render(c *chart.Chart, v chartutil.Values, caps *chartutil.Capabilities, render Renderer) ([]Manifest, error) {
	if c.Metadata.KubeVersion != "" && !chartutil.IsCompatibleRange(c.Metadata.KubeVersion, caps.KubeVersion.String()) {
		return nil, fmt.Errorf("chart requires kubeVersion %s, the cluster is %s", c.Metadata.KubeVersion, caps.KubeVersion.String())
	}
	files, err := render(c, v)
	if err != nil {
		return nil, err
	}
	for k := range files {
		if strings.HasSuffix(k, "NOTES.txt") {
			delete(files, k)
		}
	}
	hooks, manifests, err := releaseutil.SortManifests(files, caps.APIVersions, releaseutil.InstallOrder)
	if err != nil {
		return nil, err
	}
	var out []Manifest
	for _, m := range manifests {
		objs, err := parseDocs(m.Content)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", m.Name, err)
		}
		for _, o := range objs {
			out = append(out, Manifest{Raw: o})
		}
	}
	for _, h := range hooks {
		objs, err := parseDocs(h.Manifest)
		if err != nil {
			return nil, fmt.Errorf("hook %s: %w", h.Name, err)
		}
		for _, o := range objs {
			out = append(out, Manifest{Raw: o, Hook: true})
		}
	}
	crds, err := CRDObjects(c)
	if err != nil {
		return nil, err
	}
	out = append(out, crds...)
	sort.SliceStable(out, func(i, j int) bool { return key(out[i]) < key(out[j]) })
	return out, nil
}

// CRDObjects are the objects of the chart's and its subcharts' crds/ directories. They are never installed (the
// install skips CRDs) and always refused, being cluster-scoped.
func CRDObjects(c *chart.Chart) ([]Manifest, error) {
	var out []Manifest
	for _, crd := range c.CRDObjects() {
		objs, err := parseDocs(string(crd.File.Data))
		if err != nil || len(objs) == 0 {
			// Not parseable: still a crds/ file, reported by its name.
			out = append(out, Manifest{CRD: true, Raw: map[string]any{
				"apiVersion": "apiextensions.k8s.io/v1", "kind": "CustomResourceDefinition",
				"metadata": map[string]any{"name": strings.TrimSuffix(path.Base(crd.Filename), path.Ext(crd.Filename))},
			}})
			continue
		}
		for _, o := range objs {
			out = append(out, Manifest{Raw: o, CRD: true})
		}
	}
	return out, nil
}

func key(m Manifest) string {
	md, _ := m.Raw["metadata"].(map[string]any)
	return fmt.Sprintf("%s/%s/%s", str(m.Raw["kind"]), str(md["namespace"]), str(md["name"]))
}

func str(v any) string { s, _ := v.(string); return s }

// parseDocs splits a multi-document YAML into objects, dropping empty documents and expanding "List" kinds.
func parseDocs(content string) ([]map[string]any, error) {
	var out []map[string]any
	for _, doc := range releaseutil.SplitManifests(content) {
		doc = strings.TrimSpace(doc)
		if doc == "" {
			continue
		}
		var o map[string]any
		if err := yaml.Unmarshal([]byte(doc), &o); err != nil {
			return nil, fmt.Errorf("a rendered document is not YAML: %w", err)
		}
		if len(o) == 0 {
			continue
		}
		if str(o["kind"]) == "" {
			return nil, errors.New("a rendered document has no kind")
		}
		if k := str(o["kind"]); strings.HasSuffix(k, "List") {
			if items, ok := o["items"].([]any); ok {
				for _, it := range items {
					if im, ok := it.(map[string]any); ok {
						out = append(out, im)
					}
				}
				continue
			}
		}
		out = append(out, o)
	}
	return out, nil
}
