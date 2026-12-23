// Package reason holds the closed vocabulary of failure tokens the runner reports and the one function that builds
// them. A token is written to the runner pod's annotation krateo.io/sandbox-reason and read back by the platform,
// which accepts only ^[a-z0-9][a-z0-9:._/,-]{0,120}$, so every token is built through Sanitize and no code path
// writes a token by hand.
package reason

import (
	"fmt"
	"regexp"
	"strings"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/contract"
)

// MaxLen is the longest token the platform accepts (1 + 120 characters).
const MaxLen = 121

// Pattern is the platform's token grammar.
var Pattern = regexp.MustCompile(`^[a-z0-9][a-z0-9:._/,-]{0,120}$`)

// The tokens without a variable part. NameMismatch means only that Chart.yaml's name or version differs from what was
// registered; NotAChart means the digest does not name a single-layer Helm chart, or names a library chart.
const (
	PullDigestNotFound = "preflight:pull:digest-not-found"
	DigestMoved        = "preflight:digest-moved"
	NameMismatch       = "preflight:name-mismatch"
	NotAChart          = "preflight:not-a-chart"
	HelmFailed         = "install:helm-failed"
)

// The tokens of the contract check (install:contract:<id>), reported only for a run whose namespace carries the contract
// stamp. The ids are the stable ids of the blueprint-contract chart's rules (templates/_rules.tpl, each message carries
// its id as blueprint-contract[<id>]); ContractRuleIDs is the runner's copy, tested against that file.
const (
	ContractDescriptorMissing = "install:contract:descriptor-missing"
	ContractDescriptorCount   = "install:contract:descriptor-count"
	ContractUnknown           = "install:contract:unknown"
)

// ContractRuleIDs are the ids the blueprint-contract chart gives its descriptor rules, in rule order.
var ContractRuleIDs = []string{
	"parse", "version-v2", "sections-missing", "rolemapping", "capabilities", "ticketing-queue", "usage-metrics", "health-https", "ticketing-queue-annotation",
}

// The <why> of preflight:sandbox-values:<why>.
// They come from contract/sandbox-values.json, the single source of truth for the rule.
var (
	ValuesNotYAML  = contract.SandboxValuesRule.Reasons["notYaml"].Code
	ValuesNotAMap  = contract.SandboxValuesRule.Reasons["notAMap"].Code
	ValuesOversize = contract.SandboxValuesRule.Reasons["oversize"].Code
	ValuesSchema   = contract.SandboxValuesRule.Reasons["schema"].Code
	// The run was stamped as having typed values and the copy is absent or empty / the merged values fail the schema while typed values were present.
	ValuesTypedMissing = contract.SandboxValuesRule.Reasons["typedMissing"].Code
	ValuesTypedSchema  = contract.SandboxValuesRule.Reasons["typedSchema"].Code
)

// Error is a failure the runner reports as a reason: the process exits 1 after annotating its pod with Token. Any
// other error is an internal one (exit 2, no reason).
type Error struct {
	Token string
	Cause error
}

func (e *Error) Error() string {
	if e.Cause == nil {
		return e.Token
	}
	return fmt.Sprintf("%s: %v", e.Token, e.Cause)
}

func (e *Error) Unwrap() error { return e.Cause }

// New returns an Error whose token is s, sanitized.
func New(s string, cause error) *Error { return &Error{Token: Sanitize(s), Cause: cause} }

func NotFound(cause error) *Error { return New(PullDigestNotFound, cause) }
func Moved(cause error) *Error    { return New(DigestMoved, cause) }
func Mismatch(cause error) *Error { return New(NameMismatch, cause) }
func NotChart(cause error) *Error { return New(NotAChart, cause) }
func Helm(cause error) *Error     { return New(HelmFailed, cause) }
func Values(why string, cause error) *Error {
	return New(contract.SandboxValuesRule.ReasonPrefix+why, cause)
}

// Contract is install:contract:<id> for a known rule id, install:contract:unknown for any other.
func Contract(id string) *Error {
	for _, k := range ContractRuleIDs {
		if k == id {
			return New("install:contract:"+id, nil)
		}
	}
	return New(ContractUnknown, nil)
}

var contractID = regexp.MustCompile(`blueprint-contract\[([a-z0-9-]+)\]`)

// contractPolicy is the sandbox policy a contract refusal comes from; its name is in Kyverno's refusal even when the rule
// message is not (an evaluation error, such as malformed YAML, carries no rule id).
const contractPolicy = "krateo-blueprint-descriptor-sandbox"

// ContractDenial reports whether err is the blueprint-contract chart's sandbox policy refusing a descriptor, and with
// which token: install:contract:<id> for the first rule id the message names (when it is one the runner knows), else
// install:contract:unknown. It returns nil for any other error.
func ContractDenial(err error) *Error {
	if err == nil {
		return nil
	}
	msg := err.Error()
	m := contractID.FindStringSubmatch(msg)
	if m == nil {
		if !strings.Contains(msg, contractPolicy) {
			return nil
		}
		return New(ContractUnknown, err)
	}
	e := Contract(m[1])
	e.Cause = err
	return e
}

// ClusterScoped is preflight:cluster-scoped:<kind>/<name>.
func ClusterScoped(kind, name string) *Error {
	return New("preflight:cluster-scoped:"+kind+"/"+name, nil)
}

// ForeignNamespace is preflight:foreign-namespace:<kind>/<namespace>/<name>.
func ForeignNamespace(kind, namespace, name string) *Error {
	return New("preflight:foreign-namespace:"+kind+"/"+namespace+"/"+name, nil)
}

// NetworkPolicy is preflight:networkpolicy:<name>: a blueprint may not ship its own NetworkPolicy.
func NetworkPolicy(name string) *Error { return New("preflight:networkpolicy:"+name, nil) }

// NotReady is install:not-ready:<kind>/<name>.
func NotReady(kind, name string) *Error { return New("install:not-ready:"+kind+"/"+name, nil) }

// Sanitize turns any string into a token the platform accepts: ASCII letters are lowercased, every character
// outside [a-z0-9:._/,-] (including every non-ASCII byte, ';' and newlines) becomes '.', the result is cut to
// MaxLen, and a first character that is not a letter or digit is replaced by 'x'. The empty string becomes "x".
func Sanitize(s string) string {
	var b strings.Builder
	for i := 0; i < len(s) && b.Len() < MaxLen; i++ {
		c := s[i]
		switch {
		case c >= 'A' && c <= 'Z':
			c += 'a' - 'A'
		case c >= 'a' && c <= 'z', c >= '0' && c <= '9',
			c == ':', c == '.', c == '_', c == '/', c == ',', c == '-':
		default:
			c = '.'
		}
		b.WriteByte(c)
	}
	out := b.String()
	if out == "" {
		return "x"
	}
	if c := out[0]; !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9') {
		out = "x" + out[1:]
	}
	return out
}
