{{/*
child-platform-profile.yaml: writes YAML, reads it back and compares it with the input; anything else stops the render. The same check as
selfservice-krateo.yaml of the order's chart (chart/templates/_checked-yaml.tpl), which reads what this chart writes.
*/}}
{{- define "child-platform-profile.yaml" -}}
{{- $out := toYaml . -}}
{{- $back := fromYaml (printf "x:\n%s\n" (indent 4 $out)) -}}
{{- if or (not $out) (hasKey $back "Error") (ne (toJson $back.x) (toJson .)) -}}
{{-   fail "a text field cannot be written into the profile as given: remove control characters and unusual line breaks from the values" -}}
{{- end -}}
{{- $out -}}
{{- end -}}
