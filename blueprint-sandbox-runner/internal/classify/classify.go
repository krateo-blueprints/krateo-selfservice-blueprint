// Package classify decides, before anything is written, whether a rendered chart may be installed into a run
// namespace (design step 2.4): no cluster-scoped object, no object in another namespace, no NetworkPolicy.
package classify

import (
	"sort"
	"strings"

	"k8s.io/apimachinery/pkg/runtime/schema"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/chart"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/reason"
)

// Scoper answers from API discovery whether a kind is namespaced.
type Scoper interface {
	// Scope returns known=false for a kind the cluster does not serve (its CRD is not installed).
	Scope(gvk schema.GroupVersionKind) (known, namespaced bool)
}

// Object identifies one rendered object.
type Object struct {
	APIVersion string
	Kind       string
	Namespace  string
	Name       string
	Hook       bool
	CRD        bool
}

// Result is the outcome of classifying a render.
type Result struct {
	// Refusal is the first offender in sorted order (kind, namespace, name), nil if the chart may be installed.
	Refusal *reason.Error
	// Objects is every object, sorted.
	Objects []Object
	// UnknownKinds are the kinds discovery does not serve. Not refused here: the server dry run reports them.
	UnknownKinds []string
}

// Classify applies the three refusals to ms for a release in runNS.
func Classify(ms []chart.Manifest, runNS string, s Scoper) Result {
	var res Result
	for _, m := range ms {
		res.Objects = append(res.Objects, objectOf(m))
	}
	sort.SliceStable(res.Objects, func(i, j int) bool {
		a, b := res.Objects[i], res.Objects[j]
		if ka, kb := strings.ToLower(a.Kind), strings.ToLower(b.Kind); ka != kb {
			return ka < kb
		}
		if a.Namespace != b.Namespace {
			return a.Namespace < b.Namespace
		}
		return a.Name < b.Name
	})
	unknown := map[string]bool{}
	for _, o := range res.Objects {
		known, namespaced := s.Scope(gvkOf(o.APIVersion, o.Kind))
		if !known && !o.CRD {
			unknown[o.Kind] = true
		}
		switch {
		case o.CRD || (known && !namespaced):
			if res.Refusal == nil {
				res.Refusal = reason.ClusterScoped(o.Kind, o.Name)
			}
		case o.Namespace != "" && o.Namespace != runNS:
			if res.Refusal == nil {
				res.Refusal = reason.ForeignNamespace(o.Kind, o.Namespace, o.Name)
			}
		case isNetworkPolicy(o):
			if res.Refusal == nil {
				res.Refusal = reason.NetworkPolicy(o.Name)
			}
		}
	}
	for k := range unknown {
		res.UnknownKinds = append(res.UnknownKinds, k)
	}
	sort.Strings(res.UnknownKinds)
	return res
}

func isNetworkPolicy(o Object) bool {
	g := gvkOf(o.APIVersion, o.Kind)
	return g.Kind == "NetworkPolicy" && g.Group == "networking.k8s.io"
}

func objectOf(m chart.Manifest) Object {
	md, _ := m.Raw["metadata"].(map[string]any)
	s := func(v any) string { x, _ := v.(string); return x }
	return Object{
		APIVersion: s(m.Raw["apiVersion"]), Kind: s(m.Raw["kind"]),
		Namespace: s(md["namespace"]), Name: s(md["name"]), Hook: m.Hook, CRD: m.CRD,
	}
}

func gvkOf(apiVersion, kind string) schema.GroupVersionKind {
	gv, err := schema.ParseGroupVersion(apiVersion)
	if err != nil {
		return schema.GroupVersionKind{Kind: kind}
	}
	return gv.WithKind(kind)
}
