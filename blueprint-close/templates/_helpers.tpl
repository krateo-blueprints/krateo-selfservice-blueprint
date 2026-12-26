{{- /* The accounts that are never refused, exact. */ -}}
{{- define "blueprint-close.exactUsers" -}}
{{- $u := list .Values.coreProviderUser -}}
{{- range .Values.exemptUsers }}{{- $u = append $u . }}{{- end -}}
{{- $u | uniq | toJson -}}
{{- end -}}

{{- /* The composition controllers' accounts: core-provider's own pattern (<resource>-v<major>-<minor>-<patch>[-<suffix>] and cdc-pool-<name>), anchored, in the controller namespace only. */ -}}
{{- define "blueprint-close.controllerRegex" -}}
^system:serviceaccount:{{ regexQuoteMeta .Values.controllerNamespace }}:([a-z0-9]([-a-z0-9.]*[a-z0-9])?-v[0-9]+-[0-9]+-[0-9]+(-[0-9A-Za-z-]+)?|cdc-pool-[a-z0-9-]+)$
{{- end -}}

{{- /* The refusal text of rule 72. */ -}}
{{- define "blueprint-close.refusal" -}}
This blueprint isn't offered any more. Existing applications keep running. [rule 72]
{{- end -}}
