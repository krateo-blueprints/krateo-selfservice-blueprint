{{- /* The name of a blueprint: DNS-1123, at most 50 characters (the trigger name run-<name> is a label value). */}}
{{- define "blueprint-sandbox.namePattern" -}}^[a-z0-9]([-a-z0-9]*[a-z0-9])?$
{{- end }}
{{- /* The username the apiserver records for Kyverno's background controller. */}}
{{- define "blueprint-sandbox.bgUser" -}}
{{ printf "system:serviceaccount:%s:%s" .Values.backgroundController.namespace .Values.backgroundController.name }}
{{- end }}
{{- define "blueprint-sandbox.cleanupUser" -}}
{{ printf "system:serviceaccount:%s:%s" .Values.cleanupController.namespace .Values.cleanupController.name }}
{{- end }}
{{- /* The real runner's image: the repository and THIS chart's version, never a hand-written tag. The image is built by the same release, with the release tag as its tag. */}}
{{- define "blueprint-sandbox.runnerImage" -}}
{{- if eq .Values.runner.mode "real" -}}
{{ printf "%s:%s" .Values.runner.imageRepository .Chart.Version }}
{{- else -}}
{{ .Values.runner.image }}
{{- end -}}
{{- end }}
