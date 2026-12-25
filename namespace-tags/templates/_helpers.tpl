{{/* The account of the program, as the API server names it in userInfo. */}}
{{- define "namespace-tags.user" -}}
system:serviceaccount:{{ .Values.namespace }}:namespace-tag-setter
{{- end -}}
{{/* A CEL list literal of the reserved key parts. */}}
{{- define "namespace-tags.reservedCel" -}}
[{{ range $i, $p := .Values.reservedKeyParts }}{{ if $i }}, {{ end }}{{ $p | quote }}{{ end }}]
{{- end -}}
{{- define "namespace-tags.requireApis" -}}
{{- range $api := list "admissionregistration.k8s.io/v1/ValidatingAdmissionPolicy" "admissionregistration.k8s.io/v1/MutatingAdmissionPolicy" }}
{{- if not ($.Capabilities.APIVersions.Has $api) }}
{{- fail (printf "this cluster does not serve %s: namespace-tags needs Kubernetes 1.36 or later (native admission rules; there is no second way)" $api) }}
{{- end }}
{{- end }}
{{- end -}}
