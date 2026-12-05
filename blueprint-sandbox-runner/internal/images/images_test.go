package images

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/chart"
)

func podSpec(images ...string) map[string]any {
	var cs []any
	for _, i := range images {
		cs = append(cs, map[string]any{"name": "c", "image": i})
	}
	return map[string]any{"containers": cs}
}

func TestCollect(t *testing.T) {
	ms := []chart.Manifest{
		{Raw: map[string]any{"kind": "Deployment", "spec": map[string]any{"template": map[string]any{"spec": podSpec("nginx:1.27", "busybox:1")}}}},
		{Raw: map[string]any{"kind": "Pod", "spec": map[string]any{"containers": []any{map[string]any{"image": "nginx:1.27"}},
			"initContainers": []any{map[string]any{"image": "init:2"}}}}},
		{Raw: map[string]any{"kind": "CronJob", "spec": map[string]any{"jobTemplate": map[string]any{"spec": map[string]any{"template": map[string]any{"spec": podSpec("cron:3")}}}}}},
		{Raw: map[string]any{"kind": "ConfigMap", "data": map[string]any{"image": "not-an-image:1"}}},
		{Raw: map[string]any{"kind": "Deployment"}}, // no spec: no panic
	}
	require.Equal(t, []string{"busybox:1", "cron:3", "init:2", "nginx:1.27"}, Collect(ms))
	require.Empty(t, Collect(nil))
}

func TestAnonymousProbe(t *testing.T) {
	const d = "sha256:1111111111111111111111111111111111111111111111111111111111111111"
	var sawAuth bool
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "" {
			sawAuth = true
		}
		switch {
		case r.URL.Path == "/v2/":
		case r.Method == http.MethodHead && r.URL.Path == "/v2/app/manifests/1.0":
			w.Header().Set("Docker-Content-Digest", d)
			w.Header().Set("Content-Type", "application/vnd.oci.image.manifest.v1+json")
			w.Header().Set("Content-Length", "10")
		default:
			w.WriteHeader(404)
		}
	}))
	defer srv.Close()
	host := strings.TrimPrefix(srv.URL, "http://")

	got := Anonymous([]string{host})(context.Background(), []string{host + "/app:1.0", host + "/missing:1", "::bad ref"})
	require.Len(t, got, 3)
	require.Equal(t, d, got[0].Digest)
	require.Empty(t, got[0].Error)
	require.NotEmpty(t, got[1].Error)
	require.Equal(t, "unparseable reference", got[2].Error)
	require.False(t, sawAuth, "the probe must be anonymous")

	// The same host, not listed as plain HTTP: not probed at all.
	got = Anonymous(nil)(context.Background(), []string{host + "/app:1.0"})
	require.Equal(t, "plain HTTP registry not probed", got[0].Error)
	require.Empty(t, got[0].Digest)
}
