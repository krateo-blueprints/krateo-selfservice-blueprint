package verdict

import (
	"bytes"
	"context"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	kubefake "k8s.io/client-go/kubernetes/fake"
)

const (
	run = "r384d24863456"
	bp  = "web"
)

func TestParseDeclared(t *testing.T) {
	d, err := ParseDeclared(`[{"name":"instances.count","unit":"count","kind":"gauge"},{"name":"req","unit":"{request}/s","kind":"counter"}]`)
	require.NoError(t, err)
	require.Equal(t, "[('instances.count','count','gauge'),('req','{request}/s','counter')]", Literal(d))
	for name, in := range map[string]string{
		"empty":       "",
		"not json":    "[(",
		"empty list":  "[]",
		"unknown key": `[{"name":"a","unit":"u","kind":"gauge","x":1}]`,
		"quote":       `[{"name":"a'b","unit":"u","kind":"gauge"}]`,
		"upper name":  `[{"name":"A","unit":"u","kind":"gauge"}]`,
		"bad unit":    `[{"name":"a","unit":"a b","kind":"gauge"}]`,
		"bad kind":    `[{"name":"a","unit":"u","kind":"histogram"}]`,
		"trailing":    `[{"name":"a","unit":"u","kind":"gauge"}] x`,
		"backslash":   `[{"name":"a","unit":"u\\","kind":"gauge"}]`,
		"object":      `{"name":"a"}`,
	} {
		_, err := ParseDeclared(in)
		require.Error(t, err, name)
	}
	var many []string
	for i := 0; i < 201; i++ {
		many = append(many, `{"name":"a","unit":"u","kind":"gauge"}`)
	}
	_, err = ParseDeclared("[" + strings.Join(many, ",") + "]")
	require.Error(t, err)
}

func TestWords(t *testing.T) {
	require.Equal(t, "declared-missing,health-not-ok", Words([]string{"health_not_ok", "declared_missing", "declared_missing"}))
	require.Equal(t, "", Words(nil))
	require.Equal(t, "a-b", Words([]string{"A;B"}))
	long := []string{strings.Repeat("a", 60), strings.Repeat("b", 60)}
	require.Equal(t, strings.Repeat("a", 60), Words(long))
}

func handler(t *testing.T, status int, body string, seen *atomic.Int32) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if seen != nil {
			seen.Add(1)
		}
		u, p, ok := r.BasicAuth()
		require.True(t, ok)
		require.Equal(t, "sandbox-reader", u)
		require.Equal(t, "pw-test", p)
		require.Equal(t, "/sandbox-verdict", r.URL.Path)
		q := r.URL.Query()
		require.Equal(t, run, q.Get("param_run_id"))
		require.Equal(t, bp, q.Get("param_blueprint"))
		require.Equal(t, "[('a','u','gauge')]", q.Get("param_declared"))
		require.Equal(t, "2026-12-05 08:15:00", q.Get("param_deadline"))
		w.WriteHeader(status)
		_, _ = io.WriteString(w, body)
	})
}

var decl = []Declared{{Name: "a", Unit: "u", Kind: "gauge"}}
var deadline = time.Date(2026, 12, 5, 8, 15, 0, 0, time.UTC)

func fetch(t *testing.T, status int, body string) (Outcome, error) {
	srv := httptest.NewServer(handler(t, status, body, nil))
	defer srv.Close()
	return Fetch(context.Background(), srv.Client(), Creds{ServerURL: srv.URL, Username: "sandbox-reader", Password: "pw-test"}, run, bp, decl, deadline)
}

func TestFetch(t *testing.T) {
	echo := `"run_id":"` + run + `","blueprint":"` + bp + `"`
	o, err := fetch(t, 200, `{"verdict":"pass","reasons":[],`+echo+`,"evaluated_at":"2026-12-05T08:16:00Z"}`+"\n")
	require.NoError(t, err)
	require.Equal(t, Outcome{Verdict: "pass", EvaluatedAt: "2026-12-05T08:16:00Z"}, o)

	o, err = fetch(t, 200, `{"verdict":"fail","reasons":[{"metric":"x","reason":"health_not_ok"},{"metric":"y","reason":"declared_missing"}],`+echo+`}`)
	require.NoError(t, err)
	require.Equal(t, "fail", o.Verdict)
	require.Equal(t, "declared-missing,health-not-ok", o.Reason)

	for name, c := range map[string]struct {
		status int
		body   string
	}{
		"403":               {403, "denied"},
		"500":               {500, `{"verdict":"pass","reasons":[],` + echo + `}`},
		"pending":           {200, `{"verdict":"pending","reasons":[],` + echo + `}`},
		"invalid_request":   {200, `{"verdict":"invalid_request","reasons":[],` + echo + `}`},
		"other run":         {200, `{"verdict":"pass","reasons":[],"run_id":"rffffffffffff","blueprint":"` + bp + `"}`},
		"other blueprint":   {200, `{"verdict":"pass","reasons":[],"run_id":"` + run + `","blueprint":"api"}`},
		"no echo":           {200, `{"verdict":"pass","reasons":[]}`},
		"pass with reasons": {200, `{"verdict":"pass","reasons":[{"metric":"x","reason":"y"}],` + echo + `}`},
		"two rows":          {200, `{"verdict":"pass","reasons":[],` + echo + "}\n" + `{"verdict":"pass","reasons":[],` + echo + `}`},
		"not json":          {200, `Code: 36. DB::Exception`},
		"empty":             {200, ``},
		"unknown verdict":   {200, `{"verdict":"maybe","reasons":[],` + echo + `}`},
	} {
		_, err := fetch(t, c.status, c.body)
		require.Error(t, err, name)
	}
}

func TestFetchErrorsNeverCarryThePassword(t *testing.T) {
	srv := httptest.NewServer(http.NotFoundHandler())
	url := srv.URL
	srv.Close() // connection refused
	_, err := Fetch(context.Background(), http.DefaultClient, Creds{ServerURL: url, Username: "sandbox-reader", Password: "pw-test"}, run, bp, decl, deadline)
	require.Error(t, err)
	require.NotContains(t, err.Error(), "pw-test")
	require.NotContains(t, err.Error(), "param_run_id")
	require.NotContains(t, Creds{ServerURL: url, Username: "u", Password: "pw-test"}.String(), "pw-test")
}

func TestFetchTimeout(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { <-r.Context().Done() }))
	defer srv.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	_, err := Fetch(ctx, srv.Client(), Creds{ServerURL: srv.URL, Username: "u", Password: "p"}, run, bp, decl, deadline)
	require.Error(t, err)
}

func TestLoadCreds(t *testing.T) {
	dir := t.TempDir()
	w := func(k, v string) { require.NoError(t, os.WriteFile(filepath.Join(dir, k), []byte(v), 0o600)) }
	w("server-url", "http://ch.example:8123\n")
	w("username", "sandbox-reader")
	w("password", "pw-test\n")
	c, err := LoadCreds(dir)
	require.NoError(t, err)
	require.Equal(t, Creds{ServerURL: "http://ch.example:8123", Username: "sandbox-reader", Password: "pw-test"}, c)
	w("server-url", "http://u:p@ch.example:8123")
	_, err = LoadCreds(dir)
	require.Error(t, err)
	require.NotContains(t, err.Error(), "p@")
	w("server-url", "ftp://ch")
	_, err = LoadCreds(dir)
	require.Error(t, err)
	_, err = LoadCreds(t.TempDir())
	require.Error(t, err)
}

func TestLoadCredsMissingKeyNamesKeyNotContents(t *testing.T) {
	dir := t.TempDir()
	require.NoError(t, os.WriteFile(filepath.Join(dir, "server-url"), []byte("http://ch.example:8123"), 0o600))
	require.NoError(t, os.WriteFile(filepath.Join(dir, "password"), []byte("pw-secret-sentinel"), 0o600))
	_, err := LoadCreds(dir)
	require.Error(t, err)
	require.Contains(t, err.Error(), "username")
	require.NotContains(t, err.Error(), "pw-secret-sentinel")
	require.NotContains(t, err.Error(), "ch.example")
	_, err = LoadCreds(filepath.Join(dir, "absent"))
	require.Error(t, err)
}

func env(over map[string]string) func(string) string {
	m := map[string]string{
		"RUN_ID": run, "BLUEPRINT": bp, "RUNNER_NAMESPACE": "krateo-sandbox", "RUNNER_JOB": "sandbox-runner-" + run,
		"RESULT_NAMESPACE": "krateo-sandbox-verdict", "SANDBOX_DEADLINE": "2026-12-05T08:15:00Z", "METERING": "adapter",
		"DECLARED": `[{"name":"a","unit":"u","kind":"gauge"}]`, "WAIT_TIMEOUT": "60", "CALL_TIMEOUT": "5", "ATTEMPTS": "3",
		"RETRY_SECONDS": "0", "RESULT_TTL": "2h",
	}
	for k, v := range over {
		if v == "-" {
			delete(m, k)
		} else {
			m[k] = v
		}
	}
	return func(k string) string { return m[k] }
}

func TestLoadConfig(t *testing.T) {
	c, err := LoadConfig(env(nil))
	require.NoError(t, err)
	require.Equal(t, "/clickhouse", c.CredsDir)
	require.False(t, c.HostMetered)
	c, err = LoadConfig(env(map[string]string{"METERING": "host", "DECLARED": "-"}))
	require.NoError(t, err)
	require.True(t, c.HostMetered)
	for name, o := range map[string]map[string]string{
		"bad run":       {"RUN_ID": "x"},
		"other job":     {"RUNNER_JOB": "sandbox-runner-rffffffffffff"},
		"bad metering":  {"METERING": "both"},
		"no deadline":   {"SANDBOX_DEADLINE": "-"},
		"bad deadline":  {"SANDBOX_DEADLINE": "tomorrow"},
		"attempts zero": {"ATTEMPTS": "0"},
		"no ttl":        {"RESULT_TTL": "-"},
	} {
		_, err := LoadConfig(env(o))
		require.Error(t, err, name)
	}
}

func job(conds ...batchv1.JobCondition) *batchv1.Job {
	return &batchv1.Job{ObjectMeta: metav1.ObjectMeta{Name: "sandbox-runner-" + run, Namespace: "krateo-sandbox"}, Status: batchv1.JobStatus{Conditions: conds}}
}

func cond(t string) batchv1.JobCondition {
	return batchv1.JobCondition{Type: batchv1.JobConditionType(t), Status: corev1.ConditionTrue}
}

func deps(t *testing.T, srvURL string, objs ...*batchv1.Job) (Deps, *kubefake.Clientset) {
	kube := kubefake.NewSimpleClientset()
	for _, j := range objs {
		_, err := kube.BatchV1().Jobs(j.Namespace).Create(context.Background(), j, metav1.CreateOptions{})
		require.NoError(t, err)
	}
	return Deps{
		Kube: kube, HTTP: http.DefaultClient, Log: slog.New(slog.NewTextHandler(io.Discard, nil)),
		Sleep: func(context.Context, time.Duration) error { return nil },
		Creds: func() (Creds, error) {
			return Creds{ServerURL: srvURL, Username: "sandbox-reader", Password: "pw-test"}, nil
		},
	}, kube
}

func result(t *testing.T, kube *kubefake.Clientset) *corev1.ConfigMap {
	cm, err := kube.CoreV1().ConfigMaps("krateo-sandbox-verdict").Get(context.Background(), "sandbox-verdict-"+run, metav1.GetOptions{})
	if err != nil {
		return nil
	}
	return cm
}

func TestRunPass(t *testing.T) {
	var n atomic.Int32
	srv := httptest.NewServer(handler(t, 200, `{"verdict":"pass","reasons":[],"run_id":"`+run+`","blueprint":"`+bp+`","evaluated_at":"2026-12-05T08:16:00Z"}`, &n))
	defer srv.Close()
	d, kube := deps(t, srv.URL, job(cond("Complete")))
	cfg, _ := LoadConfig(env(nil))
	require.NoError(t, Run(context.Background(), d, cfg))
	cm := result(t, kube)
	require.NotNil(t, cm)
	require.Equal(t, "pass", cm.Data["verdict"])
	require.Equal(t, run, cm.Data["runId"])
	require.Equal(t, bp, cm.Data["blueprint"])
	require.Equal(t, "", cm.Data["reason"])
	require.Equal(t, "2h", cm.Labels["cleanup.kyverno.io/ttl"])
	require.NotContains(t, strings.Join(valuesOf(cm.Data), " "), "pw-test")
	require.EqualValues(t, 1, n.Load())
}

func valuesOf(m map[string]string) []string {
	var out []string
	for _, v := range m {
		out = append(out, v)
	}
	return out
}

func TestRunFail(t *testing.T) {
	srv := httptest.NewServer(handler(t, 200, `{"verdict":"fail","reasons":[{"metric":"a","reason":"declared_missing"}],"run_id":"`+run+`","blueprint":"`+bp+`"}`, nil))
	defer srv.Close()
	d, kube := deps(t, srv.URL, job(cond("Complete")))
	cfg, _ := LoadConfig(env(nil))
	require.NoError(t, Run(context.Background(), d, cfg))
	require.Equal(t, "fail", result(t, kube).Data["verdict"])
	require.Equal(t, "declared-missing", result(t, kube).Data["reason"])
}

func TestRunRetriesThenGivesUpWithoutAResult(t *testing.T) {
	var n atomic.Int32
	srv := httptest.NewServer(handler(t, 200, `{"verdict":"pending","reasons":[],"run_id":"`+run+`","blueprint":"`+bp+`"}`, &n))
	defer srv.Close()
	d, kube := deps(t, srv.URL, job(cond("Complete")))
	cfg, _ := LoadConfig(env(nil))
	err := Run(context.Background(), d, cfg)
	require.Error(t, err)
	require.EqualValues(t, 3, n.Load())
	require.Nil(t, result(t, kube))
}

func TestRunTransportErrorIsAnError(t *testing.T) {
	srv := httptest.NewServer(http.NotFoundHandler())
	url := srv.URL
	srv.Close()
	d, kube := deps(t, url, job(cond("Complete")))
	cfg, _ := LoadConfig(env(nil))
	require.Error(t, Run(context.Background(), d, cfg))
	require.Nil(t, result(t, kube))
}

func TestRunnerFailedMakesNoCallAndNoResult(t *testing.T) {
	var n atomic.Int32
	srv := httptest.NewServer(handler(t, 200, `{}`, &n))
	defer srv.Close()
	d, kube := deps(t, srv.URL, job(cond("Failed")))
	cfg, _ := LoadConfig(env(nil))
	require.NoError(t, Run(context.Background(), d, cfg))
	require.EqualValues(t, 0, n.Load())
	require.Nil(t, result(t, kube))
}

func TestHostMeteredAsksNoTelemetryAndNeedsNoCredentials(t *testing.T) {
	d, kube := deps(t, "", job(cond("Complete")))
	d.Creds = func() (Creds, error) {
		t.Fatal("credentials must not be read for a host-metered run")
		return Creds{}, nil
	}
	cfg, _ := LoadConfig(env(map[string]string{"METERING": "host", "DECLARED": "-"}))
	require.NoError(t, Run(context.Background(), d, cfg))
	require.Equal(t, "install-only", result(t, kube).Data["verdict"])
}

func TestAdapterWithoutDeclaredIsUnavailable(t *testing.T) {
	d, kube := deps(t, "", job(cond("Complete")))
	cfg, _ := LoadConfig(env(map[string]string{"DECLARED": "-"}))
	require.Error(t, Run(context.Background(), d, cfg))
	require.Nil(t, result(t, kube))
}

func TestWaitsForTheRunnerThenGoes(t *testing.T) {
	srv := httptest.NewServer(handler(t, 200, `{"verdict":"pass","reasons":[],"run_id":"`+run+`","blueprint":"`+bp+`"}`, nil))
	defer srv.Close()
	d, kube := deps(t, srv.URL, job())
	polls := 0
	d.Sleep = func(ctx context.Context, _ time.Duration) error {
		polls++
		if polls == 3 {
			j, _ := kube.BatchV1().Jobs("krateo-sandbox").Get(ctx, "sandbox-runner-"+run, metav1.GetOptions{})
			j.Status.Conditions = []batchv1.JobCondition{cond("Complete")}
			_, err := kube.BatchV1().Jobs("krateo-sandbox").UpdateStatus(ctx, j, metav1.UpdateOptions{})
			require.NoError(t, err)
		}
		return nil
	}
	cfg, _ := LoadConfig(env(nil))
	require.NoError(t, Run(context.Background(), d, cfg))
	require.Equal(t, 3, polls)
	require.Equal(t, "pass", result(t, kube).Data["verdict"])
}

func TestRunnerJobGoneOrNeverEndingIsAnError(t *testing.T) {
	d, _ := deps(t, "")
	cfg, _ := LoadConfig(env(nil))
	require.Error(t, Run(context.Background(), d, cfg)) // not found

	d, _ = deps(t, "", job())
	d.Sleep = Sleep
	cfg.Poll = time.Millisecond
	cfg.WaitTimeout = 30 * time.Millisecond
	require.Error(t, Run(context.Background(), d, cfg))
}

func TestFirstResultWins(t *testing.T) {
	srv := httptest.NewServer(handler(t, 200, `{"verdict":"fail","reasons":[],"run_id":"`+run+`","blueprint":"`+bp+`"}`, nil))
	defer srv.Close()
	d, kube := deps(t, srv.URL, job(cond("Complete")))
	_, err := kube.CoreV1().ConfigMaps("krateo-sandbox-verdict").Create(context.Background(), &corev1.ConfigMap{
		ObjectMeta: metav1.ObjectMeta{Name: "sandbox-verdict-" + run, Namespace: "krateo-sandbox-verdict"}, Data: map[string]string{"verdict": "pass"}}, metav1.CreateOptions{})
	require.NoError(t, err)
	cfg, _ := LoadConfig(env(nil))
	require.NoError(t, Run(context.Background(), d, cfg))
	require.Equal(t, "pass", result(t, kube).Data["verdict"])
}

func TestLoadCredsSecretMountSymlinkLayout(t *testing.T) {
	// kubelet layout: <dir>/<key> -> ..data/<key>, <dir>/..data -> ..<timestamp>, files live in the timestamped dir.
	dir := t.TempDir()
	ts := "..2026_12_07_00_00_00.000000001"
	require.NoError(t, os.Mkdir(filepath.Join(dir, ts), 0o755))
	for k, v := range map[string]string{"server-url": "http://ch.example:8123", "username": "sandbox-reader", "password": "pw-test"} {
		require.NoError(t, os.WriteFile(filepath.Join(dir, ts, k), []byte(v), 0o600))
	}
	require.NoError(t, os.Symlink(ts, filepath.Join(dir, "..data")))
	for _, k := range []string{"server-url", "username", "password"} {
		require.NoError(t, os.Symlink(filepath.Join("..data", k), filepath.Join(dir, k)))
	}
	c, err := LoadCreds(dir)
	require.NoError(t, err)
	require.Equal(t, Creds{ServerURL: "http://ch.example:8123", Username: "sandbox-reader", Password: "pw-test"}, c)

	// A key symlinked to an absolute path outside dir must be refused, without leaking the file's contents.
	outside := t.TempDir()
	secretFile := filepath.Join(outside, "other")
	require.NoError(t, os.WriteFile(secretFile, []byte("outside-sentinel"), 0o600))
	bad := t.TempDir()
	require.NoError(t, os.WriteFile(filepath.Join(bad, "server-url"), []byte("http://ch.example:8123"), 0o600))
	require.NoError(t, os.WriteFile(filepath.Join(bad, "password"), []byte("pw-test"), 0o600))
	require.NoError(t, os.Symlink(secretFile, filepath.Join(bad, "username")))
	_, err = LoadCreds(bad)
	require.Error(t, err)
	require.Contains(t, err.Error(), "username")
	require.NotContains(t, err.Error(), "outside-sentinel")
}

func TestAdapterWithoutTheSecretFailsAtOnceAndNamesIt(t *testing.T) {
	var logs bytes.Buffer
	d, kube := deps(t, "", job()) // the runner Job is still running: nothing waits for it
	d.Log = slog.New(slog.NewTextHandler(&logs, nil))
	d.Creds = func() (Creds, error) { return LoadCreds(t.TempDir()) } // the Secret volume is optional and empty
	d.Sleep = func(context.Context, time.Duration) error { t.Fatal("must not wait for the runner"); return nil }
	cfg, _ := LoadConfig(env(nil))
	err := Run(context.Background(), d, cfg)
	require.Error(t, err)
	require.ErrorIs(t, err, ErrCredMissing)
	require.Contains(t, logs.String(), "credential missing: clickhouse-sandbox-endpoint/krateo-sandbox-verdict")
	require.Nil(t, result(t, kube))
}

func TestMalformedCredentialsAlsoFailAtOnceWithoutTheMissingMessage(t *testing.T) {
	var logs bytes.Buffer
	d, _ := deps(t, "", job())
	d.Log = slog.New(slog.NewTextHandler(&logs, nil))
	dir := t.TempDir()
	for k, v := range map[string]string{"server-url": "ftp://x", "username": "u", "password": "p"} {
		require.NoError(t, os.WriteFile(filepath.Join(dir, k), []byte(v), 0o440))
	}
	d.Creds = func() (Creds, error) { return LoadCreds(dir) }
	cfg, _ := LoadConfig(env(nil))
	err := Run(context.Background(), d, cfg)
	require.Error(t, err)
	require.NotErrorIs(t, err, ErrCredMissing)
	require.NotContains(t, logs.String(), "credential missing")
}

func TestEndpointSecretNameComesFromTheEnvironment(t *testing.T) {
	c, err := LoadConfig(env(map[string]string{"ENDPOINT_SECRET": "other-secret"}))
	require.NoError(t, err)
	require.Equal(t, "other-secret", c.EndpointSecret)
}
