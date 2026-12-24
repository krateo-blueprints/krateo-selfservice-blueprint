{{- define "clean-up-check.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "clean-up-check.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- include "clean-up-check.name" . | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "clean-up-check.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- default (include "clean-up-check.fullname" .) .Values.serviceAccount.name -}}
{{- else -}}
{{- default "default" .Values.serviceAccount.name -}}
{{- end -}}
{{- end -}}

{{/* The name the lines carry in the log store (the pod annotation resource.opentelemetry.io/service.name) and the Alerts filter on. Fixed. */}}
{{- define "clean-up-check.serviceName" -}}krateo-clean-up-check{{- end -}}

{{- define "clean-up-check.labels" -}}
app.kubernetes.io/name: {{ include "clean-up-check.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/part-of: krateo-platform
app.kubernetes.io/component: clean-up-check
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{/* Every refusal, once. */}}
{{- define "clean-up-check.guard" -}}
{{- if or (lt (int .Values.everyMinutes) 1) (gt (int .Values.everyMinutes) 59) -}}
{{- fail "clean-up-check: everyMinutes must be a whole number from 1 to 59" -}}
{{- end -}}
{{- if or (not .Values.cleanupController.serviceAccount) (not .Values.cleanupController.namespace) -}}
{{- fail "clean-up-check: cleanupController.serviceAccount and cleanupController.namespace are required: the check asks whether that account may list and delete what each policy matches" -}}
{{- end -}}
{{- if lt (int .Values.overdueAfterRuns) 1 -}}
{{- fail "clean-up-check: overdueAfterRuns must be 1 or more" -}}
{{- end -}}
{{- if lt (int .Values.alerts.silentAfterRuns) 1 -}}
{{- fail "clean-up-check: alerts.silentAfterRuns must be 1 or more" -}}
{{- end -}}
{{- if and .Values.networkPolicy.enabled (not .Values.networkPolicy.apiServerCidrs) -}}
{{- fail "clean-up-check: networkPolicy.apiServerCidrs is required when the network policy is on (the check has to reach the Kubernetes API server); name its address, or set networkPolicy.enabled to false" -}}
{{- end -}}
{{- end -}}
