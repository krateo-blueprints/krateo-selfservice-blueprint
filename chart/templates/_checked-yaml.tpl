{{/*
selfservice-krateo.yaml: use it wherever toYaml would be used, as (include "selfservice-krateo.yaml" $value) or at the end of a pipeline.
Writes YAML, reads it back and compares it with the input; anything else stops the render.
*/}}
{{- define "selfservice-krateo.yaml" -}}
{{- $out := toYaml . -}}
{{- $back := fromYaml (printf "x:\n%s\n" (indent 4 $out)) -}}
{{- if or (not $out) (hasKey $back "Error") (ne (toJson $back.x) (toJson .)) -}}
{{-   fail "a text field cannot be written into the platform objects as given: remove control characters and unusual line breaks from the values" -}}
{{- end -}}
{{- $out -}}
{{- end -}}

{{/*
selfservice-krateo.parsed: call it in front of fromYaml.
Reads YAML and stops the render when it can't be read.
*/}}
{{- define "selfservice-krateo.parsed" -}}
{{- if hasKey (fromYaml .) "Error" -}}
{{-   fail "a part of the platform settings or of the values cannot be read back: remove control characters and unusual line breaks from the values" -}}
{{- end -}}
{{- . -}}
{{- end -}}
