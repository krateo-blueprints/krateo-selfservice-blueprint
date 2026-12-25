package gatewriter

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"sort"
	"strings"

	admv1 "k8s.io/api/admissionregistration/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/utils/ptr"
)

// SlotPrefix is the fixed name part of a slot: krateo-bp-gate-slot-01, -02, ... The chart creates exactly these, and the writer's RBAC names exactly these.
const SlotPrefix = "krateo-bp-gate-slot-"

// SlotName is the name of slot i (1-based).
func SlotName(i int) string { return fmt.Sprintf("%s%02d", SlotPrefix, i) }

// Annotation keys the writer sets on a slot.
const (
	AnnOwner = "krateo.io/gate-owner" // "<record>/<capability>", empty or absent for a free slot
	AnnPrint = "krateo.io/gate-print" // fingerprint of the spec the writer wrote
)

// DenialPrefix is the contract text the portal matches. It is byte exact: krateo:step-up-required acr=<acr> capability=<capability>; <label>.
const DenialPrefix = "krateo:step-up-required acr="

// Message is the denial text of a capability.
func Message(l Level, c Capability) string {
	return DenialPrefix + l.ACR + " capability=" + c.Capability + "; " + c.Label
}

func verbOps(verbs []string) []admv1.OperationType {
	set := map[admv1.OperationType]bool{}
	for _, v := range verbs {
		switch v {
		case "create":
			set[admv1.Create] = true
		case "update", "patch":
			set[admv1.Update] = true
		case "delete", "deletecollection":
			set[admv1.Delete] = true
		case "connect":
			set[admv1.Connect] = true
		}
	}
	var out []admv1.OperationType
	for _, o := range []admv1.OperationType{admv1.Create, admv1.Update, admv1.Delete, admv1.Connect} {
		if set[o] {
			out = append(out, o)
		}
	}
	return out
}

// exempt builds the condition under which the gate applies: not for a "system:" user (a machine), and not for a member of one of the exempt groups
// (by default system:masters; an empty list exempts no group). Only a person who is in none of them and has not reached the level is refused. The
// names were checked by ParseExempt (no quote or backslash), so they stand between single quotes as they are; for the default the text is the one
// this program has always written.
func exempt(groups []string) string {
	if groups == nil {
		groups = DefaultExempt
	}
	if len(groups) == 0 {
		return "!(request.userInfo.username.startsWith('system:'))"
	}
	conds := make([]string, len(groups))
	for i, g := range groups {
		conds[i] = "g == '" + g + "'"
	}
	return "!(request.userInfo.username.startsWith('system:') || (has(request.userInfo.groups) && request.userInfo.groups.exists(g, " + strings.Join(conds, " || ") + ")))"
}

// Spec is the part of a policy the writer owns.
func SpecFor(l Level, c Capability) admv1.ValidatingAdmissionPolicySpec {
	var rules []admv1.NamedRuleWithOperations
	ops := append([]Operation(nil), c.Operations...)
	sort.Slice(ops, func(i, j int) bool { return ops[i].Group+"/"+ops[i].Resource < ops[j].Group+"/"+ops[j].Resource })
	for _, o := range ops {
		rules = append(rules, admv1.NamedRuleWithOperations{RuleWithOperations: admv1.RuleWithOperations{
			Operations: verbOps(o.Verbs),
			Rule:       admv1.Rule{APIGroups: []string{o.Group}, APIVersions: []string{"*"}, Resources: []string{o.Resource}},
		}})
	}
	return admv1.ValidatingAdmissionPolicySpec{
		FailurePolicy:    ptr.To(admv1.Fail),
		MatchConstraints: &admv1.MatchResources{ResourceRules: rules},
		MatchConditions:  []admv1.MatchCondition{{Name: "not-a-machine", Expression: exempt(l.Exempt)}},
		Validations: []admv1.Validation{{
			Expression: "has(request.userInfo.groups) && request.userInfo.groups.exists(g, g == '" + l.Group + "')",
			Message:    Message(l, c),
			Reason:     ptr.To(metav1.StatusReasonForbidden),
		}},
	}
}

// EmptySpec is a free slot: it matches a resource that cannot exist and refuses nothing.
func EmptySpec() admv1.ValidatingAdmissionPolicySpec {
	return admv1.ValidatingAdmissionPolicySpec{
		FailurePolicy: ptr.To(admv1.Fail),
		MatchConstraints: &admv1.MatchResources{ResourceRules: []admv1.NamedRuleWithOperations{{RuleWithOperations: admv1.RuleWithOperations{
			Operations: []admv1.OperationType{admv1.Create},
			Rule:       admv1.Rule{APIGroups: []string{"gate-slot.invalid"}, APIVersions: []string{"v1"}, Resources: []string{"nothing"}},
		}}}},
		Validations: []admv1.Validation{{Expression: "true"}},
	}
}

// Canonical is the spec as the API server stores and returns it: every field the server fills in by itself is filled in here too, and an empty list is a
// missing list, so the spec the writer BUILDS and the spec it READS BACK hash the same. The defaults are those of
// k8s.io/kubernetes/pkg/apis/admissionregistration/v1/defaults.go (v1.37.0): SetDefaults_ValidatingAdmissionPolicySpec (failurePolicy Fail),
// SetDefaults_MatchResources (matchPolicy Equivalent, namespaceSelector {} and objectSelector {}) and SetDefaults_Rule (scope "*", on every rule of
// resourceRules and excludeResourceRules). Nothing else of a ValidatingAdmissionPolicySpec is defaulted. A fake client does not default, which is why the
// tests also use a spec read back from a real API server (testdata/).
func Canonical(in admv1.ValidatingAdmissionPolicySpec) admv1.ValidatingAdmissionPolicySpec {
	s := *in.DeepCopy()
	if s.FailurePolicy == nil {
		s.FailurePolicy = ptr.To(admv1.Fail)
	}
	if mc := s.MatchConstraints; mc != nil {
		if mc.MatchPolicy == nil {
			mc.MatchPolicy = ptr.To(admv1.Equivalent)
		}
		if mc.NamespaceSelector == nil {
			mc.NamespaceSelector = &metav1.LabelSelector{}
		}
		if mc.ObjectSelector == nil {
			mc.ObjectSelector = &metav1.LabelSelector{}
		}
		for _, rules := range []*[]admv1.NamedRuleWithOperations{&mc.ResourceRules, &mc.ExcludeResourceRules} {
			if len(*rules) == 0 {
				*rules = nil
			}
			for i := range *rules {
				r := &(*rules)[i]
				if r.Scope == nil {
					r.Scope = ptr.To(admv1.AllScopes)
				}
				if len(r.ResourceNames) == 0 {
					r.ResourceNames = nil
				}
			}
		}
	}
	if len(s.MatchConditions) == 0 {
		s.MatchConditions = nil
	}
	if len(s.Variables) == 0 {
		s.Variables = nil
	}
	if len(s.AuditAnnotations) == 0 {
		s.AuditAnnotations = nil
	}
	return s
}

// Print fingerprints the whole canonical spec (every field of it, so a change made by hand anywhere in it is seen and put back, including a narrowed
// resourceNames, an excluded rule, a namespace or object selector, a changed matchPolicy or failurePolicy).
func Print(s admv1.ValidatingAdmissionPolicySpec) string {
	b, _ := json.Marshal(Canonical(s))
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:8])
}

// BindingSpec is the one fixed binding of a slot: Deny, no parameters, no namespace selector.
func BindingSpec(slot string) admv1.ValidatingAdmissionPolicyBindingSpec {
	return admv1.ValidatingAdmissionPolicyBindingSpec{PolicyName: slot, ValidationActions: []admv1.ValidationAction{admv1.Deny}}
}
