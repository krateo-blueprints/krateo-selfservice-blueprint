package runner

import (
	"context"
	"errors"
	"testing"

	"github.com/stretchr/testify/require"
)

// fakeTyped serves the run's copy of the typed values: the bytes it holds NOW, and how many times it was read.
type fakeTyped struct {
	data  []byte
	found bool
	err   error
	reads int
	// after is what the source "changes to" once the first read has happened (a later write by an approver).
	after []byte
}

func (f *fakeTyped) Typed(context.Context, string) ([]byte, bool, error) {
	f.reads++
	d := f.data
	if f.after != nil {
		f.data = f.after
	}
	return d, f.found, f.err
}

type fakeAnn map[string]string

func (f fakeAnn) SetAnnotation(_ context.Context, k, v string) error { f[k] = v; return nil }

const typedChart = "replicas: 3\nextra: from-default\n"

func typedHarness(t *testing.T, sandbox string) *harness {
	h := newHarness(t, build(t, chartSpec{name: "web", version: "1.4.2", values: typedChart, hasSandbox: sandbox != "", sandboxValues: sandbox,
		schema:    `{"type":"object","properties":{"replicas":{"type":"integer","minimum":1}}}`,
		templates: map[string]string{"d.yaml": deployTpl}}))
	h.env.Cfg.TypedValues = true
	return h
}

func (h *harness) blueprintValues() map[string]any {
	for _, c := range h.inst.calls {
		if c.release == "web" && c.op == "install" {
			return c.values
		}
	}
	return nil
}

func TestTypedValuesAreMergedOverTheChartFile(t *testing.T) {
	h := typedHarness(t, "replicas: 1\nextra: from-file\n")
	h.env.Typed = &fakeTyped{data: []byte("replicas: 2\n"), found: true}
	ann := fakeAnn{}
	h.env.Annotate = ann
	require.NoError(t, h.run())
	require.Equal(t, float64(2), h.blueprintValues()["replicas"], "typed wins over the chart file")
	require.Equal(t, "from-file", h.blueprintValues()["extra"], "what was not typed stays the chart file's")
	require.Regexp(t, `^[0-9a-f]{64}$`, ann[ChartFileHashAnnotation])
}

func TestChartFileHashIsAbsentWhenTheChartHasNone(t *testing.T) {
	h := typedHarness(t, "")
	h.env.Typed = &fakeTyped{data: []byte("replicas: 2\n"), found: true}
	ann := fakeAnn{}
	h.env.Annotate = ann
	require.NoError(t, h.run())
	require.Equal(t, "absent", ann[ChartFileHashAnnotation])
}

// The copy is read ONCE, at the start; a change to the source after that cannot reach the running test.
func TestTypedValuesAreReadOnce(t *testing.T) {
	h := typedHarness(t, "")
	ft := &fakeTyped{data: []byte("replicas: 2\n"), found: true, after: []byte("replicas: 9\n")}
	h.env.Typed = ft
	require.NoError(t, h.run())
	require.Equal(t, 1, ft.reads)
	require.Equal(t, float64(2), h.blueprintValues()["replicas"])
	// CONTROL: a reader that is asked twice would see the change, so the test above proves the single read.
	b, _, _ := ft.Typed(context.Background(), "ns")
	require.Equal(t, "replicas: 9\n", string(b))
}

func TestStampedRunWithoutACopyIsTypedMissing(t *testing.T) {
	for name, ft := range map[string]TypedReader{
		"absent":        &fakeTyped{found: false},
		"empty":         &fakeTyped{data: []byte(""), found: true},
		"comments only": &fakeTyped{data: []byte("# nothing\n"), found: true},
		"no reader":     nil,
	} {
		h := typedHarness(t, "")
		h.env.Typed = ft
		err := h.run()
		h.wantReason(err, "preflight:sandbox-values:typed-missing")
		require.Empty(t, h.inst.calls, name+": nothing is installed")
	}
}

func TestUnstampedRunReadsNothing(t *testing.T) {
	h := typedHarness(t, "")
	h.env.Cfg.TypedValues = false
	ft := &fakeTyped{data: []byte("replicas: 2\n"), found: true}
	h.env.Typed = ft
	require.NoError(t, h.run())
	require.Equal(t, 0, ft.reads)
	_, has := h.blueprintValues()["replicas"]
	require.False(t, has, "no stamp, no typed values: the old behaviour (the chart default stays the chart's)")
}

func TestTypedValuesThatBreakTheSchemaAreTypedSchema(t *testing.T) {
	h := typedHarness(t, "")
	h.env.Typed = &fakeTyped{data: []byte("replicas: 0\n"), found: true}
	h.wantReason(h.run(), "preflight:sandbox-values:typed-schema")
	// CONTROL: the same schema failure without typed values stays the old reason.
	h2 := newHarness(t, build(t, chartSpec{name: "web", version: "1.4.2", values: "replicas: 0\n",
		schema:    `{"type":"object","properties":{"replicas":{"type":"integer","minimum":1}}}`,
		templates: map[string]string{"d.yaml": deployTpl}}))
	h2.wantReason(h2.run(), "preflight:sandbox-values:schema")
}

func TestTypedValuesThatAreNotAMapKeepTheirReason(t *testing.T) {
	h := typedHarness(t, "")
	h.env.Typed = &fakeTyped{data: []byte("- 1\n"), found: true}
	h.wantReason(h.run(), "preflight:sandbox-values:not-a-map")
}

func TestAReadErrorIsInternalNotAReason(t *testing.T) {
	h := typedHarness(t, "")
	h.env.Typed = &fakeTyped{err: errors.New("boom")}
	err := h.run()
	require.Error(t, err)
	require.NotContains(t, err.Error(), "preflight:")
}

func TestTheCollectorNeverGetsTypedValues(t *testing.T) {
	h := typedHarness(t, "")
	ft := &fakeTyped{data: []byte("replicas: 2\n"), found: true}
	h.env.Typed = ft
	require.NoError(t, h.run())
	require.Equal(t, 1, ft.reads, "one read for the blueprint, none for the collector")
	for _, c := range h.inst.calls {
		if c.release == "sandbox-collector" {
			_, has := c.values["replicas"]
			require.False(t, has)
		}
	}
}
