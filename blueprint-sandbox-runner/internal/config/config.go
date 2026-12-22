// Package config reads and validates the runner's inputs. Every input comes from the platform, as container env on
// the generated Job; nothing comes from the requester or from the chart under test. A missing or malformed input is
// a platform defect, so Load returns an error and the process exits 2 (no reason).
package config

import (
	"errors"
	"fmt"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"
)

var (
	digestRe = regexp.MustCompile(`^sha256:[0-9a-f]{64}$`)
	runIDRe  = regexp.MustCompile(`^r[0-9a-f]{12}$`)
	nameRe   = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`)
	// versionRe is a semver, with the optional pre-release and build parts.
	versionRe = regexp.MustCompile(`^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$`)
)

// Config is the validated input of one run.
type Config struct {
	RunID        string
	RunNamespace string
	Blueprint    string

	// ChartURL is the chart pin's source, one of two shapes (see Shape): oci://host/path/name, or
	// https://host/path/name where https://host/path is a Helm repository and name the chart in its index.yaml.
	ChartURL     string
	ChartVersion string
	// ChartDigest is the digest the pin is verified against: the OCI manifest digest for an oci:// URL, the sha256 of
	// the .tgz for an https:// URL (the record's chart.archiveDigest). Both are rendered sha256:<64 lowercase hex>.
	ChartDigest string

	Pod          string
	PodNamespace string

	CollectorChart   string
	CollectorVersion string
	CollectorDigest  string
	GatewayEndpoint  string

	Deadline time.Time // sandbox-deadline: the platform starts asking for a verdict from here
	Settle   time.Duration

	InstallTimeout   time.Duration
	CollectorTimeout time.Duration
	PullTimeout      time.Duration

	// PlainHTTPRegistries are registry hosts reached over plain HTTP. Empty except in the CI end to end test.
	PlainHTTPRegistries []string

	// Metering is adapter or host (host when the platform stamps nothing). Declared is the blueprint's declared metrics
	// exactly as the platform stamped them (JSON), empty when it declares none. Both are recorded in the descriptor; the
	// platform's verdict Job, not the runner, uses them to ask for the verdict.
	Metering string
	Declared string

	// ContractVersion is v2 when the platform stamped the run namespace for the contract check (the blueprint's record has
	// contract.version v2), empty otherwise. With v2 the runner reports a contract refusal as install:contract:<id> and
	// asserts, after the install, that the chart rendered its descriptor. The verdict is not the runner's: the platform
	// reads the namespace stamp itself.
	ContractVersion string

	// TypedValues is true when the platform stamped the run as having typed values (the values a person typed in the
	// portal). The platform puts those bytes in the annotation krateo.io/sandbox-typed-values of the runner's pod template and hands
	// them over through the downward API as TYPED_VALUES_DOC (a fieldRef: Kubernetes expands nothing in it), so the copy is fixed with
	// the Job. The runner then requires them (preflight:sandbox-values:typed-missing when empty); without the stamp it reads nothing.
	TypedValues bool
	// TypedValuesDoc is TYPED_VALUES_DOC, the bytes themselves; read once, here, at the start.
	TypedValuesDoc string
}

// Load validates the environment returned by getenv.
func Load(getenv func(string) string) (Config, error) {
	var errs []error
	req := func(key string) string {
		v := getenv(key)
		if v == "" {
			errs = append(errs, fmt.Errorf("%s is not set", key))
		}
		return v
	}
	match := func(key string, re *regexp.Regexp) string {
		v := req(key)
		if v != "" && !re.MatchString(v) {
			errs = append(errs, fmt.Errorf("%s is malformed", key))
			return ""
		}
		return v
	}
	seconds := func(key string, min int) time.Duration {
		v := req(key)
		if v == "" {
			return 0
		}
		n, err := strconv.Atoi(v)
		if err != nil || n < min || n > 86400 {
			errs = append(errs, fmt.Errorf("%s must be an integer number of seconds between %d and 86400", key, min))
			return 0
		}
		return time.Duration(n) * time.Second
	}
	chartURL := func(key string) string {
		v := req(key)
		if v == "" {
			return ""
		}
		if !validOCIURL(v) {
			errs = append(errs, fmt.Errorf("%s must be oci://<host>/<path>/<name>", key))
			return ""
		}
		return v
	}
	pinURL := func(key string) string {
		v := req(key)
		if v == "" {
			return ""
		}
		if !validOCIURL(v) && !validRepoURL(v) {
			errs = append(errs, fmt.Errorf("%s must be oci://<host>/<path>/<name> or https://<host>/<path>/<name> (never http://)", key))
			return ""
		}
		return v
	}

	c := Config{
		RunID:            match("RUN_ID", runIDRe),
		RunNamespace:     match("RUN_NAMESPACE", nameRe),
		Blueprint:        match("BLUEPRINT", nameRe),
		ChartURL:         pinURL("CHART_URL"),
		ChartVersion:     match("CHART_VERSION", versionRe),
		ChartDigest:      match("CHART_DIGEST", digestRe),
		Pod:              match("POD", nameRe),
		PodNamespace:     match("POD_NAMESPACE", nameRe),
		CollectorChart:   chartURL("COLLECTOR_CHART"),
		CollectorVersion: match("COLLECTOR_VERSION", versionRe),
		CollectorDigest:  match("COLLECTOR_DIGEST", digestRe),
		GatewayEndpoint:  req("GATEWAY_ENDPOINT"),
		Settle:           seconds("SETTLE_SECONDS", 0),
		InstallTimeout:   seconds("INSTALL_TIMEOUT", 1),
		CollectorTimeout: seconds("COLLECTOR_TIMEOUT", 1),
		PullTimeout:      seconds("PULL_TIMEOUT", 1),
	}
	if c.RunID != "" && c.RunNamespace != "" && !strings.HasSuffix(c.RunNamespace, "-"+c.RunID) {
		errs = append(errs, errors.New("RUN_NAMESPACE must end with -<RUN_ID>"))
	}
	if c.GatewayEndpoint != "" && !regexp.MustCompile(`^[A-Za-z0-9.-]+:[0-9]{1,5}$`).MatchString(c.GatewayEndpoint) {
		errs = append(errs, errors.New("GATEWAY_ENDPOINT must be <host>:<port>"))
	}
	if v := req("SANDBOX_DEADLINE"); v != "" {
		t, err := time.Parse(time.RFC3339, v)
		if err != nil {
			errs = append(errs, errors.New("SANDBOX_DEADLINE is not RFC 3339"))
		}
		c.Deadline = t.UTC()
	}
	c.Metering = "host"
	switch m := getenv("METERING"); m {
	case "adapter":
		c.Metering = "adapter"
	case "", "host":
	default:
		errs = append(errs, errors.New("METERING must be adapter or host"))
	}
	switch v := getenv("CONTRACT_VERSION"); v {
	case "v2":
		c.ContractVersion = v
	case "":
	default:
		errs = append(errs, errors.New("CONTRACT_VERSION must be v2 or empty"))
	}
	switch v := getenv("TYPED_VALUES"); v {
	case "v1":
		c.TypedValues = true
		c.TypedValuesDoc = getenv("TYPED_VALUES_DOC")
	case "":
	default:
		errs = append(errs, errors.New("TYPED_VALUES must be v1 or empty"))
	}
	if v := getenv("SANDBOX_DECLARED"); len(v) > 65536 {
		errs = append(errs, errors.New("SANDBOX_DECLARED is over 64 KiB"))
	} else {
		c.Declared = v
	}
	if v := getenv("PLAIN_HTTP_REGISTRIES"); v != "" {
		for _, h := range strings.Split(v, ",") {
			if h = strings.TrimSpace(h); h != "" {
				c.PlainHTTPRegistries = append(c.PlainHTTPRegistries, h)
			}
		}
	}
	if len(errs) > 0 {
		return Config{}, errors.Join(errs...)
	}
	return c, nil
}

// validOCIURL accepts oci://<host[:port]>/<path>/<name> with at least one path segment and no query, userinfo or
// fragment.
func validOCIURL(s string) bool {
	u, err := url.Parse(s)
	if err != nil || u.Scheme != "oci" || u.Host == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		return false
	}
	p := strings.Trim(u.Path, "/")
	return p != "" && !strings.Contains(p, "//") && !strings.Contains(u.Path, "..") && !strings.HasSuffix(u.Path, "/")
}

// The two shapes of a chart pin.
const (
	ShapeOCI  = "oci"
	ShapeRepo = "repo"
)

// Shape is ShapeOCI for an oci:// chart URL, ShapeRepo for an https:// one, "" for anything else (http:// included).
func Shape(chartURL string) string {
	switch {
	case validOCIURL(chartURL):
		return ShapeOCI
	case validRepoURL(chartURL):
		return ShapeRepo
	}
	return ""
}

// validRepoURL accepts https://<host[:port]>/<path>/<name>: a Helm repository URL followed by the chart's name, with at
// least one path segment and no query, userinfo or fragment. Plain http is never accepted.
func validRepoURL(s string) bool {
	u, err := url.Parse(s)
	if err != nil || u.Scheme != "https" || u.Host == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		return false
	}
	p := strings.Trim(u.Path, "/")
	return p != "" && !strings.Contains(p, "//") && !strings.Contains(u.Path, "..") && !strings.HasSuffix(u.Path, "/")
}

// RepoBase is the Helm repository URL of an https:// chart URL: the URL without its last path segment, which is the
// chart's name. The repository's index is <RepoBase>/index.yaml.
func RepoBase(chartURL string) (string, error) {
	if !validRepoURL(chartURL) {
		return "", fmt.Errorf("not an https:// chart URL: %q", chartURL)
	}
	u, _ := url.Parse(chartURL)
	p := strings.Trim(u.Path, "/")
	i := strings.LastIndex(p, "/")
	base := ""
	if i >= 0 {
		base = p[:i]
	}
	u.Path = "/" + base
	u.RawPath = ""
	return strings.TrimRight(u.String(), "/"), nil
}

// ChartName is the last path segment of an oci:// or https:// chart URL.
func ChartName(chartURL string) string {
	u, err := url.Parse(chartURL)
	if err != nil {
		return ""
	}
	p := strings.Trim(u.Path, "/")
	return p[strings.LastIndex(p, "/")+1:]
}

// RepositoryOf is host/path of an oci:// chart URL, the repository the chart is pulled from.
func RepositoryOf(chartURL string) (string, error) {
	if !validOCIURL(chartURL) {
		return "", fmt.Errorf("not an oci:// chart URL: %q", chartURL)
	}
	u, _ := url.Parse(chartURL)
	return u.Host + "/" + strings.Trim(u.Path, "/"), nil
}
