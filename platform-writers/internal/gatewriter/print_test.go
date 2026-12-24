package gatewriter

import (
	"encoding/json"
	"os"
	"testing"

	admv1 "k8s.io/api/admissionregistration/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/utils/ptr"
)

// These tests exist because a fake client does not default: the first real run showed every free slot as "changed by hand", because the API server
// had filled in scope "*" (and more) in what the writer had built. The fixture is the empty slot read back from a real API server (kind, Kubernetes
// v1.37), cleaned of uid and times.

func readBack(t *testing.T) admv1.ValidatingAdmissionPolicy {
	t.Helper()
	b, err := os.ReadFile("testdata/slot-empty-readback.json")
	if err != nil {
		t.Fatal(err)
	}
	var v admv1.ValidatingAdmissionPolicy
	if err := json.Unmarshal(b, &v); err != nil {
		t.Fatal(err)
	}
	return v
}

// applyServerDefaults is what the real API server did to the empty slot (visible in the fixture), written as code so it can be applied to a built spec
// that has no real read-back (a filled slot).
func applyServerDefaults(s admv1.ValidatingAdmissionPolicySpec) admv1.ValidatingAdmissionPolicySpec {
	s = *s.DeepCopy()
	if s.FailurePolicy == nil {
		s.FailurePolicy = ptr.To(admv1.Fail)
	}
	s.MatchConstraints.MatchPolicy = ptr.To(admv1.Equivalent)
	s.MatchConstraints.NamespaceSelector = &metav1.LabelSelector{}
	s.MatchConstraints.ObjectSelector = &metav1.LabelSelector{}
	for i := range s.MatchConstraints.ResourceRules {
		s.MatchConstraints.ResourceRules[i].Scope = ptr.To(admv1.AllScopes)
	}
	return s
}

func TestFixtureShowsTheDefaultsTheServerAdds(t *testing.T) {
	live := readBack(t).Spec
	built := EmptySpec()
	if built.MatchConstraints.MatchPolicy != nil || built.MatchConstraints.NamespaceSelector != nil || built.MatchConstraints.ResourceRules[0].Scope != nil {
		t.Fatal("the built spec must not carry the server's defaults: the test would prove nothing")
	}
	mc := live.MatchConstraints
	if mc.MatchPolicy == nil || *mc.MatchPolicy != admv1.Equivalent || mc.NamespaceSelector == nil || mc.ObjectSelector == nil ||
		mc.ResourceRules[0].Scope == nil || *mc.ResourceRules[0].Scope != admv1.AllScopes {
		t.Fatalf("the fixture is not a read-back from a real server: %+v", mc)
	}
}

func TestPrintOfAnEmptySlotReadBackEqualsTheBuiltOne(t *testing.T) {
	live := readBack(t).Spec
	if Print(live) != Print(EmptySpec()) {
		t.Fatalf("the empty slot as the API server returns it fingerprints differently from the one the writer builds: %s vs %s", Print(live), Print(EmptySpec()))
	}
}

func TestPrintOfAFilledSlotWithServerDefaultsEqualsTheBuiltOne(t *testing.T) {
	l := Level{ACR: "gold", Group: "krateo:loa:2"}
	c := Capability{Capability: "web-delete", ACR: "urn:krateo:loa:2", Label: "Deleting a web",
		Operations: []Operation{{Group: "composition.krateo.io", Resource: "webs", Verbs: []string{"delete"}}}}
	built := SpecFor(l, c)
	if Print(applyServerDefaults(built)) != Print(built) {
		t.Fatal("a filled slot as the API server returns it fingerprints differently from the one the writer builds")
	}
}

func TestPrintNormalisesEachDefaultedField(t *testing.T) {
	base := func() admv1.ValidatingAdmissionPolicySpec {
		return SpecFor(Level{ACR: "gold", Group: "g"}, Capability{Capability: "x", Label: "l", Operations: []Operation{{Group: "composition.krateo.io", Resource: "webs", Verbs: []string{"delete"}}}})
	}
	cases := []struct {
		name string
		with func(s *admv1.ValidatingAdmissionPolicySpec) // the explicit form of the default
	}{
		{"failurePolicy Fail", func(s *admv1.ValidatingAdmissionPolicySpec) { s.FailurePolicy = ptr.To(admv1.Fail) }},
		{"matchPolicy Equivalent", func(s *admv1.ValidatingAdmissionPolicySpec) {
			s.MatchConstraints.MatchPolicy = ptr.To(admv1.Equivalent)
		}},
		{"namespaceSelector {}", func(s *admv1.ValidatingAdmissionPolicySpec) {
			s.MatchConstraints.NamespaceSelector = &metav1.LabelSelector{}
		}},
		{"objectSelector {}", func(s *admv1.ValidatingAdmissionPolicySpec) {
			s.MatchConstraints.ObjectSelector = &metav1.LabelSelector{}
		}},
		{"scope *", func(s *admv1.ValidatingAdmissionPolicySpec) {
			s.MatchConstraints.ResourceRules[0].Scope = ptr.To(admv1.AllScopes)
		}},
		{"excludeResourceRules empty list", func(s *admv1.ValidatingAdmissionPolicySpec) {
			s.MatchConstraints.ExcludeResourceRules = []admv1.NamedRuleWithOperations{}
		}},
		{"resourceNames empty list", func(s *admv1.ValidatingAdmissionPolicySpec) {
			s.MatchConstraints.ResourceRules[0].ResourceNames = []string{}
		}},
		{"matchConditions empty list", func(s *admv1.ValidatingAdmissionPolicySpec) {
			s.MatchConditions = append([]admv1.MatchCondition{}, s.MatchConditions...)
		}},
		{"variables empty list", func(s *admv1.ValidatingAdmissionPolicySpec) { s.Variables = []admv1.Variable{} }},
		{"auditAnnotations empty list", func(s *admv1.ValidatingAdmissionPolicySpec) { s.AuditAnnotations = []admv1.AuditAnnotation{} }},
	}
	for _, c := range cases {
		s := base()
		c.with(&s)
		if Print(s) != Print(base()) {
			t.Errorf("%s: the explicit default fingerprints differently from the unset field", c.name)
		}
	}
	// an empty slot built with empty (not nil) lists, and one without a selector, are the same slot
	e := EmptySpec()
	e.MatchConditions = []admv1.MatchCondition{}
	if Print(e) != Print(EmptySpec()) {
		t.Error("an empty matchConditions list differs from a missing one")
	}
}

func TestPrintStillSeesARealChangeByHand(t *testing.T) {
	base := func() admv1.ValidatingAdmissionPolicySpec {
		return applyServerDefaults(SpecFor(Level{ACR: "gold", Group: "g"}, Capability{Capability: "x", Label: "l", Operations: []Operation{{Group: "composition.krateo.io", Resource: "webs", Verbs: []string{"delete"}}}}))
	}
	cases := []struct {
		name string
		edit func(s *admv1.ValidatingAdmissionPolicySpec)
	}{
		{"another scope", func(s *admv1.ValidatingAdmissionPolicySpec) {
			s.MatchConstraints.ResourceRules[0].Scope = ptr.To(admv1.NamespacedScope)
		}},
		{"another resource", func(s *admv1.ValidatingAdmissionPolicySpec) {
			s.MatchConstraints.ResourceRules[0].Resources = []string{"other"}
		}},
		{"another group", func(s *admv1.ValidatingAdmissionPolicySpec) {
			s.MatchConstraints.ResourceRules[0].APIGroups = []string{"other.example"}
		}},
		{"another operation", func(s *admv1.ValidatingAdmissionPolicySpec) {
			s.MatchConstraints.ResourceRules[0].Operations = []admv1.OperationType{admv1.Create}
		}},
		{"a narrowing resourceNames", func(s *admv1.ValidatingAdmissionPolicySpec) {
			s.MatchConstraints.ResourceRules[0].ResourceNames = []string{"only-this"}
		}},
		{"an excluded rule", func(s *admv1.ValidatingAdmissionPolicySpec) {
			s.MatchConstraints.ExcludeResourceRules = s.MatchConstraints.ResourceRules
		}},
		{"a namespace selector", func(s *admv1.ValidatingAdmissionPolicySpec) {
			s.MatchConstraints.NamespaceSelector = &metav1.LabelSelector{MatchLabels: map[string]string{"a": "b"}}
		}},
		{"an object selector", func(s *admv1.ValidatingAdmissionPolicySpec) {
			s.MatchConstraints.ObjectSelector = &metav1.LabelSelector{MatchLabels: map[string]string{"a": "b"}}
		}},
		{"matchPolicy Exact", func(s *admv1.ValidatingAdmissionPolicySpec) { s.MatchConstraints.MatchPolicy = ptr.To(admv1.Exact) }},
		{"failurePolicy Ignore", func(s *admv1.ValidatingAdmissionPolicySpec) { s.FailurePolicy = ptr.To(admv1.Ignore) }},
		{"a validation expression", func(s *admv1.ValidatingAdmissionPolicySpec) { s.Validations[0].Expression = "true" }},
		{"a match condition", func(s *admv1.ValidatingAdmissionPolicySpec) { s.MatchConditions[0].Expression = "false" }},
		{"no match condition", func(s *admv1.ValidatingAdmissionPolicySpec) { s.MatchConditions = nil }},
		{"a param kind", func(s *admv1.ValidatingAdmissionPolicySpec) {
			s.ParamKind = &admv1.ParamKind{APIVersion: "v1", Kind: "ConfigMap"}
		}},
	}
	want := Print(base())
	for _, c := range cases {
		s := base()
		c.edit(&s)
		if Print(s) == want {
			t.Errorf("%s: a change by hand gives the same fingerprint", c.name)
		}
	}
}
