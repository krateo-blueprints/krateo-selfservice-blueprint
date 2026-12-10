{{- /*
  The values these templates cannot work without, enforced here and not by a nested `required` in
  values.schema.json (an installer copies that schema into its own CRD, where a nested `required`
  the CR does not satisfy fails the whole umbrella render). Renders nothing.
*/ -}}
{{- define "user-layouts.validate" -}}
{{- range $k := list "enabled" "namespace" "kyvernoRbac" }}
{{- if not (hasKey $.Values $k) }}
{{- fail (printf "%s is required (the chart's values.yaml sets it; an override must not remove it)" $k) }}
{{- end }}
{{- end }}
{{- if not .Values.enabled }}
{{- fail "enabled is false, so user-layouts would install nothing and report success. To turn per-person dashboard layouts off, do not install the chart: disable the feature that installs it, instead of setting enabled to false" }}
{{- end }}
{{- if not .Values.namespace }}
{{- fail "namespace is required: the namespace that holds every person's layout ConfigMap" }}
{{- end }}
{{- if not (hasKey .Values "gc") }}
{{- fail "gc is required (the chart's values.yaml sets it; an override must not remove it)" }}
{{- end }}
{{- range $k := list "reportsControllerSecretRead" "backgroundControllerSecretRead" "backgroundControllerServiceAccount" "cleanupControllerServiceAccount" }}
{{- if not (hasKey $.Values.kyvernoRbac $k) }}
{{- fail (printf "kyvernoRbac.%s is required" $k) }}
{{- end }}
{{- end }}
{{- end -}}
