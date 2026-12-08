package reason

import (
	"errors"
	"math/rand"
	"os"
	"reflect"
	"regexp"
	"testing"
	"testing/quick"
)

func TestSanitizeAlwaysMatchesThePlatformGrammar(t *testing.T) {
	check := func(s string) bool { return Pattern.MatchString(Sanitize(s)) }
	if err := quick.Check(check, &quick.Config{MaxCount: 5000}); err != nil {
		t.Fatal(err)
	}
	// Strings quick does not favour: long, non-UTF-8, control characters, separators the platform splits on.
	rng := rand.New(rand.NewSource(1))
	for i := 0; i < 5000; i++ {
		b := make([]byte, rng.Intn(400))
		for j := range b {
			b[j] = byte(rng.Intn(256))
		}
		if got := Sanitize(string(b)); !Pattern.MatchString(got) {
			t.Fatalf("Sanitize(%q) = %q does not match", b, got)
		}
	}
	for _, s := range []string{"", ";", "\n", "-", ".x", "Kind/Name;DROP", "ÄÖ", string(make([]byte, 1000))} {
		if got := Sanitize(s); !Pattern.MatchString(got) {
			t.Errorf("Sanitize(%q) = %q does not match", s, got)
		}
	}
}

func TestSanitizeTable(t *testing.T) {
	long := ""
	for i := 0; i < 300; i++ {
		long += "a"
	}
	cases := []struct{ in, want string }{
		{"ClusterRole/Foo", "clusterrole/foo"},
		{"a;b", "a.b"},
		{"a b\nc", "a.b.c"},
		{"-lead", "xlead"},
		{":lead", "xlead"},
		{"", "x"},
		{"é", "x."},
		{long, long[:MaxLen]},
		{"verdict:declared-missing,health-not-ok", "verdict:declared-missing,health-not-ok"},
	}
	for _, c := range cases {
		if got := Sanitize(c.in); got != c.want {
			t.Errorf("Sanitize(%q) = %q, want %q", c.in, got, c.want)
		}
	}
	if n := len(Sanitize(long)); n != MaxLen {
		t.Errorf("length %d, want %d", n, MaxLen)
	}
}

func TestEveryConstructorYieldsAValidToken(t *testing.T) {
	cause := errors.New("boom; with \"quotes\"\n")
	errs := []*Error{
		NotFound(cause), Moved(cause), Mismatch(cause), Helm(cause),
		Values(ValuesNotYAML, cause), Values(ValuesNotAMap, nil), Values(ValuesOversize, nil), Values(ValuesSchema, nil),
		ClusterScoped("ClusterRole", "Sandbox;Collector"), ClusterScoped("CustomResourceDefinition", "foos.example.io"),
		ForeignNamespace("ConfigMap", "kube-system", "Name"), NetworkPolicy("Deny All"), NotReady("Deployment", "Web"),
	}
	for _, e := range errs {
		if !Pattern.MatchString(e.Token) {
			t.Errorf("%q does not match", e.Token)
		}
	}
}

func TestTokens(t *testing.T) {
	cases := []struct {
		e    *Error
		want string
	}{
		{NotFound(nil), "preflight:pull:digest-not-found"},
		{Moved(nil), "preflight:digest-moved"},
		{Mismatch(nil), "preflight:name-mismatch"},
		{NotChart(nil), "preflight:not-a-chart"},
		{Helm(nil), "install:helm-failed"},
		{Values(ValuesSchema, nil), "preflight:sandbox-values:schema"},
		{Values(ValuesNotYAML, nil), "preflight:sandbox-values:not-yaml"},
		{Values(ValuesNotAMap, nil), "preflight:sandbox-values:not-a-map"},
		{Values(ValuesOversize, nil), "preflight:sandbox-values:oversize"},
		{ClusterScoped("ClusterRole", "sandbox-collector"), "preflight:cluster-scoped:clusterrole/sandbox-collector"},
		{ForeignNamespace("ConfigMap", "kube-system", "x"), "preflight:foreign-namespace:configmap/kube-system/x"},
		{NetworkPolicy("deny"), "preflight:networkpolicy:deny"},
		{NotReady("Deployment", "web"), "install:not-ready:deployment/web"},
	}
	for _, c := range cases {
		if c.e.Token != c.want {
			t.Errorf("got %q want %q", c.e.Token, c.want)
		}
	}
}

func TestErrorUnwraps(t *testing.T) {
	cause := errors.New("x")
	if !errors.Is(Helm(cause), cause) {
		t.Fatal("cause not unwrapped")
	}
	if Helm(nil).Error() != "install:helm-failed" {
		t.Fatal("bad message")
	}
}

func TestContractRuleIDsAreTheChartsRuleIDs(t *testing.T) {
	// The ids are stable and live in the chart's rules: every message there is blueprint-contract[<id>]. The runner's copy
	// must be exactly that list, in that order, so a new or renamed rule fails here rather than reporting "unknown".
	b, err := os.ReadFile("../../../blueprint-contract/templates/_rules.tpl")
	if err != nil {
		t.Fatal(err)
	}
	var ids []string
	for _, m := range regexp.MustCompile(`message: "blueprint-contract\[([a-z0-9-]+)\]: `).FindAllStringSubmatch(string(b), -1) {
		ids = append(ids, m[1])
	}
	if !reflect.DeepEqual(ids, ContractRuleIDs) {
		t.Fatalf("chart rules %v, runner ids %v", ids, ContractRuleIDs)
	}
	seen := map[string]bool{}
	for _, id := range ids {
		if seen[id] {
			t.Errorf("id %q twice", id)
		}
		seen[id] = true
		if !regexp.MustCompile(`^[a-z0-9]+(-[a-z0-9]+)*$`).MatchString(id) {
			t.Errorf("id %q is not lowercase words joined by -", id)
		}
	}
}

func TestContractDenial(t *testing.T) {
	if ContractDenial(nil) != nil || ContractDenial(errors.New("x")) != nil {
		t.Fatal("not a contract denial")
	}
	cause := errors.New("Policy krateo-blueprint-descriptor-sandbox failed: blueprint-contract[version-v2]: the contract version must be v2.")
	got := ContractDenial(cause)
	if got == nil || got.Token != "install:contract:version-v2" || !errors.Is(got, cause) {
		t.Fatalf("got %+v", got)
	}
	if got := ContractDenial(errors.New("krateo-blueprint-descriptor-sandbox exploded")); got == nil || got.Token != ContractUnknown {
		t.Fatalf("got %+v", got)
	}
}
