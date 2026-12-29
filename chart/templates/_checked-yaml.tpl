{{/*
selfservice-krateo.yaml: toYaml that cannot fail silently. Helm's toYaml returns an empty text when it cannot write its input, and
a caller that indents the result leaves a line that ends in anything but a line feed outside its block. So the text is indented as
a caller would, read back and compared with the input; anything else stops the render. Use it wherever toYaml would be used.
Call it as (include "selfservice-krateo.yaml" $value) or as the end of a pipeline.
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
selfservice-krateo.parsed: passes a YAML mapping on unchanged and stops the render when it cannot be read. fromYaml reports a
failure only as a map with the key Error, which a template goes on using. Call it in front of fromYaml.
*/}}
{{- define "selfservice-krateo.parsed" -}}
{{- if hasKey (fromYaml .) "Error" -}}
{{-   fail "a part of the platform settings or of the values cannot be read back: remove control characters and unusual line breaks from the values" -}}
{{- end -}}
{{- . -}}
{{- end -}}
