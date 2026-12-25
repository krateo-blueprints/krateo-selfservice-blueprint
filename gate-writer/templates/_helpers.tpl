{{- define "gate-writer.image" -}}
{{- $i := .Values.image -}}
{{- $tag := default .Chart.Version $i.tag -}}
{{- if $i.digest -}}{{ printf "%s:%s@%s" $i.repository $tag $i.digest }}{{- else -}}{{ printf "%s:%s" $i.repository $tag }}{{- end -}}
{{- end -}}

{{- define "gate-writer.labels" -}}
app.kubernetes.io/name: gate-writer
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: krateo-blueprint-rollout
{{- end -}}

{{- /* slot name, 1-based: krateo-bp-gate-slot-01. The program derives the same names (internal/gatewriter/build.go SlotName). */ -}}
{{- define "gate-writer.slot" -}}
{{- printf "krateo-bp-gate-slot-%02d" (int .) -}}
{{- end -}}

{{- /* the levels map as the program reads it: {"<acr key>": {"acr": ..., "group": ...}} */ -}}
{{- define "gate-writer.levels" -}}
{{- $out := dict -}}
{{- range $k, $v := .Values.levels -}}
{{- $_ := set $out $k (dict "acr" $v.acr "group" $v.group) -}}
{{- end -}}
{{- $out | toJson -}}
{{- end -}}

{{- /* A duration written as the program reads it (h, m, s parts: 30s, 5m, 1m30s) in whole seconds. Anything else fails the render. */ -}}
{{- define "gate-writer.seconds" -}}
{{- $d := . | toString -}}
{{- if not (regexMatch "^([0-9]+h)?([0-9]+m)?([0-9]+s)?$" $d) -}}{{- fail "gate-writer: a duration (interval, clientTimeout, roundDeadline) must be written with h, m and s parts, such as 30s, 5m or 1m30s" -}}{{- end -}}
{{- if eq $d "" -}}{{- fail "gate-writer: a duration is empty" -}}{{- end -}}
{{- $t := 0 -}}
{{- range $m := regexFindAll "[0-9]+[hms]" $d -1 -}}
{{-   $n := int (regexFind "[0-9]+" $m) -}}
{{-   $u := regexFind "[hms]$" $m -}}
{{-   $t = add $t (mul $n (ternary 3600 (ternary 60 1 (eq $u "m")) (eq $u "h"))) -}}
{{- end -}}
{{- $t -}}
{{- end -}}
