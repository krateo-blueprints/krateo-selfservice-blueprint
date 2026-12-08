package helmx

import (
	"context"
	"io"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	"helm.sh/helm/v3/pkg/action"
	"helm.sh/helm/v3/pkg/chart"
	"helm.sh/helm/v3/pkg/chartutil"
	kubefake "helm.sh/helm/v3/pkg/kube/fake"
	"helm.sh/helm/v3/pkg/storage"
	"helm.sh/helm/v3/pkg/storage/driver"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/version"
	fakediscovery "k8s.io/client-go/discovery/fake"
	clienttesting "k8s.io/client-go/testing"
)

func testChart() *chart.Chart {
	return &chart.Chart{
		Metadata:  &chart.Metadata{APIVersion: "v2", Name: "web", Version: "1.0.0", Type: "application"},
		Templates: []*chart.File{{Name: "templates/cm.yaml", Data: []byte("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cfg\ndata:\n  who: {{ .Values.who | quote }}\n")}},
		Values:    map[string]any{"who": "default"},
	}
}

func fakeConfig(store *storage.Storage) func(string) (*action.Configuration, error) {
	return func(string) (*action.Configuration, error) {
		return &action.Configuration{
			Releases: store, KubeClient: &kubefake.PrintingKubeClient{Out: io.Discard},
			Capabilities: chartutil.DefaultCapabilities, Log: func(string, ...any) {},
		}, nil
	}
}

func TestRealInstallRecordsAReleaseInTheRunNamespaceAndDryRunDoesNot(t *testing.T) {
	store := storage.Init(driver.NewMemory())
	h := Real{Config: fakeConfig(store)}
	req := InstallRequest{Chart: testChart(), Release: "web", Namespace: "bp-sbx-r1", Values: map[string]any{"who": "sandbox"}, Timeout: time.Minute}

	require.NoError(t, h.DryRun(context.Background(), req))
	_, err := store.Last("web")
	require.Error(t, err, "a dry run must not record a release")

	req.Chart = testChart()
	require.NoError(t, h.Install(context.Background(), req))
	rel, err := store.Last("web")
	require.NoError(t, err)
	require.Equal(t, "bp-sbx-r1", rel.Namespace)
	require.Contains(t, rel.Manifest, `who: "sandbox"`)
	// The caller's values map is not mutated by Helm.
	require.Equal(t, map[string]any{"who": "sandbox"}, req.Values)
}

func TestRealInstallRefusesAReleaseNameInUse(t *testing.T) {
	store := storage.Init(driver.NewMemory())
	h := Real{Config: fakeConfig(store)}
	req := InstallRequest{Chart: testChart(), Release: "web", Namespace: "ns", Timeout: time.Minute}
	require.NoError(t, h.Install(context.Background(), req))
	req.Chart = testChart()
	require.Error(t, h.Install(context.Background(), req))
}

func TestRealInstallSkipsCRDs(t *testing.T) {
	c := testChart()
	c.Files = []*chart.File{{Name: "crds/foo.yaml", Data: []byte("apiVersion: apiextensions.k8s.io/v1\nkind: CustomResourceDefinition\nmetadata:\n  name: foos.example.io\n")}}
	store := storage.Init(driver.NewMemory())
	require.NoError(t, Real{Config: fakeConfig(store)}.Install(context.Background(), InstallRequest{Chart: c, Release: "web", Namespace: "ns", Timeout: time.Minute}))
	rel, err := store.Last("web")
	require.NoError(t, err)
	require.False(t, strings.Contains(rel.Manifest, "CustomResourceDefinition"))
}

func TestCapabilitiesFromDiscovery(t *testing.T) {
	fd := &fakediscovery.FakeDiscovery{Fake: &clienttesting.Fake{}}
	fd.FakedServerVersion = &version.Info{Major: "1", Minor: "33", GitVersion: "v1.33.2"}
	fd.Resources = []*metav1.APIResourceList{{GroupVersion: "apps/v1", APIResources: []metav1.APIResource{{Name: "deployments", Kind: "Deployment", Namespaced: true}}}}
	caps, err := CapabilitiesFrom(fd)
	require.NoError(t, err)
	require.Equal(t, "v1.33.2", caps.KubeVersion.Version)
	require.True(t, caps.APIVersions.Has("apps/v1"))
	require.True(t, caps.APIVersions.Has("apps/v1/Deployment"))
}
