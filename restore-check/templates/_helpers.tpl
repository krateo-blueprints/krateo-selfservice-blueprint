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

{{- /* The inventory image: the backup copier of THIS release. The tag is the chart's own version (the release stamps CHART_VERSION and builds the image with the same tag, as backup-copy does), unless set; digest, when set, is appended. */ -}}
{{- define "restore-check.inventoryImage" -}}
{{- $i := .Values.inventory.image -}}
{{- $tag := default .Chart.Version $i.tag -}}
{{- if $i.digest -}}{{ printf "%s:%s@%s" $i.repository $tag $i.digest }}{{- else -}}{{ printf "%s:%s" $i.repository $tag }}{{- end -}}
{{- end -}}

{{- define "restore-check.runSA" -}}restore-check{{- end -}}
{{- define "restore-check.sweepSA" -}}restore-check-sweeper{{- end -}}

{{- /* What the pods must restart for: the whole config that is not the script itself. */ -}}
{{- define "restore-check.configsum" -}}
{{- toJson (dict "ns" .Values.scratchNamespace "ttl" .Values.ttlHours "t" .Values.testing "r" .Values.s3Reader "k" .Values.sets) -}}
{{- end -}}
