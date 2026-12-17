{{/* Shared CEL fragments of the tenant-placement policies (a Helm define is global to the chart). */}}
{{- define "tenant-placement.guardRule" -}}
!(has(x.operator) && x.operator == "Exists" && (!has(x.key) || x.key == ""))
&& !(has(x.key) && x.key == "krateo.io/trusted-tenant"
     && (!has(x.value) || x.value != request.namespace))
{{- end }}
{{- define "tenant-placement.poolMatch" -}}
has(t.key) && t.key == "krateo.io/trusted-tenant"
&& has(t.operator) && t.operator == "Equal"
&& has(t.value) && t.value == request.namespace
&& has(t.effect) && t.effect == "NoSchedule"
{{- end }}
