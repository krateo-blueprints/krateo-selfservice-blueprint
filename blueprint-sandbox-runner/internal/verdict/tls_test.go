package verdict

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"log/slog"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"sync/atomic"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

// A throwaway CA and a server certificate it signs, made here.
type testCA struct {
	cert *x509.Certificate
	key  *ecdsa.PrivateKey
	pem  []byte
}

func newCA(t *testing.T, name string) testCA {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	require.NoError(t, err)
	tpl := &x509.Certificate{
		SerialNumber: big.NewInt(time.Now().UnixNano()), Subject: pkix.Name{CommonName: name},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tpl, tpl, &key.PublicKey, key)
	require.NoError(t, err)
	cert, err := x509.ParseCertificate(der)
	require.NoError(t, err)
	return testCA{cert: cert, key: key, pem: pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})}
}

func (ca testCA) serverCert(t *testing.T, ip string) tls.Certificate {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	require.NoError(t, err)
	tpl := &x509.Certificate{
		SerialNumber: big.NewInt(time.Now().UnixNano() + 1), Subject: pkix.Name{CommonName: "server"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		IPAddresses: []net.IP{net.ParseIP(ip)},
	}
	der, err := x509.CreateCertificate(rand.Reader, tpl, ca.cert, &key.PublicKey, ca.key)
	require.NoError(t, err)
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}
}

const passBody = `{"verdict":"pass","reasons":[],"run_id":"` + run + `","blueprint":"` + bp + `","evaluated_at":"2026-12-05T08:16:00Z"}`

func tlsServer(t *testing.T, ca testCA, ip string, seen *atomic.Int32) *httptest.Server {
	srv := httptest.NewUnstartedServer(handler(t, 200, passBody, seen))
	srv.TLS = &tls.Config{Certificates: []tls.Certificate{ca.serverCert(t, ip)}}
	srv.StartTLS()
	t.Cleanup(srv.Close)
	return srv
}

func caFile(t *testing.T, b []byte) string {
	p := filepath.Join(t.TempDir(), "ca.crt")
	require.NoError(t, os.WriteFile(p, b, 0o444))
	return p
}

// runTLS runs the verdict Job with TLS on against serverURL, trusting the CA file at ca ("" = a path that does not exist).
func runTLS(t *testing.T, serverURL, ca string) (error, *bytes.Buffer) {
	var logs bytes.Buffer
	d, _ := deps(t, serverURL, job(cond("Complete")))
	d.Log = slog.New(slog.NewTextHandler(&logs, nil))
	if ca == "" {
		ca = filepath.Join(t.TempDir(), "ca.crt")
	}
	cfg, err := LoadConfig(env(map[string]string{"TLS_ENABLED": "true", "CA_FILE": ca, "CA_CONFIGMAP": "krateo-internal-ca", "ATTEMPTS": "1"}))
	require.NoError(t, err)
	return Run(context.Background(), d, cfg), &logs
}

func TestTLSRightCAPasses(t *testing.T) {
	ca := newCA(t, "test-ca")
	var seen atomic.Int32
	srv := tlsServer(t, ca, "127.0.0.1", &seen)
	d, kube := deps(t, srv.URL, job(cond("Complete")))
	cfg, err := LoadConfig(env(map[string]string{"TLS_ENABLED": "true", "CA_FILE": caFile(t, ca.pem), "CA_CONFIGMAP": "krateo-internal-ca"}))
	require.NoError(t, err)
	require.NoError(t, Run(context.Background(), d, cfg))
	require.Equal(t, "pass", result(t, kube).Data["verdict"])
	require.EqualValues(t, 1, seen.Load())
}

func TestTLSWrongCAIsRefusedAndNamesTheCertificate(t *testing.T) {
	ca, other := newCA(t, "test-ca"), newCA(t, "other-ca")
	var seen atomic.Int32
	srv := tlsServer(t, ca, "127.0.0.1", &seen)
	err, logs := runTLS(t, srv.URL, caFile(t, other.pem))
	require.Error(t, err)
	require.Contains(t, err.Error(), "the server's certificate is not signed by the CA certificate (ca.crt) this Job trusts")
	require.Contains(t, logs.String(), "not signed by the CA certificate")
	require.EqualValues(t, 0, seen.Load(), "the request must not reach the handler")
	require.NotContains(t, err.Error(), "pw-test")
	require.NotContains(t, err.Error(), srv.URL)
}

func TestTLSWithoutAnyCAStopsAndNamesTheCertificate(t *testing.T) {
	ca := newCA(t, "test-ca")
	var seen atomic.Int32
	srv := tlsServer(t, ca, "127.0.0.1", &seen)
	err, logs := runTLS(t, srv.URL, "") // the ConfigMap is not mounted: the optional volume is empty
	require.Error(t, err)
	require.ErrorIs(t, err, ErrCertMissing)
	require.Contains(t, logs.String(), "certificate missing: ca.crt of ConfigMap krateo-internal-ca/krateo-sandbox-verdict")
	require.EqualValues(t, 0, seen.Load(), "no call at all, neither encrypted nor open")
}

func TestTLSNeverFallsBackToTheOpenConnection(t *testing.T) {
	ca := newCA(t, "test-ca")
	var seen atomic.Int32
	plain := httptest.NewServer(handler(t, 200, passBody, &seen))
	defer plain.Close()
	// an http address while TLS is on: stopped, and nothing is sent to it
	err, _ := runTLS(t, plain.URL, caFile(t, ca.pem))
	require.Error(t, err)
	require.Contains(t, err.Error(), "TLS is on and the endpoint secret key server-url is not an https address")
	require.EqualValues(t, 0, seen.Load())
	// a CA file that holds no certificate: stopped as well, and the message never carries the file
	bad := caFile(t, []byte("ca-sentinel not a pem"))
	err, _ = runTLS(t, plain.URL, bad)
	require.Error(t, err)
	require.Contains(t, err.Error(), "holds no PEM certificate")
	require.NotContains(t, err.Error(), "ca-sentinel")
	require.EqualValues(t, 0, seen.Load())
}

func TestTLSWrongHostName(t *testing.T) {
	ca := newCA(t, "test-ca")
	srv := tlsServer(t, ca, "127.0.0.2", nil) // a certificate for another address than the one dialled
	err, _ := runTLS(t, srv.URL, caFile(t, ca.pem))
	require.Error(t, err)
	require.Contains(t, err.Error(), "does not match the host name")
}

func TestTLSOffIsAsBefore(t *testing.T) {
	var seen atomic.Int32
	srv := httptest.NewServer(handler(t, 200, passBody, &seen))
	defer srv.Close()
	d, kube := deps(t, srv.URL, job(cond("Complete")))
	// a CA file named in the environment is ignored while TLS is off
	cfg, err := LoadConfig(env(map[string]string{"CA_FILE": "/nonexistent/ca.crt"}))
	require.NoError(t, err)
	require.False(t, cfg.TLS)
	require.NoError(t, Run(context.Background(), d, cfg))
	require.Equal(t, "pass", result(t, kube).Data["verdict"])
	_, err = LoadConfig(env(map[string]string{"TLS_ENABLED": "maybe"}))
	require.Error(t, err)
	_, err = LoadConfig(env(map[string]string{"TLS_ENABLED": "true"}))
	require.Error(t, err, "TLS on needs CA_FILE")
}

func TestHostMeteredWithTLSOnAsksNothingAndNeedsNoCA(t *testing.T) {
	d, kube := deps(t, "", job(cond("Complete")))
	cfg, err := LoadConfig(env(map[string]string{"METERING": "host", "TLS_ENABLED": "true", "CA_FILE": "/nonexistent/ca.crt"}))
	require.NoError(t, err)
	require.NoError(t, Run(context.Background(), d, cfg))
	require.Equal(t, "install-only", result(t, kube).Data["verdict"])
}

// redirectingPair: an https server that answers every call with a redirect to a plain http server (same host, another port). The plain
// server counts the calls it gets and whether the login came along.
func redirectingPair(t *testing.T, ca testCA) (https *httptest.Server, plainCalls, withLogin *atomic.Int32) {
	plainCalls, withLogin = new(atomic.Int32), new(atomic.Int32)
	plain := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		plainCalls.Add(1)
		if _, _, ok := r.BasicAuth(); ok {
			withLogin.Add(1)
		}
		http.Error(w, "plain", http.StatusInternalServerError)
	}))
	t.Cleanup(plain.Close)
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, plain.URL+r.URL.RequestURI(), http.StatusFound)
	}))
	srv.TLS = &tls.Config{Certificates: []tls.Certificate{ca.serverCert(t, "127.0.0.1")}}
	srv.StartTLS()
	t.Cleanup(srv.Close)
	return srv, plainCalls, withLogin
}

func TestTLSRedirectToPlainHTTPIsRefused(t *testing.T) {
	ca := newCA(t, "test-ca")
	srv, plainCalls, _ := redirectingPair(t, ca)
	err, logs := runTLS(t, srv.URL, caFile(t, ca.pem))
	require.Error(t, err)
	require.Contains(t, err.Error(), "the server redirected to an address that is not https: the redirect was not followed")
	require.Contains(t, logs.String(), "redirected to an address that is not https")
	require.EqualValues(t, 0, plainCalls.Load(), "the plain server must never be called")
}

// The planted control: the same scenario with a client that has no redirect check follows the redirect and hands the login to the plain
// server. If that did not happen, the test above would prove nothing.
func TestPlantedControlWithoutTheCheckTheRedirectIsFollowed(t *testing.T) {
	ca := newCA(t, "test-ca")
	srv, plainCalls, withLogin := redirectingPair(t, ca)
	pool, err := LoadCA(caFile(t, ca.pem))
	require.NoError(t, err)
	hc := TLSClient(http.DefaultClient, pool)
	hc.CheckRedirect = nil // the planted fault: no check
	_, ferr := Fetch(context.Background(), hc, Creds{ServerURL: srv.URL, Username: "sandbox-reader", Password: "pw-test"}, run, bp, nil, time.Now())
	require.Error(t, ferr) // the plain server answers 500
	require.EqualValues(t, 1, plainCalls.Load(), "without the check the plain server IS called")
	require.EqualValues(t, 1, withLogin.Load(), "and it receives the login")
}

// A chain of https redirects is followed (up to the limit); a longer one is refused with its own sentence, not the one about http.
func httpsRedirectChain(t *testing.T, ca testCA, hops int, seen *atomic.Int32) *httptest.Server {
	inner := handler(t, 200, passBody, seen)
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n, _ := strconv.Atoi(r.URL.Query().Get("hop"))
		if n < hops {
			q := r.URL.Query()
			q.Set("hop", strconv.Itoa(n+1))
			http.Redirect(w, r, r.URL.Path+"?"+q.Encode(), http.StatusFound)
			return
		}
		inner.ServeHTTP(w, r)
	}))
	srv.TLS = &tls.Config{Certificates: []tls.Certificate{ca.serverCert(t, "127.0.0.1")}}
	srv.StartTLS()
	t.Cleanup(srv.Close)
	return srv
}

func TestTLSFollowsAShortChainOfHTTPSRedirects(t *testing.T) {
	ca := newCA(t, "test-ca")
	var seen atomic.Int32
	srv := httpsRedirectChain(t, ca, 3, &seen)
	err, _ := runTLS(t, srv.URL, caFile(t, ca.pem))
	require.NoError(t, err)
	require.EqualValues(t, 1, seen.Load())
}

func TestTLSTooLongAChainOfRedirectsHasItsOwnSentence(t *testing.T) {
	ca := newCA(t, "test-ca")
	var seen atomic.Int32
	srv := httpsRedirectChain(t, ca, 50, &seen)
	err, logs := runTLS(t, srv.URL, caFile(t, ca.pem))
	require.Error(t, err)
	require.Contains(t, err.Error(), "the server redirected more than 5 times")
	require.NotContains(t, err.Error(), "not https")
	require.Contains(t, logs.String(), "redirected more than 5 times")
	require.EqualValues(t, 0, seen.Load())
}
