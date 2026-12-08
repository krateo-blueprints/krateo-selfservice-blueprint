package runner

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
	"helm.sh/helm/v3/pkg/chartutil"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/chart"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/descriptor"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/reason"
)

// descriptorTpl is what a conforming blueprint chart renders: a ConfigMap named after the Helm release, labelled as a descriptor.
const descriptorTpl = `apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ .Release.Name }}-blueprint-descriptor
  labels:
    krateo.io/blueprint-descriptor: "true"
data:
  blueprintContract.yaml: |
    version: v2
`

// renderedLister answers "which descriptor ConfigMaps did the install create" by rendering the blueprint chart the way Helm
// does for the runner's release (the blueprint's name) in the run namespace, so the name the runner expects is checked
// against what a chart really renders, not against a string the test wrote twice.
type renderedLister struct {
	t       *testing.T
	archive []byte
	release string
	ns      string
	err     error
	calls   int
}

func (l *renderedLister) Descriptors(_ context.Context, namespace string) ([]string, error) {
	l.calls++
	if l.err != nil {
		return nil, l.err
	}
	require.Equal(l.t, l.ns, namespace, "the descriptor is looked for in the run namespace")
	c, err := chart.Load(l.archive)
	require.NoError(l.t, err)
	vals, err := chart.BuildValues(c, map[string]any{}, l.release, l.ns, chartutil.DefaultCapabilities)
	require.NoError(l.t, err)
	ms, err := chart.Render(c, vals.Render, chartutil.DefaultCapabilities, fakeCluster{}.Render())
	require.NoError(l.t, err)
	var names []string
	for _, m := range ms {
		if str(m.Raw["kind"]) != "ConfigMap" {
			continue
		}
		meta, _ := m.Raw["metadata"].(map[string]any)
		labels, _ := meta["labels"].(map[string]any)
		if labels[descriptor.ContractLabel] == "true" {
			names = append(names, str(meta["name"]))
		}
	}
	return names, nil
}

func str(v any) string { s, _ := v.(string); return s }

func contractHarness(t *testing.T, templates map[string]string) (*harness, *renderedLister) {
	t.Helper()
	templates["deploy.yaml"] = deployTpl
	archive := build(t, chartSpec{name: "web", version: "1.4.2", templates: templates})
	h := newHarness(t, archive)
	h.env.Cfg.ContractVersion = "v2"
	l := &renderedLister{t: t, archive: archive, release: "web", ns: runNS}
	h.env.Contract = l
	return h, l
}

func TestContractNameIsWhatTheChartRendersForTheRunnersRelease(t *testing.T) {
	h, l := contractHarness(t, map[string]string{"descriptor.yaml": descriptorTpl})
	names, err := l.Descriptors(context.Background(), runNS)
	require.NoError(t, err)
	require.Equal(t, []string{"web-blueprint-descriptor"}, names)
	require.Equal(t, descriptor.ExpectedName(h.env.Cfg.Blueprint), names[0])
	require.Equal(t, "web-blueprint-descriptor", descriptor.ExpectedName("web"))
}

func TestContractDescriptorPresentPasses(t *testing.T) {
	h, l := contractHarness(t, map[string]string{"descriptor.yaml": descriptorTpl})
	require.NoError(t, h.run())
	require.Equal(t, 1, l.calls)
	// The check is made right after the install and before readiness; the run then goes on to the descriptor and the hold.
	require.Equal(t, []string{"install:sandbox-collector", "ready:deployment/sandbox-collector", "dry-run:web", "install:web", "ready:configmap/web-blueprint-descriptor", "descriptor"}, h.order)
}

func TestContractDescriptorAssertions(t *testing.T) {
	other := strings.ReplaceAll(descriptorTpl, "{{ .Release.Name }}-blueprint-descriptor", "extra-descriptor")
	cases := []struct {
		name      string
		templates map[string]string
		want      string
	}{
		{"the chart renders no descriptor", map[string]string{}, "install:contract:descriptor-missing"},
		{"a descriptor under another name is not the descriptor", map[string]string{"d.yaml": other}, "install:contract:descriptor-missing"},
		{"the label is missing from the descriptor", map[string]string{"d.yaml": strings.ReplaceAll(descriptorTpl, `krateo.io/blueprint-descriptor: "true"`, `app: x`)}, "install:contract:descriptor-missing"},
		{"the label value is not true", map[string]string{"d.yaml": strings.ReplaceAll(descriptorTpl, `"true"`, `"false"`)}, "install:contract:descriptor-missing"},
		{"two labelled ConfigMaps, one of them the descriptor", map[string]string{"d.yaml": descriptorTpl, "e.yaml": other}, "install:contract:descriptor-count"},
		{"two labelled ConfigMaps, neither the descriptor", map[string]string{"d.yaml": strings.ReplaceAll(descriptorTpl, "{{ .Release.Name }}-blueprint-descriptor", "one"), "e.yaml": other}, "install:contract:descriptor-count"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			h, _ := contractHarness(t, c.templates)
			h.wantReason(h.run(), c.want)
			require.Empty(t, h.desc.got, "a failed contract writes no descriptor")
			require.NotContains(t, h.order, "ready:configmap/web-blueprint-descriptor")
		})
	}
}

func TestContractAssertionIsNotMadeWithoutTheStamp(t *testing.T) {
	archive := okBlueprint(t) // renders no descriptor at all
	h := newHarness(t, archive)
	l := &renderedLister{t: t, archive: archive, release: "web", ns: runNS}
	h.env.Contract = l
	require.NoError(t, h.run())
	require.Zero(t, l.calls, "a run without the stamp never looks for a descriptor")

	h = newHarness(t, archive)
	require.NoError(t, h.run(), "and needs no lister")
}

func TestContractListerFailuresAreInternalErrors(t *testing.T) {
	h, l := contractHarness(t, map[string]string{"descriptor.yaml": descriptorTpl})
	l.err = errors.New("apiserver down")
	err := h.run()
	var re *reason.Error
	require.Error(t, err)
	require.False(t, errors.As(err, &re), "a failure to look is not a verdict about the chart")

	h, _ = contractHarness(t, map[string]string{"descriptor.yaml": descriptorTpl})
	h.env.Contract = nil
	err = h.run()
	require.Error(t, err)
	require.False(t, errors.As(err, &re), "a stamped run without a lister is a platform defect")
}

// kyvernoDenial is a refusal as the API server relays it through Helm.
func kyvernoDenial(msg string) error {
	return fmt.Errorf(`admission webhook "vpol.validate.kyverno.svc-fail" denied the request: Policy krateo-blueprint-descriptor-sandbox failed: %s`, msg)
}

func TestContractDenialBecomesTheRuleId(t *testing.T) {
	for _, id := range reason.ContractRuleIDs {
		for _, where := range []string{"dry-run", "install"} {
			t.Run(id+"/"+where, func(t *testing.T) {
				h, _ := contractHarness(t, map[string]string{"descriptor.yaml": descriptorTpl})
				err := kyvernoDenial("blueprint-contract[" + id + "]: something is wrong.")
				if where == "dry-run" {
					h.inst.dryErr["web"] = err
				} else {
					h.inst.installErr["web"] = err
				}
				h.wantReason(h.run(), "install:contract:"+id)
				require.Empty(t, h.desc.got)
			})
		}
	}
}

func TestContractDenialTokens(t *testing.T) {
	cases := []struct {
		name string
		err  error
		want string
	}{
		{"the first rule named wins", kyvernoDenial("blueprint-contract[ticketing-queue]: a; blueprint-contract[health-https]: b"), "install:contract:ticketing-queue"},
		{"an id the runner does not know", kyvernoDenial("blueprint-contract[brand-new-rule]: x"), "install:contract:unknown"},
		{"an id with hostile characters is not an id", kyvernoDenial("blueprint-contract[Bad;Id]: x"), "install:contract:unknown"},
		{"the sandbox policy refused with no rule id (an evaluation error)", kyvernoDenial("error converting YAML to JSON"), "install:contract:unknown"},
		{"another policy's refusal naming a rule id is still the contract (the id is the platform's)", errors.New("denied: blueprint-contract[parse]: x"), "install:contract:parse"},
		{"an unrelated failure", errors.New(`pods "x" is forbidden: violates PodSecurity`), "install:helm-failed"},
		{"a failure that only mentions the chart blueprint-contract", errors.New("chart blueprint-contract failed to render"), "install:helm-failed"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			h, _ := contractHarness(t, map[string]string{"descriptor.yaml": descriptorTpl})
			h.inst.installErr["web"] = c.err
			h.wantReason(h.run(), c.want)
		})
	}
}

func TestContractDenialWithoutTheStampIsAPlainInstallFailure(t *testing.T) {
	h := newHarness(t, okBlueprint(t))
	h.inst.installErr["web"] = kyvernoDenial("blueprint-contract[ticketing-queue]: x")
	h.wantReason(h.run(), "install:helm-failed")
}

func TestEveryContractTokenFitsTheReasonGrammar(t *testing.T) {
	tokens := []string{reason.ContractDescriptorMissing, reason.ContractDescriptorCount, reason.ContractUnknown}
	for _, id := range reason.ContractRuleIDs {
		tokens = append(tokens, reason.Contract(id).Token)
	}
	for _, tok := range tokens {
		require.Regexp(t, `^install:contract:[a-z0-9-]+$`, tok)
		require.LessOrEqual(t, len(tok), reason.MaxLen)
		// The write-back accepts install:* tokens of at most 110 characters after the prefix, lowercase.
		require.Regexp(t, `^(preflight|install):[a-z0-9:._/,-]{0,110}$`, tok)
		require.True(t, reason.Pattern.MatchString(tok))
	}
	require.Equal(t, "install:contract:unknown", reason.Contract("not-a-rule").Token)
	require.Equal(t, "install:contract:unknown", reason.Contract("").Token)
}
