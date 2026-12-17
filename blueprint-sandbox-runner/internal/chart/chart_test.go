package chart

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
	helmchart "helm.sh/helm/v3/pkg/chart"
	"helm.sh/helm/v3/pkg/chartutil"
	"helm.sh/helm/v3/pkg/engine"
	"sigs.k8s.io/yaml"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/reason"
)

func render(c *helmchart.Chart, v chartutil.Values) (map[string]string, error) {
	return engine.Engine{}.Render(c, v)
}

func archive(t *testing.T, c *helmchart.Chart) []byte {
	t.Helper()
	p, err := chartutil.Save(c, t.TempDir())
	require.NoError(t, err)
	b, err := os.ReadFile(filepath.Clean(p))
	require.NoError(t, err)
	return b
}

func base() *helmchart.Chart {
	return &helmchart.Chart{Metadata: &helmchart.Metadata{APIVersion: "v2", Name: "web", Version: "1.0.0", Type: "application"}}
}

func tpl(name, body string) *helmchart.File {
	return &helmchart.File{Name: "templates/" + name, Data: []byte(body)}
}

func wantReason(t *testing.T, err error, token string) {
	t.Helper()
	re, ok := err.(*reason.Error)
	require.True(t, ok, "%v", err)
	require.Equal(t, token, re.Token)
}

func TestLoad(t *testing.T) {
	c, err := Load(archive(t, base()))
	require.NoError(t, err)
	require.Equal(t, "web", c.Name())
	_, err = Load([]byte("garbage"))
	wantReason(t, err, reason.NotAChart)
}

func TestIdentity(t *testing.T) {
	c := base()
	require.NoError(t, CheckIdentity(c, "oci://ghcr.io/x/charts/web", "1.0.0"))
	wantReason(t, CheckIdentity(c, "oci://ghcr.io/x/charts/api", "1.0.0"), reason.NameMismatch)
	wantReason(t, CheckIdentity(c, "oci://ghcr.io/x/charts/web", "1.0.1"), reason.NameMismatch)
	c.Metadata.Type = ""
	require.NoError(t, CheckIdentity(c, "oci://ghcr.io/x/charts/web", "1.0.0"), "an empty type is application")
	c.Metadata.Type = "library"
	wantReason(t, CheckIdentity(c, "oci://ghcr.io/x/charts/web", "1.0.0"), reason.NotAChart)
	wantReason(t, CheckIdentity(c, "oci://ghcr.io/x/charts/api", "1.0.1"), reason.NotAChart) // not a chart outranks a wrong name
}

func TestUserValuesCases(t *testing.T) {
	with := func(data string) *helmchart.Chart {
		c := base()
		c.Files = []*helmchart.File{{Name: SandboxValuesFile, Data: []byte(data)}}
		return c
	}
	v, err := UserValues(base(), "r1")
	require.NoError(t, err)
	require.Equal(t, map[string]any{"global": map[string]any{"compositionId": "r1"}}, v)

	v, err = UserValues(with("# only a comment\n"), "r1")
	require.NoError(t, err)
	require.Equal(t, map[string]any{"global": map[string]any{"compositionId": "r1"}}, v)

	v, err = UserValues(with("global: not-a-map\nx: 1\n"), "r1")
	require.NoError(t, err)
	require.Equal(t, map[string]any{"global": map[string]any{"compositionId": "r1"}, "x": float64(1)}, v)

	_, err = UserValues(with("a: [\n"), "r1")
	wantReason(t, err, "preflight:sandbox-values:not-yaml")
	_, err = UserValues(with("[1]\n"), "r1")
	wantReason(t, err, "preflight:sandbox-values:not-a-map")
	_, err = UserValues(with("7\n"), "r1")
	wantReason(t, err, "preflight:sandbox-values:not-a-map")
	big := make([]byte, MaxSandboxValuesBytes+1)
	for i := range big {
		big[i] = '#'
	}
	_, err = UserValues(with(string(big)), "r1")
	wantReason(t, err, "preflight:sandbox-values:oversize")
	// Exactly at the limit is fine.
	_, err = UserValues(with(string(big[:MaxSandboxValuesBytes])), "r1")
	require.NoError(t, err)
}

func TestBuildValuesIsStableAndLeavesUserAlone(t *testing.T) {
	c := base()
	c.Values = map[string]any{"a": 1, "b": map[string]any{"c": "d"}}
	user := map[string]any{"b": map[string]any{"c": "e"}, "global": map[string]any{"compositionId": "r1"}}
	v1, err := BuildValues(c, user, "web", "ns", chartutil.DefaultCapabilities)
	require.NoError(t, err)
	v2, err := BuildValues(c, user, "web", "ns", chartutil.DefaultCapabilities)
	require.NoError(t, err)
	require.Equal(t, v1.Sha256, v2.Sha256)
	require.Len(t, v1.Sha256, 64)
	require.Equal(t, map[string]any{"c": "e"}, v1.Render["Values"].(chartutil.Values)["b"])
	require.Equal(t, map[string]any{"b": map[string]any{"c": "e"}, "global": map[string]any{"compositionId": "r1"}}, user)

	user["b"] = map[string]any{"c": "f"}
	v3, err := BuildValues(c, user, "web", "ns", chartutil.DefaultCapabilities)
	require.NoError(t, err)
	require.NotEqual(t, v1.Sha256, v3.Sha256)
}

func TestRenderListsEverythingTheChartWouldCreate(t *testing.T) {
	c := base()
	c.Templates = []*helmchart.File{
		tpl("a.yaml", "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: b\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: a\n"),
		tpl("hook.yaml", "apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: h\n  annotations:\n    helm.sh/hook: post-install\n"),
		tpl("list.yaml", "apiVersion: v1\nkind: List\nitems:\n- apiVersion: v1\n  kind: Service\n  metadata: {name: s}\n"),
		tpl("NOTES.txt", "thanks"),
		tpl("empty.yaml", "{{- if false }}x: 1{{ end }}"),
		tpl("_helpers.tpl", `{{ define "x" }}y{{ end }}`),
	}
	c.Files = []*helmchart.File{{Name: "crds/a.yaml", Data: []byte("apiVersion: apiextensions.k8s.io/v1\nkind: CustomResourceDefinition\nmetadata:\n  name: foos.example.io\n---\napiVersion: apiextensions.k8s.io/v1\nkind: CustomResourceDefinition\nmetadata:\n  name: bars.example.io\n")}}
	vals, err := BuildValues(c, map[string]any{}, "web", "ns", chartutil.DefaultCapabilities)
	require.NoError(t, err)
	ms, err := Render(c, vals.Render, chartutil.DefaultCapabilities, render)
	require.NoError(t, err)
	var got []string
	for _, m := range ms {
		md := m.Raw["metadata"].(map[string]any)
		tag := ""
		if m.Hook {
			tag = " hook"
		}
		if m.CRD {
			tag = " crd"
		}
		got = append(got, m.Raw["kind"].(string)+"/"+md["name"].(string)+tag)
	}
	require.Equal(t, []string{"ConfigMap/a", "ConfigMap/b", "CustomResourceDefinition/bars.example.io crd", "CustomResourceDefinition/foos.example.io crd", "Job/h hook", "Service/s"}, got)
}

func TestRenderErrors(t *testing.T) {
	c := base()
	c.Templates = []*helmchart.File{tpl("a.yaml", "{{ fail \"no\" }}")}
	vals, err := BuildValues(c, map[string]any{}, "web", "ns", chartutil.DefaultCapabilities)
	require.NoError(t, err)
	_, err = Render(c, vals.Render, chartutil.DefaultCapabilities, render)
	require.ErrorContains(t, err, "no")

	c = base()
	c.Templates = []*helmchart.File{tpl("a.yaml", "kind: [")}
	_, err = Render(c, vals.Render, chartutil.DefaultCapabilities, render)
	require.Error(t, err)

	c = base()
	c.Templates = []*helmchart.File{tpl("a.yaml", "apiVersion: v1\nmetadata:\n  name: x\n")}
	_, err = Render(c, vals.Render, chartutil.DefaultCapabilities, render)
	require.Error(t, err, "a document with no kind is not an object")

	c = base()
	c.Metadata.KubeVersion = ">=2.0.0"
	_, err = Render(c, vals.Render, chartutil.DefaultCapabilities, render)
	require.ErrorContains(t, err, "kubeVersion")
}

func TestUnparseableCRDFileIsStillRefusedByName(t *testing.T) {
	c := base()
	c.Files = []*helmchart.File{{Name: "crds/weird.yaml", Data: []byte("kind: [")}}
	crds, err := CRDObjects(c)
	require.NoError(t, err)
	require.Len(t, crds, 1)
	require.True(t, crds[0].CRD)
	require.Equal(t, "weird", crds[0].Raw["metadata"].(map[string]any)["name"])
}

func TestDefaultsAreValidatedAgainstTheSchema(t *testing.T) {
	c := base()
	c.Values = map[string]any{"replicas": 0}
	c.Schema = []byte(`{"type":"object","properties":{"replicas":{"type":"integer","minimum":1}}}`)
	_, err := BuildValues(c, map[string]any{"global": map[string]any{"compositionId": "r1"}}, "web", "ns", chartutil.DefaultCapabilities)
	wantReason(t, err, "preflight:sandbox-values:schema")
}

// The repository's fixture charts for the sandbox-values preflight must keep exercising the rule they exist for.
func TestSandboxValuesFixturesAreRefused(t *testing.T) {
	root := filepath.Join("..", "..", "..")
	load := func(name string) *helmchart.Chart {
		data, err := os.ReadFile(filepath.Join(root, name, SandboxValuesFile))
		require.NoError(t, err)
		c := base()
		c.Files = []*helmchart.File{{Name: SandboxValuesFile, Data: data}}
		return c
	}

	over := load("fixture-sandbox-values-oversize")
	require.Greater(t, len(over.Files[0].Data), MaxSandboxValuesBytes)
	// Valid YAML map on its own: only its size is wrong.
	var m map[string]any
	require.NoError(t, yaml.Unmarshal(over.Files[0].Data, &m))
	require.NotEmpty(t, m)
	_, err := UserValues(over, "r1")
	t.Logf("oversize fixture: %v", err)
	wantReason(t, err, "preflight:sandbox-values:oversize")

	nam := load("fixture-sandbox-values-not-a-map")
	require.LessOrEqual(t, len(nam.Files[0].Data), MaxSandboxValuesBytes)
	_, err = UserValues(nam, "r1")
	t.Logf("not-a-map fixture: %v", err)
	wantReason(t, err, "preflight:sandbox-values:not-a-map")
}
