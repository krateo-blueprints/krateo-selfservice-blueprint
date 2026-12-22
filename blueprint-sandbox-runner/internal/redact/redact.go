// Package redact keeps the typed test values out of everything the runner writes. A person types them in the portal; a YAML or
// schema error, a Helm failure or a descriptor the chart prints can quote them, and a log line is read by people who may not
// have written them. The runner registers the values it was given, and the logger replaces each of them with a fixed word.
package redact

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
)

// number finds a numeric token anywhere in a raw line, whatever stands next to it (a brace, a bracket, a comma, a quote): a one-line JSON document
// has no line break to cut a value at, so splitting on ":" leaves "123456}". Signs, decimals and exponents are part of the token.
var number = regexp.MustCompile(`[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?`)

// Word replaces a value. It says nothing about the value.
const Word = "[typed value]"

// MinLen is the shortest value that is replaced: a one- or two-character value ("a", "3") would also match in every ordinary word,
// and a replacement of that kind makes a log unreadable without hiding anything.
const MinLen = 4

// Set is the values to hide. The zero value is empty and usable; it is safe for concurrent use.
type Set struct {
	mu   sync.RWMutex
	vals []string
}

// Add registers the typed document (the raw bytes) and the values parsed from it. Both are used: the raw lines, because a parse
// error quotes a line of a document that never parsed, and the parsed scalars, because a schema or template error quotes one value.
func (s *Set) Add(raw []byte, parsed map[string]any) {
	var add []string
	for _, line := range strings.Split(string(raw), "\n") {
		line = strings.TrimSpace(line)
		add = append(add, line)
		if i := strings.Index(line, ":"); i >= 0 {
			add = append(add, strings.TrimSpace(line[i+1:]), strings.Trim(strings.TrimSpace(line[i+1:]), `"'`))
		}
		add = append(add, strings.Trim(strings.TrimPrefix(line, "- "), `"'`))
		for _, n := range number.FindAllString(line, -1) {
			add = append(add, n, strings.TrimLeft(n, "+-"))
		}
	}
	var walk func(v any)
	walk = func(v any) {
		switch t := v.(type) {
		case string:
			add = append(add, t)
		case float64:
			add = append(add, strconv.FormatFloat(t, 'f', -1, 64), strconv.FormatFloat(t, 'g', -1, 64), strconv.FormatFloat(-t, 'f', -1, 64))
		case float32, int, int8, int16, int32, int64, uint, uint8, uint16, uint32, uint64, json.Number:
			add = append(add, fmt.Sprint(t), strings.TrimLeft(fmt.Sprint(t), "-"))
		case map[string]any:
			for _, x := range t {
				walk(x)
			}
		case []any:
			for _, x := range t {
				walk(x)
			}
		}
	}
	walk(parsed)
	s.mu.Lock()
	defer s.mu.Unlock()
	seen := map[string]bool{}
	for _, v := range s.vals {
		seen[v] = true
	}
	for _, v := range add {
		if len(v) >= MinLen && !seen[v] {
			seen[v] = true
			s.vals = append(s.vals, v)
		}
	}
	// the longest first, so a value that contains another is replaced whole
	sort.Slice(s.vals, func(i, j int) bool { return len(s.vals[i]) > len(s.vals[j]) })
}

// String replaces every registered value in text.
func (s *Set) String(text string) string {
	if s == nil {
		return text
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, v := range s.vals {
		if strings.Contains(text, v) {
			text = strings.ReplaceAll(text, v, Word)
		}
	}
	return text
}

type handler struct {
	inner slog.Handler
	set   *Set
}

// Handler wraps a slog handler: the message and every string attribute (an error is turned into its text) go through the set.
func Handler(inner slog.Handler, set *Set) slog.Handler { return handler{inner, set} }

func (h handler) Enabled(ctx context.Context, l slog.Level) bool { return h.inner.Enabled(ctx, l) }

func (h handler) clean(a slog.Attr) slog.Attr {
	a.Value = a.Value.Resolve()
	switch a.Value.Kind() {
	case slog.KindString:
		return slog.String(a.Key, h.set.String(a.Value.String()))
	case slog.KindGroup:
		g := a.Value.Group()
		out := make([]slog.Attr, len(g))
		for i, x := range g {
			out[i] = h.clean(x)
		}
		return slog.Attr{Key: a.Key, Value: slog.GroupValue(out...)}
	case slog.KindAny:
		if err, ok := a.Value.Any().(error); ok {
			return slog.String(a.Key, h.set.String(err.Error()))
		}
		return slog.String(a.Key, h.set.String(a.Value.String()))
	}
	return a
}

func (h handler) Handle(ctx context.Context, r slog.Record) error {
	n := slog.NewRecord(r.Time, r.Level, h.set.String(r.Message), r.PC)
	r.Attrs(func(a slog.Attr) bool { n.AddAttrs(h.clean(a)); return true })
	return h.inner.Handle(ctx, n)
}

func (h handler) WithAttrs(as []slog.Attr) slog.Handler {
	out := make([]slog.Attr, len(as))
	for i, a := range as {
		out[i] = h.clean(a)
	}
	return handler{h.inner.WithAttrs(out), h.set}
}

func (h handler) WithGroup(n string) slog.Handler { return handler{h.inner.WithGroup(n), h.set} }
