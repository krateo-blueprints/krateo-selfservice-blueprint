package verdict

import (
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"time"
)

var (
	runIDRe = regexp.MustCompile(`^r[0-9a-f]{12}$`)
	bpRe    = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`)
	nsRe    = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`)
)

// Config is the verdict Job's input. All of it comes from the platform, as env of the generated Job.
type Config struct {
	RunID, Blueprint string
	RunnerNamespace  string
	RunnerJob        string
	ResultNamespace  string
	Deadline         time.Time
	// HostMetered: no telemetry verdict, install and health only.
	HostMetered bool
	// Declared is the stamped declaration (JSON); required for an adapter blueprint.
	Declared string
	// WaitTimeout bounds the wait for the runner Job.
	WaitTimeout time.Duration
	// CallTimeout bounds one call; Attempts calls are made, RetryEvery apart.
	CallTimeout time.Duration
	Attempts    int
	RetryEvery  time.Duration
	Poll        time.Duration
	ResultTTL   string
	CredsDir    string
	// EndpointSecret names the Secret mounted at CredsDir, for the message that says it is missing.
	EndpointSecret string
	// TLS: the calls to ClickHouse must be encrypted and verified against the CA in CAFile; there is no way back to an open connection.
	TLS bool
	// CAFile is the CA's PEM file (key ca.crt of the mounted ConfigMap CAConfigMap, named for the message that says it is missing).
	CAFile, CAConfigMap string
}

// LoadConfig validates the environment returned by getenv.
func LoadConfig(getenv func(string) string) (Config, error) {
	var errs []error
	req := func(k string) string {
		v := getenv(k)
		if v == "" {
			errs = append(errs, fmt.Errorf("%s is not set", k))
		}
		return v
	}
	match := func(k string, re *regexp.Regexp) string {
		v := req(k)
		if v != "" && !re.MatchString(v) {
			errs = append(errs, fmt.Errorf("%s is malformed", k))
			return ""
		}
		return v
	}
	num := func(k string, min, max int) int {
		v := req(k)
		n, err := strconv.Atoi(v)
		if v != "" && (err != nil || n < min || n > max) {
			errs = append(errs, fmt.Errorf("%s must be an integer between %d and %d", k, min, max))
			return 0
		}
		return n
	}
	c := Config{
		RunID:           match("RUN_ID", runIDRe),
		Blueprint:       match("BLUEPRINT", bpRe),
		RunnerNamespace: match("RUNNER_NAMESPACE", nsRe),
		RunnerJob:       req("RUNNER_JOB"),
		ResultNamespace: match("RESULT_NAMESPACE", nsRe),
		Declared:        getenv("DECLARED"),
		WaitTimeout:     time.Duration(num("WAIT_TIMEOUT", 1, 86400)) * time.Second,
		CallTimeout:     time.Duration(num("CALL_TIMEOUT", 1, 300)) * time.Second,
		Attempts:        num("ATTEMPTS", 1, 20),
		RetryEvery:      time.Duration(num("RETRY_SECONDS", 0, 600)) * time.Second,
		Poll:            5 * time.Second,
		ResultTTL:       req("RESULT_TTL"),
		CredsDir:        getenv("CREDENTIALS_DIR"),
		EndpointSecret:  getenv("ENDPOINT_SECRET"),
	}
	switch t := getenv("TLS_ENABLED"); t {
	case "true":
		c.TLS = true
		c.CAFile = req("CA_FILE")
		c.CAConfigMap = getenv("CA_CONFIGMAP")
	case "", "false":
	default:
		errs = append(errs, errors.New("TLS_ENABLED must be true or false"))
	}
	if c.EndpointSecret == "" {
		c.EndpointSecret = "clickhouse-sandbox-endpoint"
	}
	if c.CredsDir == "" {
		c.CredsDir = "/clickhouse"
	}
	if c.RunID != "" && c.RunnerJob != "" && c.RunnerJob != "sandbox-runner-"+c.RunID {
		errs = append(errs, errors.New("RUNNER_JOB must be sandbox-runner-<RUN_ID>"))
	}
	switch m := req("METERING"); m {
	case "host":
		c.HostMetered = true
	case "adapter", "":
	default:
		errs = append(errs, errors.New("METERING must be adapter or host"))
	}
	if v := req("SANDBOX_DEADLINE"); v != "" {
		t, err := time.Parse(time.RFC3339, v)
		if err != nil {
			errs = append(errs, errors.New("SANDBOX_DEADLINE is not RFC 3339"))
		}
		c.Deadline = t.UTC()
	}
	if len(errs) > 0 {
		return Config{}, errors.Join(errs...)
	}
	return c, nil
}
