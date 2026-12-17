{{- /* The username the apiserver records for Kyverno's background controller, and for its cleanup controller. */}}
{{- define "break-glass.bgUser" -}}
{{ printf "system:serviceaccount:%s:%s" .Values.backgroundController.namespace .Values.backgroundController.name }}
{{- end }}
{{- define "break-glass.cleanupUser" -}}
{{ printf "system:serviceaccount:%s:%s" .Values.cleanupController.namespace .Values.cleanupController.name }}
{{- end }}
{{- /* A duration of hours and minutes ("2h", "90m", "1h30m") as whole minutes. */}}
{{- define "break-glass.minutes" -}}
{{- $h := 0 -}}{{- $m := 0 -}}
{{- if regexMatch "^[1-9][0-9]*h" . -}}{{- $h = int (regexFind "^[0-9]+" .) -}}{{- end -}}
{{- if regexMatch "[1-9][0-9]*m$" . -}}{{- $m = int (regexFind "[0-9]+m$" . | trimSuffix "m") -}}{{- end -}}
{{ add (mul $h 60) $m }}
{{- end }}
{{- /* Render-time checks that no CRD or policy can make: the values must agree with each other. */}}
{{- define "break-glass.validate" -}}
{{- if not (has .Values.defaultRole .Values.allowedRoles) -}}{{- fail (printf "break-glass: defaultRole %q is not in allowedRoles" .Values.defaultRole) -}}{{- end -}}
{{- if gt (include "break-glass.minutes" .Values.defaultDuration | int) (include "break-glass.minutes" .Values.maxDuration | int) -}}{{- fail "break-glass: defaultDuration is longer than maxDuration" -}}{{- end -}}
{{- if le (include "break-glass.minutes" .Values.recordRetention | int) (include "break-glass.minutes" .Values.maxDuration | int) -}}{{- fail "break-glass: recordRetention must be longer than maxDuration" -}}{{- end -}}
{{- end }}
{{- /* Every group that may file or decide, once. */}}
{{- define "break-glass.fileGroups" -}}
{{ concat .Values.requesterGroups .Values.approverGroups | uniq | toJson }}
{{- end }}
{{- /* The CEL predicate "this ClusterRoleBinding is a break-glass one" for `obj` (object or oldObject). One definition feeds the
webhook match condition and the policy's variables, so the scope the API server sends to Kyverno and the scope the policy decides
on cannot drift apart. */}}
{{- define "break-glass.protected" -}}
{{ .obj }} != null && has({{ .obj }}.metadata) && ({{ .obj }}.metadata.name.startsWith({{ .root.Values.bindingPrefix | quote }})
        || {{ .obj }}.metadata.?labels[?"breakglass.krateo.io/grant"].hasValue())
{{- end }}
