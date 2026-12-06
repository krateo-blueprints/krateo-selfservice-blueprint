// Package verdict is the platform's verdict Job: after the runner Job ends, it fetches the run's verdict from
// ClickHouse's /sandbox-verdict endpoint and writes ConfigMap sandbox-verdict-<runId>, which the write-back reads. It
// holds the only copy of the ClickHouse login that the sandbox uses; the runner never sees it.
package verdict

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"strings"
)

// Declared is one metric the blueprint's contract declares: the (name, unit, kind) triple the handler matches.
type Declared struct {
	Name string `json:"name"`
	Unit string `json:"unit"`
	Kind string `json:"kind"`
}

var (
	nameRe = regexp.MustCompile(`^[a-z0-9._-]{1,128}$`)
	unitRe = regexp.MustCompile(`^[A-Za-z0-9._/%{}-]{1,32}$`)
)

// MaxDeclared is the handler's limit.
const MaxDeclared = 200

// ParseDeclared reads the stamped declaration: a JSON array of {"name","unit","kind"}, 1 to 200 entries. The character
// sets exclude quotes and backslashes, so the ClickHouse literal built from them needs no escaping.
func ParseDeclared(s string) ([]Declared, error) {
	if strings.TrimSpace(s) == "" {
		return nil, errors.New("no declared metrics")
	}
	dec := json.NewDecoder(bytes.NewReader([]byte(s)))
	dec.DisallowUnknownFields()
	var d []Declared
	if err := dec.Decode(&d); err != nil {
		return nil, fmt.Errorf("declared is not a JSON array of {name, unit, kind}: %w", err)
	}
	if dec.More() {
		return nil, errors.New("declared has trailing data")
	}
	if len(d) < 1 || len(d) > MaxDeclared {
		return nil, fmt.Errorf("declared has %d entries, want 1 to %d", len(d), MaxDeclared)
	}
	for i, x := range d {
		switch {
		case !nameRe.MatchString(x.Name):
			return nil, fmt.Errorf("declared[%d].name is malformed", i)
		case !unitRe.MatchString(x.Unit):
			return nil, fmt.Errorf("declared[%d].unit is malformed", i)
		case x.Kind != "gauge" && x.Kind != "capacity" && x.Kind != "counter":
			return nil, fmt.Errorf("declared[%d].kind must be gauge, capacity or counter", i)
		}
	}
	return d, nil
}

// Literal is the ClickHouse literal of param_declared: [('name','unit','kind'),...].
func Literal(d []Declared) string {
	parts := make([]string, len(d))
	for i, x := range d {
		parts[i] = "('" + x.Name + "','" + x.Unit + "','" + x.Kind + "')"
	}
	return "[" + strings.Join(parts, ",") + "]"
}
