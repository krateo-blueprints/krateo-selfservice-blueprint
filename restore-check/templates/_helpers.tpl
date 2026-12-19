{{- define "restore-check.labels" -}}
app.kubernetes.io/name: restore-check
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- /* The sets that are on, in a fixed order (the order they run in). New sets are added here and in files/restore-check.sh. */ -}}
{{- define "restore-check.sets" -}}
{{- $out := list -}}
{{- if .Values.sets.keycloak.enabled }}{{ $out = append $out "keycloak" }}{{ end -}}
{{- $out | toJson -}}
{{- end -}}

{{- define "restore-check.runSA" -}}restore-check{{- end -}}
{{- define "restore-check.sweepSA" -}}restore-check-sweeper{{- end -}}

{{- /* What the pods must restart for: the whole config that is not the script itself. */ -}}
{{- define "restore-check.configsum" -}}
{{- toJson (dict "ns" .Values.scratchNamespace "ttl" .Values.ttlHours "t" .Values.testing "r" .Values.s3Reader "k" .Values.sets) -}}
{{- end -}}
