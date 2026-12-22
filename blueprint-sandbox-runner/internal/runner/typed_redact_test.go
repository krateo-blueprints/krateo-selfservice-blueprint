package runner

import (
	"bytes"
	"errors"
	"log/slog"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/reason"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/blueprint-sandbox-runner/internal/redact"
)

const marker = "UNIQMARK7731"

// patternHarness is typedHarness with a schema whose pattern rejects the value: the library's text for that quotes the value.
func patternHarness(t *testing.T) *harness {
	h := newHarness(t, build(t, chartSpec{name: "web", version: "1.4.2", values: typedChart,
		schema:    `{"type":"object","properties":{"replicas":{"type":"integer","minimum":1},"name":{"type":"string","pattern":"^[a-z]+$"}}}`,
		templates: map[string]string{"d.yaml": deployTpl}}))
	h.env.Cfg.TypedValues = true
	return h
}

// A typed value must appear in nothing the runner writes: not in a log line and not in the error main() logs, whichever way the run fails.
func TestNoTypedValueReachesTheLogOrTheReason(t *testing.T) {
	cases := map[string]struct {
		doc    string
		reason string
	}{
		// the schema says replicas is an integer; a pattern error (below) quotes the value it rejected
		"schema":  {"replicas: " + marker + "\n", "preflight:sandbox-values:typed-schema"},
		"pattern": {"name: " + marker + "\n", "preflight:sandbox-values:typed-schema"},
		// a document that does not parse: the parser's text can quote a line
		"not yaml":  {"key: ok\n" + marker + ": [a, b\nother: x\n", "preflight:sandbox-values:not-yaml"},
		"not a map": {"- " + marker + "\n", "preflight:sandbox-values:not-a-map"},
		"oversize":  {"k: " + strings.Repeat(marker, 8000) + "\n", "preflight:sandbox-values:oversize"},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			h := patternHarness(t)
			var buf bytes.Buffer
			secrets := &redact.Set{}
			h.env.Secrets = secrets
			h.env.Log = slog.New(redact.Handler(slog.NewTextHandler(&buf, nil), secrets))
			h.env.Typed = &fakeTyped{data: []byte(c.doc), found: true}
			err := h.run()
			h.wantReason(err, c.reason)
			var re *reason.Error
			require.True(t, errors.As(err, &re))
			// what cmd/runner/main.go logs on a failed run, through the same logger
			h.env.Log.Error("run failed", "reason", re.Token, "error", re.Error())
			h.env.Log.Error("internal error", "error", err.Error())
			require.NotContains(t, buf.String(), marker, "a typed value reached the log")
			require.NotContains(t, re.Token, marker)
		})
	}
}

// The control: without the redacting logger the same failures DO quote the value, so the test above proves something.
func TestTheRedactionIsWhatKeepsTheValueOut(t *testing.T) {
	h := patternHarness(t)
	h.env.Typed = &fakeTyped{data: []byte("name: " + marker + "\n"), found: true}
	err := h.run()
	require.Error(t, err)
	require.Contains(t, err.Error(), marker, "the schema error is expected to quote the value; if it stops, this control and the redaction can go")
}

func TestRedactHandlerHidesValuesInMessageAttrsAndGroups(t *testing.T) {
	var buf bytes.Buffer
	s := &redact.Set{}
	s.Add([]byte("a: "+marker+"\nshort: ab\n"), map[string]any{"a": marker, "n": map[string]any{"x": []any{"nested-" + marker}}})
	l := slog.New(redact.Handler(slog.NewJSONHandler(&buf, nil), s)).With("pre", marker)
	l.Info("msg "+marker, "err", errors.New("bad "+marker), "g", slog.GroupValue(slog.String("k", "nested-"+marker)), "n", 5, "s", "ab")
	out := buf.String()
	require.NotContains(t, out, marker)
	require.Contains(t, out, redact.Word)
	require.Contains(t, out, `"s":"ab"`, "a value shorter than redact.MinLen is left alone")
}
