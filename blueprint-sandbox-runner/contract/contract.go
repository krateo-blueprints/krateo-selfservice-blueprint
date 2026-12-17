// Package contract is the machine-readable rule for a chart's sandbox-values.yaml. sandbox-values.json is the single
// source of truth: the runner parses it at start (this package's init) and builds its constants from it, and other
// services read the same file at a release tag of this repository instead of keeping a copy of the rule.
package contract

import (
	_ "embed"
	"encoding/json"
	"fmt"
)

//go:embed sandbox-values.json
var raw []byte

// Reason is one failure of the rule: Code is the <why> of Token.
type Reason struct {
	Code  string `json:"code"`
	Token string `json:"token"`
}

// SandboxValues is the decoded sandbox-values.json.
type SandboxValues struct {
	SchemaVersion        int               `json:"schemaVersion"`
	FileName             string            `json:"fileName"`
	MaxBytes             int               `json:"maxBytes"`
	LimitInclusive       bool              `json:"limitInclusive"`
	MustBeMap            bool              `json:"mustBeMap"`
	FileOptional         bool              `json:"fileOptional"`
	EmptyDocumentAllowed bool              `json:"emptyDocumentAllowed"`
	ReasonPrefix         string            `json:"reasonPrefix"`
	Reasons              map[string]Reason `json:"reasons"`
}

// Parse decodes and checks a sandbox-values.json document.
func Parse(b []byte) (*SandboxValues, error) {
	var c SandboxValues
	if err := json.Unmarshal(b, &c); err != nil {
		return nil, err
	}
	if c.SchemaVersion != 1 {
		return nil, fmt.Errorf("unsupported schemaVersion %d", c.SchemaVersion)
	}
	if c.FileName == "" || c.MaxBytes <= 0 || c.ReasonPrefix == "" {
		return nil, fmt.Errorf("fileName, maxBytes and reasonPrefix are required")
	}
	for _, k := range []string{"notYaml", "notAMap", "oversize", "schema"} {
		r, ok := c.Reasons[k]
		if !ok || r.Code == "" || r.Token != c.ReasonPrefix+r.Code {
			return nil, fmt.Errorf("reason %q is missing or its token is not prefix+code", k)
		}
	}
	return &c, nil
}

// Raw is the embedded file's bytes.
func Raw() []byte { return append([]byte(nil), raw...) }

// SandboxValuesRule is the rule the runner is built from.
var SandboxValuesRule = mustParse(raw)

func mustParse(b []byte) *SandboxValues {
	c, err := Parse(b)
	if err != nil {
		panic("sandbox-values.json: " + err.Error())
	}
	return c
}
