{{- define "restore-check.labels" -}}
app.kubernetes.io/name: restore-check
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- /* The sets that are on, in a fixed order (the order they run in). New sets are added here and in files/restore-check.sh. */ -}}
{{- define "restore-check.sets" -}}
{{- $out := list -}}
{{- if .Values.sets.keycloak.enabled }}{{ $out = append $out "keycloak" }}{{ end -}}
{{- range $n := (include "restore-check.chsets" . | fromJsonArray) }}{{ $out = append $out $n }}{{ end -}}
{{- $out | toJson -}}
{{- end -}}

{{- /* The ClickHouse sets that are on (audit, billing), in the order they run. They share one run shape: a throwaway ClickHouse pod. */ -}}
{{- define "restore-check.chsets" -}}
{{- $out := list -}}
{{- if .Values.sets.audit.enabled }}{{ $out = append $out "audit" }}{{ end -}}
{{- if .Values.sets.billing.enabled }}{{ $out = append $out "billing" }}{{ end -}}
{{- $out | toJson -}}
{{- end -}}

{{- /* The read-only credential of a ClickHouse set, as JSON {name, idKey, secretKey}: its own ExternalSecret's Secret, its own existing Secret, or the shared s3Reader's. Call with (dict "root" $ "set" $name). */ -}}
{{- define "restore-check.chCreds" -}}
{{- $v := index .root.Values.sets .set -}}
{{- $c := $v.credentials -}}
{{- if $c.externalSecret.enabled -}}
{{- dict "name" (printf "restore-check-%s-s3" .set) "idKey" $c.existingSecret.accessKeyIdKey "secretKey" $c.existingSecret.secretAccessKeyKey | toJson -}}
{{- else if $c.existingSecret.name -}}
{{- dict "name" $c.existingSecret.name "idKey" $c.existingSecret.accessKeyIdKey "secretKey" $c.existingSecret.secretAccessKeyKey | toJson -}}
{{- else -}}
{{- dict "name" .root.Values.s3Reader.secretName "idKey" .root.Values.s3Reader.accessKeyIdKey "secretKey" .root.Values.s3Reader.secretAccessKeyKey | toJson -}}
{{- end -}}
{{- end -}}

{{- /* The ClickHouse image of a set: repository:tag, with @digest when set. */ -}}
{{- define "restore-check.chImage" -}}
{{- $i := .clickhouse.image -}}
{{- if $i.digest -}}{{ printf "%s:%s@%s" $i.repository $i.tag $i.digest }}{{- else -}}{{ printf "%s:%s" $i.repository $i.tag }}{{- end -}}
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
