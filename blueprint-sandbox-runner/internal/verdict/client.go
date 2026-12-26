package verdict

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"sort"
	"strings"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/pull"
)

// Creds is the sandbox-reader login. It lives in process memory only; String never shows it.
type Creds struct {
	ServerURL string
	Username  string
	Password  string
}

func (c Creds) String() string { return "creds(" + c.Username + "@" + c.ServerURL + ")" }

// ErrCredMissing is wrapped by LoadCreds when the mounted Secret, or one of its keys, is not there.
var ErrCredMissing = errors.New("credential missing")

// LoadCreds reads the three keys of Secret clickhouse-sandbox-endpoint from the directory the Secret is mounted at.
func LoadCreds(dir string) (Creds, error) {
	root, err := os.OpenRoot(dir)
	if err != nil {
		return Creds{}, fmt.Errorf("endpoint secret directory: %w", missing(err))
	}
	defer root.Close()
	read := func(k string) (string, error) {
		b, err := root.ReadFile(k)
		if err != nil {
			return "", fmt.Errorf("endpoint secret key %s: %w", k, missing(err))
		}
		return strings.TrimRight(string(b), "\r\n"), nil
	}
	var c Creds
	if c.ServerURL, err = read("server-url"); err != nil {
		return Creds{}, err
	}
	if c.Username, err = read("username"); err != nil {
		return Creds{}, err
	}
	if c.Password, err = read("password"); err != nil {
		return Creds{}, err
	}
	u, err := url.Parse(c.ServerURL)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		return Creds{}, errors.New("endpoint secret key server-url must be http(s)://host[:port] with no userinfo or query")
	}
	if c.Username == "" || c.Password == "" {
		return Creds{}, errors.New("endpoint secret keys username and password must not be empty")
	}
	return c, nil
}

// missing unwraps the path error and, when the file or directory is absent, joins ErrCredMissing to it.
func missing(err error) error {
	u := errors.Unwrap(err)
	if errors.Is(err, fs.ErrNotExist) {
		return errors.Join(ErrCredMissing, u)
	}
	return u
}

// answer is the handler's one JSON row.
type answer struct {
	Verdict string `json:"verdict"`
	Reasons []struct {
		Metric string `json:"metric"`
		Reason string `json:"reason"`
	} `json:"reasons"`
	EvaluatedAt string `json:"evaluated_at"`
	RunID       string `json:"run_id"`
	Blueprint   string `json:"blueprint"`
}

// Outcome is a definitive answer: Verdict is pass or fail. Reason holds the failure words ("declared-missing,health-not-ok").
type Outcome struct {
	Verdict     string
	Reason      string
	EvaluatedAt string
}

// MaxReason is the longest reason string: the platform's token is "verdict:" + it, at most 121 characters.
const MaxReason = 113

var wordRe = regexp.MustCompile(`[^a-z0-9-]`)

// Words turns the handler's reason words into the token body: lowercase, "_" as "-", distinct, sorted, joined by ",",
// cut at a comma to MaxReason characters.
func Words(reasons []string) string {
	seen := map[string]bool{}
	var ws []string
	for _, r := range reasons {
		w := wordRe.ReplaceAllString(strings.ReplaceAll(strings.ToLower(r), "_", "-"), "-")
		if w != "" && w[0] != '-' && !seen[w] {
			seen[w] = true
			ws = append(ws, w)
		}
	}
	sort.Strings(ws)
	out := ""
	for _, w := range ws {
		next := w
		if out != "" {
			next = out + "," + w
		}
		if len(next) > MaxReason {
			break
		}
		out = next
	}
	return out
}

// ErrRedirectRefused is wrapped when the server redirected to an address that is not https while TLS is on.
var ErrRedirectRefused = errors.New("redirect refused")

// ErrTooManyRedirects is wrapped when the server redirected more than the shared limit (5) times, every time to https.
var ErrTooManyRedirects = errors.New("too many redirects")

// ErrCertMissing is wrapped by LoadCA when the CA file is not there.
var ErrCertMissing = errors.New("certificate missing")

// LoadCA reads the PEM file of the CA that signed ClickHouse's certificate (key ca.crt of the mounted ConfigMap). Only that CA is
// trusted: the certificate of the server must chain to it. The messages hold fixed text only, never a byte of the file.
func LoadCA(path string) (*x509.CertPool, error) {
	b, err := os.ReadFile(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, errors.Join(ErrCertMissing, errors.New("the CA certificate file is not there"))
	}
	if err != nil {
		return nil, errors.New("the CA certificate file cannot be read")
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(b) {
		return nil, errors.New("the CA certificate file holds no PEM certificate")
	}
	return pool, nil
}

// TLSClient is a copy of base whose transport trusts pool and nothing else.
func TLSClient(base *http.Client, pool *x509.CertPool) *http.Client {
	var tr *http.Transport
	if t, ok := base.Transport.(*http.Transport); ok && t != nil {
		tr = t.Clone()
	} else {
		tr = http.DefaultTransport.(*http.Transport).Clone()
	}
	if tr.TLSClientConfig == nil {
		tr.TLSClientConfig = &tls.Config{}
	}
	tr.TLSClientConfig.RootCAs = pool
	tr.TLSClientConfig.MinVersion = tls.VersionTLS12
	cl := *base
	cl.Transport = tr
	// An https answer that redirects to http on the same host would be followed with the login (Go keeps credentials for the same host):
	// with TLS on only an https redirect is followed, the same rule the chart puller uses.
	cl.CheckRedirect = func(req *http.Request, via []*http.Request) error {
		if err := pull.HTTPSOnlyRedirect(req, via); err != nil {
			if req.URL.Scheme != "https" {
				return errors.Join(ErrRedirectRefused, err)
			}
			return errors.Join(ErrTooManyRedirects, err) // https, so the other rule of the shared check: more than 5
		}
		return nil
	}
	return &cl
}

// TLSRefusal turns a certificate verification failure into one sentence of fixed text, or returns nil for any other error.
func TLSRefusal(err error) error {
	var unknown x509.UnknownAuthorityError
	var host x509.HostnameError
	var invalid x509.CertificateInvalidError
	switch {
	case errors.Is(err, ErrRedirectRefused):
		return errors.New("the server redirected to an address that is not https: the redirect was not followed and no login was sent to it")
	case errors.Is(err, ErrTooManyRedirects):
		return errors.New("the server redirected more than 5 times: the redirects were not followed further")
	case errors.As(err, &unknown):
		return errors.New("the server's certificate is not signed by the CA certificate (ca.crt) this Job trusts")
	case errors.As(err, &host):
		return errors.New("the server's certificate does not match the host name in the endpoint secret key server-url")
	case errors.As(err, &invalid):
		return errors.New("the server's certificate is expired, not yet valid or not allowed for this use")
	}
	return nil
}

// Fetch asks the handler once. Anything but HTTP 200 with exactly one JSON object whose run_id and blueprint echo the
// request, and whose verdict is pass or fail, is an error: pending and invalid_request are errors too, so a run is
// never passed on anything but the handler's own pass with no reasons.
func Fetch(ctx context.Context, hc *http.Client, c Creds, runID, blueprint string, declared []Declared, deadline time.Time) (Outcome, error) {
	q := url.Values{}
	q.Set("param_run_id", runID)
	q.Set("param_blueprint", blueprint)
	q.Set("param_declared", Literal(declared))
	q.Set("param_deadline", deadline.UTC().Format("2006-01-02 15:04:05"))
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(c.ServerURL, "/")+"/sandbox-verdict?"+q.Encode(), nil)
	if err != nil {
		return Outcome{}, errors.New("cannot build the request")
	}
	req.SetBasicAuth(c.Username, c.Password)
	resp, err := hc.Do(req)
	if err != nil {
		// Never wrap err: a url.Error carries the URL, and the request must not leak into logs more than needed.
		var ue *url.Error
		if errors.As(err, &ue) {
			err = ue.Err
		}
		return Outcome{}, fmt.Errorf("request failed: %w", err)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return Outcome{}, fmt.Errorf("reading the answer: %w", err)
	}
	if resp.StatusCode != http.StatusOK {
		return Outcome{}, fmt.Errorf("the endpoint answered HTTP %d", resp.StatusCode)
	}
	dec := json.NewDecoder(bytes.NewReader(bytes.TrimSpace(body)))
	var a answer
	if err := dec.Decode(&a); err != nil || dec.More() {
		return Outcome{}, errors.New("the answer is not exactly one JSON object")
	}
	if a.RunID != runID || a.Blueprint != blueprint {
		return Outcome{}, errors.New("the answer's run_id or blueprint does not echo the request")
	}
	switch a.Verdict {
	case "pass":
		if len(a.Reasons) > 0 {
			return Outcome{}, errors.New("a pass with reasons")
		}
		return Outcome{Verdict: "pass", EvaluatedAt: a.EvaluatedAt}, nil
	case "fail":
		rs := make([]string, len(a.Reasons))
		for i, r := range a.Reasons {
			rs[i] = r.Reason
		}
		return Outcome{Verdict: "fail", Reason: Words(rs), EvaluatedAt: a.EvaluatedAt}, nil
	default:
		return Outcome{}, fmt.Errorf("the verdict is %q, not pass or fail", a.Verdict)
	}
}
