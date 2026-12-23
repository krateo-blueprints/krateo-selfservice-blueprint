// Package tags decides which labels the namespace tag setter owns on which namespace.
//
// The decision (Plan) is a pure function of two complete readings: the live NamespaceTagRequest objects and the tenant
// namespaces with the label keys this program already owns. Nothing here talks to the API server.
package namespacetags

import (
	"fmt"
	"regexp"
	"sort"
	"strings"
)

// Request is one NamespaceTagRequest as read from the API server.
type Request struct {
	Name      string
	Namespace string // spec.namespace: the namespace to label
	Key       string
	Value     string
	// Phase and Message are the status the request has now (to avoid writing it again).
	Phase   string
	Message string
}

// Namespace is one tenant namespace as read from the API server.
type Namespace struct {
	Name   string
	Labels map[string]string
	// Owned is the set of label keys the setter's own field manager owns today (from managedFields).
	Owned map[string]bool
}

var (
	nsRe    = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`)
	keyRe   = regexp.MustCompile(`^([a-z0-9]([-a-z0-9.]*[a-z0-9])?/)?[a-z0-9]([-a-z0-9.]*[a-z0-9])?$`)
	valueRe = regexp.MustCompile(`^([A-Za-z0-9]([-A-Za-z0-9_.]*[A-Za-z0-9])?)?$`)
)

// Limits shared with the CRD schema (the CRD is the first check, this is the second).
const (
	MaxKeyLen   = 63
	MaxValueLen = 63
)

// RequestName is the only name a request may have for (namespace, key). The name must be a DNS name, so '/' cannot
// become ".." and "." or "-" cannot stand for '/': they all occur in keys. The key is therefore escaped: "-" becomes
// "-0", "." becomes "-1", "/" becomes "-2". After that a "-" is always followed by a digit that says what it stood for,
// so the mapping can be read back and two different keys never give one name. The namespace has no ".", so the first "."
// ends it. A key of at most 63 characters gives at most 126 characters, a name at most 190.
func RequestName(namespace, key string) string {
	k := strings.ReplaceAll(key, "-", "-0")
	k = strings.ReplaceAll(k, ".", "-1")
	k = strings.ReplaceAll(k, "/", "-2")
	return namespace + "." + k
}

// Validate returns the reason a request must not be acted on, or "". reserved is the list of substrings a key must not
// contain (for example "kubernetes.io/"); tenantLabel is the tenant label key.
func Validate(r Request, reserved []string, tenantLabel string) string {
	if len(r.Namespace) == 0 || len(r.Namespace) > 63 || !nsRe.MatchString(r.Namespace) {
		return "spec.namespace is not a namespace name"
	}
	if len(r.Key) == 0 || len(r.Key) > MaxKeyLen || !keyRe.MatchString(r.Key) {
		return "spec.key is not an allowed label key (lowercase letters, digits, '-', '.', one optional '/')"
	}
	if len(r.Value) > MaxValueLen || !valueRe.MatchString(r.Value) {
		return "spec.value is not an allowed label value"
	}
	if r.Key == tenantLabel {
		return "this label key is reserved for the platform"
	}
	for _, s := range reserved {
		if s != "" && strings.Contains(r.Key, s) {
			return "this label key is reserved for the platform"
		}
	}
	if r.Name != RequestName(r.Namespace, r.Key) {
		return fmt.Sprintf("the name of the request must be %q", RequestName(r.Namespace, r.Key))
	}
	return ""
}

// Verdict is what the program tells the person about one request.
type Verdict struct {
	Request string
	Phase   string // Applied or Refused
	Message string
}

// Action is one apply the setter must make: set exactly Labels as the labels this manager owns on Namespace.
type Action struct {
	Namespace string
	Labels    map[string]string // empty = release every key this manager owns
	Releases  []string          // keys this manager owns today that the new apply no longer names
}

// Result of Plan.
type Result struct {
	Actions  []Action
	Verdicts []Verdict
	// Tripped is set when the plan would release more keys than MaxReleases in one pass; Actions is then empty.
	Tripped string
}

// Plan computes the actions for one complete reading. A request that fails Validate, or that names a namespace that is
// not in tenants, gets a Refused verdict and contributes nothing: so a label this manager owns for a request that
// became invalid is released like one whose request is gone. Keys the manager does not own are never named, never
// released.
func Plan(reqs []Request, tenants map[string]Namespace, reserved []string, tenantLabel string, maxReleases int) Result {
	var res Result
	desired := map[string]map[string]string{}
	byKey := map[string]map[string][]string{} // ns -> key -> request names
	for _, r := range reqs {
		if why := Validate(r, reserved, tenantLabel); why != "" {
			res.Verdicts = append(res.Verdicts, Verdict{r.Name, "Refused", why})
			continue
		}
		if _, ok := tenants[r.Namespace]; !ok {
			res.Verdicts = append(res.Verdicts, Verdict{r.Name, "Refused", "the namespace is not a tenant namespace"})
			continue
		}
		if byKey[r.Namespace] == nil {
			byKey[r.Namespace] = map[string][]string{}
			desired[r.Namespace] = map[string]string{}
		}
		byKey[r.Namespace][r.Key] = append(byKey[r.Namespace][r.Key], r.Name)
		desired[r.Namespace][r.Key] = r.Value
	}
	// Two live requests for one key cannot exist when the CRD enforces the name; if they do, name neither.
	for ns, keys := range byKey {
		for k, names := range keys {
			if len(names) > 1 {
				delete(desired[ns], k)
				sort.Strings(names)
				for _, n := range names {
					res.Verdicts = append(res.Verdicts, Verdict{n, "Refused", "more than one request names this label key in this namespace"})
				}
			}
		}
	}
	names := make([]string, 0, len(tenants))
	for n := range tenants {
		names = append(names, n)
	}
	sort.Strings(names)
	releases := 0
	for _, n := range names {
		ns := tenants[n]
		want := desired[n]
		var rel []string
		for k := range ns.Owned {
			if _, ok := want[k]; !ok {
				rel = append(rel, k)
			}
		}
		sort.Strings(rel)
		need := len(rel) > 0
		for k, v := range want {
			if cur, ok := ns.Labels[k]; !ok || cur != v || !ns.Owned[k] {
				need = true
			}
		}
		if !need {
			continue
		}
		releases += len(rel)
		labels := map[string]string{}
		for k, v := range want {
			labels[k] = v
		}
		res.Actions = append(res.Actions, Action{Namespace: n, Labels: labels, Releases: rel})
	}
	if maxReleases > 0 && releases > maxReleases {
		res.Tripped = fmt.Sprintf("this pass would release %d labels (limit %d); nothing was changed", releases, maxReleases)
		res.Actions = nil
	}
	return res
}
