package classify

import (
	"testing"

	"github.com/stretchr/testify/require"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime/schema"
	fakediscovery "k8s.io/client-go/discovery/fake"
	clienttesting "k8s.io/client-go/testing"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/chart"
)

type fakeScoper map[string]bool // "group/version/Kind" -> namespaced

func (f fakeScoper) Scope(g schema.GroupVersionKind) (bool, bool) {
	n, ok := f[g.Group+"/"+g.Version+"/"+g.Kind]
	return ok, n
}

var scopes = fakeScoper{
	"/v1/ConfigMap": true, "/v1/Secret": true, "/v1/Namespace": false, "/v1/PersistentVolume": false,
	"apps/v1/Deployment": true, "rbac.authorization.k8s.io/v1/ClusterRole": false,
	"rbac.authorization.k8s.io/v1/ClusterRoleBinding": false, "rbac.authorization.k8s.io/v1/Role": true,
	"networking.k8s.io/v1/NetworkPolicy": true, "networking.k8s.io/v1/Ingress": true,
	"apiextensions.k8s.io/v1/CustomResourceDefinition":               false,
	"admissionregistration.k8s.io/v1/ValidatingWebhookConfiguration": false,
}

func obj(apiVersion, kind, ns, name string) chart.Manifest {
	md := map[string]any{"name": name}
	if ns != "" {
		md["namespace"] = ns
	}
	return chart.Manifest{Raw: map[string]any{"apiVersion": apiVersion, "kind": kind, "metadata": md}}
}

const runNS = "bp-sbx-r0123456789ab"

func TestRefusals(t *testing.T) {
	crd := obj("apiextensions.k8s.io/v1", "CustomResourceDefinition", "", "foos.example.io")
	crd.CRD = true
	cases := []struct {
		name string
		ms   []chart.Manifest
		want string // "" = installable
	}{
		{"clean chart", []chart.Manifest{obj("v1", "ConfigMap", "", "a"), obj("apps/v1", "Deployment", runNS, "web")}, ""},
		{"explicit own namespace is fine", []chart.Manifest{obj("v1", "ConfigMap", runNS, "a")}, ""},
		{"cluster role", []chart.Manifest{obj("rbac.authorization.k8s.io/v1", "ClusterRole", "", "Sandbox-Collector")}, "preflight:cluster-scoped:clusterrole/sandbox-collector"},
		{"cluster role binding", []chart.Manifest{obj("rbac.authorization.k8s.io/v1", "ClusterRoleBinding", "", "x")}, "preflight:cluster-scoped:clusterrolebinding/x"},
		{"namespace object", []chart.Manifest{obj("v1", "Namespace", "", "other")}, "preflight:cluster-scoped:namespace/other"},
		{"persistent volume", []chart.Manifest{obj("v1", "PersistentVolume", "", "pv")}, "preflight:cluster-scoped:persistentvolume/pv"},
		{"webhook configuration", []chart.Manifest{obj("admissionregistration.k8s.io/v1", "ValidatingWebhookConfiguration", "", "w")}, "preflight:cluster-scoped:validatingwebhookconfiguration/w"},
		{"crds directory", []chart.Manifest{crd}, "preflight:cluster-scoped:customresourcedefinition/foos.example.io"},
		{"cluster-scoped object that names a namespace", []chart.Manifest{obj("rbac.authorization.k8s.io/v1", "ClusterRole", "kube-system", "x")}, "preflight:cluster-scoped:clusterrole/x"},
		{"foreign namespace", []chart.Manifest{obj("v1", "ConfigMap", "kube-system", "x")}, "preflight:foreign-namespace:configmap/kube-system/x"},
		{"foreign namespace on a deployment", []chart.Manifest{obj("apps/v1", "Deployment", "krateo-system", "Web")}, "preflight:foreign-namespace:deployment/krateo-system/web"},
		{"network policy", []chart.Manifest{obj("networking.k8s.io/v1", "NetworkPolicy", "", "allow-all")}, "preflight:networkpolicy:allow-all"},
		{"network policy in own namespace", []chart.Manifest{obj("networking.k8s.io/v1", "NetworkPolicy", runNS, "np")}, "preflight:networkpolicy:np"},
		{"network policy in a foreign namespace is foreign first", []chart.Manifest{obj("networking.k8s.io/v1", "NetworkPolicy", "default", "np")}, "preflight:foreign-namespace:networkpolicy/default/np"},
		{"ingress is not a network policy", []chart.Manifest{obj("networking.k8s.io/v1", "Ingress", "", "i")}, ""},
		{"a kind from another group named NetworkPolicy is not refused as one", []chart.Manifest{obj("cilium.io/v2", "NetworkPolicy", "", "n")}, ""},
		{"unknown kind is not refused here", []chart.Manifest{obj("example.io/v1", "Foo", "", "f")}, ""},
		{"unknown kind in a foreign namespace is refused", []chart.Manifest{obj("example.io/v1", "Foo", "other", "f")}, "preflight:foreign-namespace:foo/other/f"},
		{"object without a parseable apiVersion", []chart.Manifest{obj("a/b/c", "Thing", "other", "t")}, "preflight:foreign-namespace:thing/other/t"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			r := Classify(c.ms, runNS, scopes)
			if c.want == "" {
				require.Nil(t, r.Refusal)
				return
			}
			require.NotNil(t, r.Refusal)
			require.Equal(t, c.want, r.Refusal.Token)
		})
	}
}

func TestFirstOffenderIsDeterministic(t *testing.T) {
	ms := []chart.Manifest{
		obj("v1", "ConfigMap", "zzz", "late"),
		obj("rbac.authorization.k8s.io/v1", "ClusterRole", "", "b"),
		obj("rbac.authorization.k8s.io/v1", "ClusterRole", "", "a"),
		obj("networking.k8s.io/v1", "NetworkPolicy", "", "np"),
	}
	want := "preflight:cluster-scoped:clusterrole/a"
	for i := 0; i < 20; i++ {
		// A different input order must not change the answer.
		rot := append(append([]chart.Manifest{}, ms[i%len(ms):]...), ms[:i%len(ms)]...)
		r := Classify(rot, runNS, scopes)
		require.Equal(t, want, r.Refusal.Token)
	}
	// Sorted by kind: a ConfigMap offender comes before a NetworkPolicy one.
	r := Classify([]chart.Manifest{obj("networking.k8s.io/v1", "NetworkPolicy", "", "np"), obj("v1", "ConfigMap", "zzz", "c")}, runNS, scopes)
	require.Equal(t, "preflight:foreign-namespace:configmap/zzz/c", r.Refusal.Token)
}

func TestObjectsAndUnknownKinds(t *testing.T) {
	hook := obj("v1", "ConfigMap", "", "h")
	hook.Hook = true
	r := Classify([]chart.Manifest{obj("example.io/v1", "Foo", "", "f"), hook, obj("example.io/v1", "Bar", "", "b")}, runNS, scopes)
	require.Nil(t, r.Refusal)
	require.Equal(t, []string{"Bar", "Foo"}, r.UnknownKinds)
	require.Len(t, r.Objects, 3)
	require.Equal(t, "Bar", r.Objects[0].Kind)
	require.True(t, r.Objects[1].Hook)
}

func TestDiscoveryScoper(t *testing.T) {
	fd := &fakediscovery.FakeDiscovery{Fake: &clienttesting.Fake{}}
	fd.Resources = []*metav1.APIResourceList{
		{GroupVersion: "v1", APIResources: []metav1.APIResource{
			{Name: "configmaps", Kind: "ConfigMap", Namespaced: true},
			{Name: "namespaces", Kind: "Namespace", Namespaced: false},
			{Name: "namespaces/status", Kind: "Namespace", Namespaced: true}, // subresource: ignored
		}},
		{GroupVersion: "rbac.authorization.k8s.io/v1", APIResources: []metav1.APIResource{{Name: "clusterroles", Kind: "ClusterRole"}}},
	}
	s, err := NewDiscoveryScoper(fd)
	require.NoError(t, err)
	known, ns := s.Scope(schema.GroupVersionKind{Version: "v1", Kind: "ConfigMap"})
	require.True(t, known)
	require.True(t, ns)
	known, ns = s.Scope(schema.GroupVersionKind{Version: "v1", Kind: "Namespace"})
	require.True(t, known)
	require.False(t, ns, "the subresource must not override the resource")
	known, ns = s.Scope(schema.GroupVersionKind{Group: "rbac.authorization.k8s.io", Version: "v1", Kind: "ClusterRole"})
	require.True(t, known)
	require.False(t, ns)
	known, _ = s.Scope(schema.GroupVersionKind{Group: "example.io", Version: "v1", Kind: "Foo"})
	require.False(t, known)
}
