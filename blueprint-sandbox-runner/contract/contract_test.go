package contract

import (
	"bytes"
	"os"
	"testing"
)

func TestEmbeddedFileIsTheFileOnDisk(t *testing.T) {
	disk, err := os.ReadFile("sandbox-values.json")
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(disk, Raw()) {
		t.Fatal("embedded bytes differ from sandbox-values.json")
	}
}

func TestRuleValues(t *testing.T) {
	r := SandboxValuesRule
	if r.FileName != "sandbox-values.yaml" || r.MaxBytes != 65536 || !r.LimitInclusive || !r.MustBeMap {
		t.Fatalf("unexpected rule: %+v", r)
	}
}

// Planted negative control: a mutated copy of the file must be refused or must differ from the rule.
func TestParseRefusesMutatedCopies(t *testing.T) {
	for name, mut := range map[string][2]string{
		"wrong token":    {`"token": "preflight:sandbox-values:oversize"`, `"token": "preflight:sandbox-values:too-big"`},
		"wrong version":  {`"schemaVersion": 1`, `"schemaVersion": 2`},
		"missing reason": {`"schema": {`, `"other": {`},
		"zero cap":       {`"maxBytes": 65536`, `"maxBytes": 0`},
	} {
		b := bytes.Replace(Raw(), []byte(mut[0]), []byte(mut[1]), 1)
		if bytes.Equal(b, Raw()) {
			t.Fatalf("%s: mutation did not apply", name)
		}
		if _, err := Parse(b); err == nil {
			t.Errorf("%s: mutated file was accepted", name)
		}
	}
	// A value change that still parses is caught by comparing with the rule.
	b := bytes.Replace(Raw(), []byte("65536"), []byte("32768"), 1)
	c, err := Parse(b)
	if err != nil || c.MaxBytes == SandboxValuesRule.MaxBytes {
		t.Fatalf("mutated cap should parse but differ from the rule: %v %+v", err, c)
	}
}

// The two reasons the typed values add are in the file, as token = prefix + code (additive: schemaVersion stays 1).
func TestTypedReasonsAreInTheRule(t *testing.T) {
	for k, code := range map[string]string{"typedMissing": "typed-missing", "typedSchema": "typed-schema"} {
		r, ok := SandboxValuesRule.Reasons[k]
		if !ok || r.Code != code || r.Token != SandboxValuesRule.ReasonPrefix+code {
			t.Errorf("reason %s: %+v", k, r)
		}
	}
	if SandboxValuesRule.SchemaVersion != 1 {
		t.Fatal("schemaVersion must stay 1")
	}
}
