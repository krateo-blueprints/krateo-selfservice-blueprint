package config

import (
	"strings"
	"testing"
	"time"
)

func goodEnv() map[string]string {
	return map[string]string{
		"RUN_ID": "r0123456789ab", "RUN_NAMESPACE": "bp-sbx-r0123456789ab", "BLUEPRINT": "web",
		"CHART_URL": "oci://ghcr.io/krateo-blueprints/charts/web", "CHART_VERSION": "1.4.2",
		"CHART_DIGEST": "sha256:" + strings.Repeat("a", 64),
		"POD":          "sandbox-runner-r0123456789ab-x7k2p", "POD_NAMESPACE": "krateo-sandbox",
		"COLLECTOR_CHART": "oci://ghcr.io/krateo-platformops/charts/otel-collector-daemonset", "COLLECTOR_VERSION": "0.1.48",
		"COLLECTOR_DIGEST": "sha256:" + strings.Repeat("b", 64), "GATEWAY_ENDPOINT": "krateo-otel-gateway.krateo-system.svc:4317",
		"SANDBOX_DEADLINE": "2026-12-05T10:15:00Z", "SETTLE_SECONDS": "120",
		"INSTALL_TIMEOUT": "600", "COLLECTOR_TIMEOUT": "180", "PULL_TIMEOUT": "120",
	}
}

func load(env map[string]string) (Config, error) {
	return Load(func(k string) string { return env[k] })
}

func TestLoadGood(t *testing.T) {
	env := goodEnv()
	env["PLAIN_HTTP_REGISTRIES"] = "registry.default.svc:5000, 10.0.0.1:5000,"
	c, err := load(env)
	if err != nil {
		t.Fatal(err)
	}
	if c.Deadline != time.Date(2026, 12, 5, 10, 15, 0, 0, time.UTC) || c.Settle != 120*time.Second || c.InstallTimeout != 10*time.Minute {
		t.Errorf("parsed wrong: %+v", c)
	}
	if len(c.PlainHTTPRegistries) != 2 || c.PlainHTTPRegistries[1] != "10.0.0.1:5000" {
		t.Errorf("plain http: %v", c.PlainHTTPRegistries)
	}
	if ChartName(c.ChartURL) != "web" {
		t.Errorf("name %q", ChartName(c.ChartURL))
	}
	if r, _ := RepositoryOf(c.ChartURL); r != "ghcr.io/krateo-blueprints/charts/web" {
		t.Errorf("repo %q", r)
	}
}

func TestLoadRefuses(t *testing.T) {
	cases := []struct {
		name, key, val, want string
	}{
		{"missing run id", "RUN_ID", "", "RUN_ID is not set"},
		{"bad run id", "RUN_ID", "r123", "RUN_ID is malformed"},
		{"uppercase run id", "RUN_ID", "rABCDEF012345", "RUN_ID is malformed"},
		{"namespace not of this run", "RUN_NAMESPACE", "bp-sbx-rffffffffffff", "must end with"},
		{"namespace is the bare id", "RUN_NAMESPACE", "r0123456789ab", "must end with"},
		{"bad digest", "CHART_DIGEST", "sha256:abc", "CHART_DIGEST is malformed"},
		{"tag instead of digest", "CHART_DIGEST", "1.4.2", "CHART_DIGEST is malformed"},
		{"uppercase digest", "CHART_DIGEST", "sha256:" + strings.Repeat("A", 64), "CHART_DIGEST is malformed"},
		{"collector digest missing", "COLLECTOR_DIGEST", "", "COLLECTOR_DIGEST is not set"},
		{"collector by tag", "COLLECTOR_DIGEST", "0.1.48", "COLLECTOR_DIGEST is malformed"},
		{"plain http chart url", "CHART_URL", "http://ghcr.io/x/y", "CHART_URL must be oci://"},
		{"chart url without path", "CHART_URL", "oci://ghcr.io", "CHART_URL must be oci://"},
		{"chart url with query", "CHART_URL", "oci://ghcr.io/x/y?a=b", "CHART_URL must be oci://"},
		{"chart url with userinfo", "CHART_URL", "oci://u:p@ghcr.io/x/y", "CHART_URL must be oci://"},
		{"bad version", "CHART_VERSION", "latest", "CHART_VERSION is malformed"},
		{"deadline not rfc3339", "SANDBOX_DEADLINE", "tomorrow", "SANDBOX_DEADLINE is not RFC 3339"},
		{"negative settle", "SETTLE_SECONDS", "-1", "SETTLE_SECONDS must be"},
		{"zero install timeout", "INSTALL_TIMEOUT", "0", "INSTALL_TIMEOUT must be"},
		{"word timeout", "PULL_TIMEOUT", "soon", "PULL_TIMEOUT must be"},
		{"gateway without port", "GATEWAY_ENDPOINT", "gateway", "GATEWAY_ENDPOINT must be"},
		{"blueprint uppercase", "BLUEPRINT", "Web", "BLUEPRINT is malformed"},
		{"pod missing", "POD", "", "POD is not set"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			env := goodEnv()
			env[c.key] = c.val
			_, err := load(env)
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("err = %v, want it to contain %q", err, c.want)
			}
		})
	}
}

func TestLoadReportsEveryProblem(t *testing.T) {
	_, err := load(map[string]string{})
	if err == nil {
		t.Fatal("expected an error")
	}
	for _, k := range []string{"RUN_ID", "CHART_DIGEST", "COLLECTOR_DIGEST", "SANDBOX_DEADLINE", "PULL_TIMEOUT"} {
		if !strings.Contains(err.Error(), k) {
			t.Errorf("%s not reported in %v", k, err)
		}
	}
}

func TestLoadMeteringAndDeclared(t *testing.T) {
	c, err := load(goodEnv())
	if err != nil || c.Metering != "host" || c.Declared != "" {
		t.Fatalf("defaults: %+v %v", c, err)
	}
	env := goodEnv()
	env["METERING"] = "adapter"
	env["SANDBOX_DECLARED"] = `[{"name":"a","unit":"u","kind":"gauge"}]`
	c, err = load(env)
	if err != nil || c.Metering != "adapter" || c.Declared != env["SANDBOX_DECLARED"] {
		t.Fatalf("adapter: %+v %v", c, err)
	}
	env["METERING"] = "both"
	if _, err = load(env); err == nil || !strings.Contains(err.Error(), "METERING must be adapter or host") {
		t.Errorf("a bad metering must be refused: %v", err)
	}
	env["METERING"] = "host"
	env["SANDBOX_DECLARED"] = strings.Repeat("x", 65537)
	if _, err = load(env); err == nil {
		t.Error("an oversize declared must be refused")
	}
}

func TestContractVersion(t *testing.T) {
	c, err := load(goodEnv())
	if err != nil || c.ContractVersion != "" {
		t.Fatalf("absent: %q %v", c.ContractVersion, err)
	}
	env := goodEnv()
	env["CONTRACT_VERSION"] = ""
	if c, err = load(env); err != nil || c.ContractVersion != "" {
		t.Fatalf("empty: %q %v", c.ContractVersion, err)
	}
	env["CONTRACT_VERSION"] = "v2"
	if c, err = load(env); err != nil || c.ContractVersion != "v2" {
		t.Fatalf("v2: %q %v", c.ContractVersion, err)
	}
	for _, bad := range []string{"v1", "V2", "true", "v2 "} {
		env["CONTRACT_VERSION"] = bad
		if _, err = load(env); err == nil || !strings.Contains(err.Error(), "CONTRACT_VERSION must be v2 or empty") {
			t.Errorf("%q: %v", bad, err)
		}
	}
}

func TestPinShapes(t *testing.T) {
	good := map[string]string{
		"oci://ghcr.io/krateo-blueprints/charts/web": ShapeOCI,
		"https://charts.example.com/web":             ShapeRepo,
		"https://charts.example.com:8443/a/b/web":    ShapeRepo,
	}
	for u, want := range good {
		env := goodEnv()
		env["CHART_URL"] = u
		c, err := load(env)
		if err != nil || Shape(c.ChartURL) != want || ChartName(c.ChartURL) != "web" {
			t.Errorf("%s: %v %q", u, err, Shape(u))
		}
	}
	if b, err := RepoBase("https://charts.example.com:8443/a/b/web"); err != nil || b != "https://charts.example.com:8443/a/b" {
		t.Errorf("base %q %v", b, err)
	}
	if b, err := RepoBase("https://charts.example.com/web"); err != nil || b != "https://charts.example.com" {
		t.Errorf("base %q %v", b, err)
	}
	for _, u := range []string{"http://charts.example.com/web", "https://charts.example.com", "https://charts.example.com/", "https://u:p@charts.example.com/web",
		"https://charts.example.com/web?x=1", "https://charts.example.com/a/../web", "ftp://h/web", "charts.example.com/web"} {
		env := goodEnv()
		env["CHART_URL"] = u
		if _, err := load(env); err == nil || !strings.Contains(err.Error(), "CHART_URL must be") {
			t.Errorf("%s was accepted: %v", u, err)
		}
		if Shape(u) != "" {
			t.Errorf("%s has shape %q", u, Shape(u))
		}
	}
	// The collector stays OCI only.
	env := goodEnv()
	env["COLLECTOR_CHART"] = "https://charts.example.com/otel"
	if _, err := load(env); err == nil || !strings.Contains(err.Error(), "COLLECTOR_CHART must be oci://") {
		t.Errorf("collector over https: %v", err)
	}
}

// The typed values arrive byte for byte in TYPED_VALUES_DOC (a downward-API fieldRef: Kubernetes expands nothing in it), and only when the
// run is stamped TYPED_VALUES=v1; without the stamp the runner reads nothing, whatever the environment holds.
func TestTypedValuesDocIsTakenAsItIsAndOnlyWhenStamped(t *testing.T) {
	nasty := "a: \"q\\\"uote\" # c\nb: '{{ .Values.x }} $(HOME) ${HOME} $$(x) %s \\n'\nc: |\n  multi\n  line\n\nd: \u00e9\u4e2d\n"
	env := goodEnv()
	env["TYPED_VALUES"], env["TYPED_VALUES_DOC"] = "v1", nasty
	c, err := load(env)
	if err != nil || !c.TypedValues || c.TypedValuesDoc != nasty {
		t.Fatalf("err %v typed %v doc %q", err, c.TypedValues, c.TypedValuesDoc)
	}
	env["TYPED_VALUES"] = ""
	if c, err = load(env); err != nil || c.TypedValues || c.TypedValuesDoc != "" {
		t.Fatalf("an unstamped run reads nothing: err %v typed %v doc %q", err, c.TypedValues, c.TypedValuesDoc)
	}
}
