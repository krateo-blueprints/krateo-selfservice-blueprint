package classify

import (
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/discovery"
)

// DiscoveryScoper reads the scope of every served kind from API discovery (/api and /apis), which every
// authenticated identity may read: no CustomResourceDefinition read is needed.
type DiscoveryScoper struct {
	namespaced map[schema.GroupVersionKind]bool
}

// NewDiscoveryScoper lists the served resources once. A group whose aggregated API is down is skipped (its kinds
// are then unknown, which the server dry run reports); a failure to discover anything is an error.
func NewDiscoveryScoper(d discovery.ServerResourcesInterface) (*DiscoveryScoper, error) {
	_, lists, err := d.ServerGroupsAndResources()
	if err != nil && !discovery.IsGroupDiscoveryFailedError(err) {
		return nil, err
	}
	s := &DiscoveryScoper{namespaced: map[schema.GroupVersionKind]bool{}}
	for _, l := range lists {
		gv, perr := schema.ParseGroupVersion(l.GroupVersion)
		if perr != nil {
			continue
		}
		for _, r := range l.APIResources {
			if len(r.Name) > 0 && containsSlash(r.Name) { // a subresource such as deployments/status
				continue
			}
			s.namespaced[gv.WithKind(r.Kind)] = r.Namespaced
		}
	}
	return s, nil
}

func containsSlash(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] == '/' {
			return true
		}
	}
	return false
}

// Scope implements Scoper.
func (s *DiscoveryScoper) Scope(gvk schema.GroupVersionKind) (known, namespaced bool) {
	n, ok := s.namespaced[gvk]
	return ok, n
}
