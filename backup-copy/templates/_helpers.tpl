{{- define "backup-copy.labels" -}}
app.kubernetes.io/name: backup-copy
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "backup-copy.image" -}}
{{- $i := .Values.image -}}
{{- $tag := default .Chart.Version $i.tag -}}
{{- if $i.digest -}}{{ printf "%s:%s@%s" $i.repository $tag $i.digest }}{{- else -}}{{ printf "%s:%s" $i.repository $tag }}{{- end -}}
{{- end -}}

{{- /* The port the NetworkPolicy opens to an endpoint: egress.port, else the port written in the endpoint, else 443 (https) or 80 (http). */ -}}
{{- define "backup-copy.port" -}}
{{- $e := . -}}
{{- $explicit := 0 -}}
{{- if $e.egress -}}{{- $explicit = (default 0 $e.egress.port) | int -}}{{- end -}}
{{- if gt $explicit 0 -}}{{ $explicit }}
{{- else -}}
{{- $p := regexFind ":[0-9]+$" $e.endpoint -}}
{{- if $p -}}{{ trimPrefix ":" $p }}{{- else if hasPrefix "https://" $e.endpoint -}}443{{- else -}}80{{- end -}}
{{- end -}}
{{- end -}}

{{- /* The peers of one endpoint, as a YAML list of NetworkPolicyPeers (ip blocks first, then the raw peers). */ -}}
{{- define "backup-copy.peers" -}}
{{- $peers := list -}}
{{- if .egress -}}
{{- range .egress.cidrs | default list }}{{ $peers = append $peers (dict "ipBlock" (dict "cidr" .)) }}{{ end -}}
{{- range .egress.to | default list }}{{ $peers = append $peers . }}{{ end -}}
{{- end -}}
{{- $peers | toYaml -}}
{{- end -}}
