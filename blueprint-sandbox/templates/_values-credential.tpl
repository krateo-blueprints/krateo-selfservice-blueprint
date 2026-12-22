{{- /*
The credential check of the typed test values: the dotted key path of the first string leaf that looks like a credential, or "" (the
CEL expression the typed-values guard evaluates over the leaves it walked). Its own commit: until it lands the check passes everything.
*/}}
{{- define "blueprint-sandbox.credentialOffender" -}}
""
{{- end }}
