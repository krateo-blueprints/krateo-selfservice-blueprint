{{/*
The platform ConfigMap key the policy reads: .Values.platformConfig.key. It must be declared in
files/platform-keys.yaml, or the render fails: the chart cannot read a key that file does not list.
*/}}
{{- define "tenant-capacity.platformKey" -}}
{{- $key := .Values.platformConfig.key -}}
{{- $decl := .Files.Get "files/platform-keys.yaml" | fromYaml -}}
{{- if not (hasKey ($decl.keys | default dict) $key) -}}
{{-   fail "a selfservice-platform key is read by the chart but not declared in files/platform-keys.yaml: add it there" -}}
{{- end -}}
{{- $key -}}
{{- end -}}
