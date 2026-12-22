package redact

import (
	"strings"
	"testing"

	"sigs.k8s.io/yaml"
)

// A number typed in a one-line JSON document (the portal writes JSON) is neither a string of the parsed document nor cut cleanly out of the raw line:
// every shape of it, with its neighbours (a brace, a bracket, a comma, a sign, a decimal, an exponent), must be replaced in a message that quotes it.
func TestNumbersInOneLineJSONAreRedacted(t *testing.T) {
	cases := map[string]struct{ doc, quoted string }{
		"last value before a brace":   {`{"pin":123456}`, "bad value 123456}"},
		"last value before a bracket": {`{"pins":[1,2,987654]}`, "got 987654]"},
		"middle of an array":          {`{"pins":[4455667,2]}`, "got 4455667,"},
		"negative":                    {`{"offset":-123456}`, "offset -123456 is below the minimum"},
		"decimal":                     {`{"ratio":3.14159}`, "ratio 3.14159 is not an integer"},
		"exponent":                    {`{"big":1.5e10}`, "value 1.5e10 is too large"},
		"large integer as float":      {`{"big":12345678901}`, "value 1.2345678901e+10 is too large"},
		"nested":                      {`{"a":{"b":{"c":765432}}}`, "a.b.c: 765432"},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			var parsed map[string]any
			if err := yaml.Unmarshal([]byte(c.doc), &parsed); err != nil {
				t.Fatal(err)
			}
			var s Set
			s.Add([]byte(c.doc), parsed)
			out := s.String(c.quoted)
			if out == c.quoted || !strings.Contains(out, Word) {
				t.Fatalf("not redacted: %q -> %q", c.quoted, out)
			}
			for _, tok := range number.FindAllString(c.quoted, -1) {
				if len(strings.TrimLeft(tok, "+-")) >= MinLen && strings.Contains(out, strings.TrimLeft(tok, "+-")) {
					t.Fatalf("a digit run survives: %q -> %q", c.quoted, out)
				}
			}
		})
	}
}

// CONTROL: a set that was never given the number leaves it in the message, so the test above can fail.
func TestControlAnUnregisteredNumberStaysVisible(t *testing.T) {
	var s Set
	s.Add([]byte(`{"pin":"abcdef"}`), map[string]any{"pin": "abcdef"})
	if got := s.String("bad value 123456}"); !strings.Contains(got, "123456") {
		t.Fatalf("the control redacted a number nobody registered: %q", got)
	}
}

// Short numbers are not replaced (MinLen): a 1-3 character value would match inside ordinary words.
func TestShortNumbersAreLeftAlone(t *testing.T) {
	var s Set
	s.Add([]byte(`{"n":12}`), map[string]any{"n": float64(12)})
	if got := s.String("n is 12"); got != "n is 12" {
		t.Fatalf("a short number was replaced: %q", got)
	}
}
