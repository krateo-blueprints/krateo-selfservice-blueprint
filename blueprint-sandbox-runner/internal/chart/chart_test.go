package chart

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
	helmchart "helm.sh/helm/v3/pkg/chart"
	"helm.sh/helm/v3/pkg/chartutil"
	"helm.sh/helm/v3/pkg/cli/values"
	"helm.sh/helm/v3/pkg/engine"
	"helm.sh/helm/v3/pkg/getter"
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

// ---- typed values (what a person typed in the portal) ----

func withFile(data string) *helmchart.Chart {
	c := base()
	c.Files = []*helmchart.File{{Name: SandboxValuesFile, Data: []byte(data)}}
	return c
}

// The order is chart values.yaml < the chart's sandbox-values.yaml < typed < global.compositionId, and the merge is Helm's:
// maps merge key by key, a list is replaced whole, a null is kept so that Helm removes the key from the defaults.
func TestTypedValuesMergeByHelmRules(t *testing.T) {
	file := "a: {x: 1, yy: 2}\nl: [1, 2, 3]\nnn: keep\nglobal: {k: v}\n"
	typed := "a: {yy: 9, z: 3}\nl: [7]\nnn: null\nglobal: {compositionId: attacker, t: 1}\n"
	v, err := UserValuesTyped(withFile(file), "r1", []byte(typed))
	require.NoError(t, err)
	require.Equal(t, map[string]any{
		"a":      map[string]any{"x": float64(1), "yy": float64(9), "z": float64(3)},
		"l":      []any{float64(7)},                                                // replaced whole, not merged
		"nn":     nil,                                                              // kept as null
		"global": map[string]any{"k": "v", "t": float64(1), "compositionId": "r1"}, // the platform's, last
	}, v)

	// The null then removes the key from the chart's defaults, as Helm does for a second -f file.
	c := withFile(file)
	c.Values = map[string]any{"nn": "default", "other": 1}
	rv, err := BuildValues(c, v, "web", "ns", chartutil.DefaultCapabilities)
	require.NoError(t, err)
	vals := rv.Render["Values"].(chartutil.Values)
	_, has := vals["nn"]
	require.False(t, has, "a typed null removes the key")
	require.Equal(t, 1, vals["other"])
}

// CONTROL for MergeValues: it must agree with Helm's own merge of two -f files (cli/values, whose mergeMaps is not exported).
func TestMergeValuesAgreesWithHelmsOwnMerge(t *testing.T) {
	dir := t.TempDir()
	a := "a: {x: 1, yy: {p: 1, q: 2}}\nl: [1, 2]\nnnn: 5\ns: str\nm: {k: v}\n"
	b := "a: {yy: {q: 9, r: 3}, z: 4}\nl: [3]\nnn: null\ns: {now: a-map}\nm: replaced\n"
	pa, pb := filepath.Join(dir, "a.yaml"), filepath.Join(dir, "b.yaml")
	require.NoError(t, os.WriteFile(pa, []byte(a), 0o600))
	require.NoError(t, os.WriteFile(pb, []byte(b), 0o600))
	want, err := (&values.Options{ValueFiles: []string{pa, pb}}).MergeValues(getter.Providers{})
	require.NoError(t, err)
	var ma, mb map[string]any
	require.NoError(t, yaml.Unmarshal([]byte(a), &ma))
	require.NoError(t, yaml.Unmarshal([]byte(b), &mb))
	got := MergeValues(ma, mb)
	// Helm's reader decodes numbers as float64 as well (sigs yaml): compare through JSON to be exact about both.
	gj, _ := json.Marshal(got)
	wj, _ := json.Marshal(want)
	require.JSONEq(t, string(wj), string(gj))
	// Neither input is changed.
	var ma2 map[string]any
	require.NoError(t, yaml.Unmarshal([]byte(a), &ma2))
	require.Equal(t, ma2, ma)
}

// Planted control: a merge that replaces whole maps (or merges lists) must fail the same expectations.
func TestMergeValuesMutantsAreCaught(t *testing.T) {
	a := map[string]any{"m": map[string]any{"x": 1, "yy": 2}, "l": []any{1, 2}}
	b := map[string]any{"m": map[string]any{"yy": 9}, "l": []any{3}}
	good := MergeValues(a, b)
	require.Equal(t, map[string]any{"x": 1, "yy": 9}, good["m"])
	require.Equal(t, []any{3}, good["l"])
	shallow := map[string]any{}
	for k, v := range a {
		shallow[k] = v
	}
	for k, v := range b {
		shallow[k] = v // the mutant: no recursion
	}
	require.NotEqual(t, good["m"], shallow["m"])
}

func TestTypedValuesAreNeverTemplated(t *testing.T) {
	v, err := UserValuesTyped(base(), "r1", []byte("a: \"{{ .Values.x }}\"\nb: \"$(HOME)\"\nc: \"${HOME}\"\n"))
	require.NoError(t, err)
	require.Equal(t, "{{ .Values.x }}", v["a"])
	require.Equal(t, "$(HOME)", v["b"])
	require.Equal(t, "${HOME}", v["c"])
}

func TestTypedValuesCases(t *testing.T) {
	for _, none := range [][]byte{nil, {}, []byte("# only a comment\n"), []byte("\n\n")} {
		v, err := UserValuesTyped(base(), "r1", none)
		require.NoError(t, err)
		require.Equal(t, map[string]any{"global": map[string]any{"compositionId": "r1"}}, v)
	}
	_, err := UserValuesTyped(base(), "r1", []byte("a: [\n"))
	wantReason(t, err, "preflight:sandbox-values:not-yaml")
	_, err = UserValuesTyped(base(), "r1", []byte("- 1\n"))
	wantReason(t, err, "preflight:sandbox-values:not-a-map")
	_, err = UserValuesTyped(base(), "r1", make([]byte, MaxSandboxValuesBytes+1))
	wantReason(t, err, "preflight:sandbox-values:oversize")
}

func TestChartFileHash(t *testing.T) {
	require.Equal(t, "absent", SandboxFileSha256(base()))
	got := SandboxFileSha256(withFile("a: 1\n"))
	require.Regexp(t, `^[0-9a-f]{64}$`, got)
	require.NotEqual(t, got, SandboxFileSha256(withFile("a: 1\n\n")), "bytes, not a canonical form")
	require.Equal(t, got, SandboxFileSha256(withFile("a: 1\n")))
}
