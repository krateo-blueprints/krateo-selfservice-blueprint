{{- /*
The credential check of the typed test values, as ONE CEL expression over the leaves the guard walked (variables.leaves, entries
{p: dotted path, k: nearest key, pk: the key above it, v: the value}): the dotted key path of the first string leaf (document order, shallow
first) that looks like a credential, or "". It judges SHAPE and key, never a value's meaning, and a value never leaves the policy.

  1. Value shape, any key: PEM armor, a JWT, an AWS access key id, a ghp_/gho_/ghs_/github_pat_/glpat- token, Bearer <8+>, a URL with userinfo.
  2. Skipped, never refused: empty, true/false, an integer, a duration, an http(s) URL without userinfo, a value that is entirely ${...} or
     entirely {{ ... }} (the sandbox templates nothing: inert text; rule 1 still applies to it).
  3. By key (for a leaf named value, data, content, string, plaintext, text or stringData, its parent key):
     a. ends in apiKey, privateKey or accessKey (any case, _ or - allowed): refused unless the value is NAME-SHAPED;
     b. ends in a reference part (name, ref, key, keyRef, file, path, url, ..., see REF below): not refused, unless the key also holds a strong or weak
        word and the value is not NAME-SHAPED; EXCEPT a key whose last part is file or path holding an absolute path of ordinary characters
        (^/[A-Za-z0-9._/-]+$): passwordFile: /etc/x passes, passwordKey: /etc/x does not;
     c. contains password, passwd or passphrase: refused whatever the value;
     d. contains secret, token or credential: refused unless the value is NAME-SHAPED.
  NAME-SHAPED: lowercase letters and digits separated by - or ., starting with a letter, at most 63 characters, not 16 or more hex digits, not
  32 or more characters without a separator.
Known misses (docs/blueprint-sandbox.md): a short low-entropy secret under a weak word (token: example) is name-shaped and passes; a credential under a
key with none of these words passes; a secret split over keys passes. A guard against pasting, not a guarantee.
Cases: tests/kyverno/credential-cases.json, including the false refusals the reference measurement found (values wrapped in {{ }} or ${}).
*/}}
{{- define "blueprint-sandbox.credentialOffender" -}}
{{- $key := "(e.k.lowerAscii() in [\"value\", \"data\", \"content\", \"string\", \"plaintext\", \"text\", \"stringdata\"] && e.pk != \"\" ? e.pk : e.k)" -}}
{{- $namey := "(e.v.matches('^[a-z][a-z0-9]*([-.][a-z0-9]+)*$') && size(e.v) <= 63 && !e.v.matches('^[a-f0-9]{16,}$') && !(size(e.v) >= 32 && !e.v.contains('-') && !e.v.contains('.')))" -}}
{{- $shape := "(e.v.matches('-----BEGIN ') || e.v.matches('eyJ[A-Za-z0-9_-]{10,}\\\\.eyJ') || e.v.matches('AKIA[0-9A-Z]{16}') || e.v.matches('(^|[^A-Z0-9])ASIA[0-9A-Z]{16}') || e.v.matches('AIza[0-9A-Za-z_-]{35}') || e.v.matches('(^|[^A-Za-z0-9])sk-[A-Za-z0-9_-]{20,}') || e.v.matches('(^|[^A-Za-z0-9])npm_[A-Za-z0-9]{20,}') || e.v.matches('(^|[^A-Za-z0-9])xox[abprs]-[A-Za-z0-9-]{10,}') || e.v.matches('^Basic\\\\s+\\\\S{8,}') || e.v.matches('hooks\\\\.slack\\\\.com/services/\\\\S+') || e.v.matches('(?i)(password|pwd)\\\\s*=\\\\s*[^\\\\s;]') || e.v.matches('(ghp_|gho_|ghs_|github_pat_|glpat-)[A-Za-z0-9_]{10,}') || e.v.matches('^Bearer\\\\s+\\\\S{8,}') || e.v.matches('://[^/\\\\s:@]*:[^/\\\\s@]+@'))" -}}
{{- $skip := "(e.v.matches('(?i)^(true|false|[0-9]+|[0-9]+(\\\\.[0-9]+)?(ns|us|ms|s|m|h|d)|https?://[^\\\\s@]*)$') || e.v.matches('^\\\\$\\\\{[^}]*\\\\}$') || e.v.matches('(?s)^\\\\{\\\\{.*\\\\}\\\\}$'))" -}}
{{- $keyword := printf "%s.matches('(?i)(api[-_]?key|private[-_]?key|access[-_]?key)$')" $key -}}
{{- $ref := printf "%s.matches('(?i)(name|names|ref|refs|key|keys|keyref|file|path|mount|namespace|enabled|type|class|kind|audience|url|uri|endpoint|interval|ttl|claim|claims|lifetime|expiry|expiration|id|ids|profile|scope|algorithm)$')" $key -}}
{{- $strong := printf "%s.matches('(?i:password|passwd|passphrase|pwd)|(^|[-_.])(?i:pass)$|[a-z0-9]Pass$')" $key -}}
{{- $weak := printf "%s.matches('(?i)(secret|token|credential)')" $key -}}
{{- $abspath := printf "(%s.matches('(?i)(file|path)$') && e.v.matches('^/[A-Za-z0-9._/-]+$'))" $key -}}
{{- $bad := printf "(%s || (!%s && (%s ? !%s : (%s ? ((%s || %s) && !%s && !%s) : (%s ? true : (%s && !%s))))))" $shape $skip $keyword $namey $ref $strong $weak $namey $abspath $strong $weak $namey -}}
({{ "variables.leaves" }}.filter(e, type(e.v) == string && e.v != "" && {{ $bad }}).map(e, e.p) + [""])[0]
{{- end }}
