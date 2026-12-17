{{- /* A Go duration of h, m and s ("1h", "90m", "1h30m", "45s") as whole seconds. */}}
{{- define "break-glass.seconds" -}}
{{- $h := 0 -}}{{- $m := 0 -}}{{- $s := 0 -}}
{{- if regexMatch "^[0-9]+h" . -}}{{- $h = int (regexFind "^[0-9]+" .) -}}{{- end -}}
{{- if regexMatch "[0-9]+m" . -}}{{- $m = int (regexFind "[0-9]+m" . | trimSuffix "m") -}}{{- end -}}
{{- if regexMatch "[0-9]+s$" . -}}{{- $s = int (regexFind "[0-9]+s$" . | trimSuffix "s") -}}{{- end -}}
{{ add (add (mul $h 3600) (mul $m 60)) $s }}
{{- end }}
{{- /* Render-time checks that no CRD or policy can make: the values must agree with each other. */}}
{{- define "break-glass.validate" -}}
{{- if not .Values.pamHop.serviceAccount.name -}}{{- fail "break-glass: pamHop.serviceAccount.name is required (the PAM gateway's ServiceAccount, expected form <gateway release fullname>-pam-hop)" -}}{{- end -}}
{{- if gt (include "break-glass.seconds" .Values.defaultDuration | int) 14400 -}}{{- fail "break-glass: defaultDuration is longer than 4h" -}}{{- end -}}
{{- if lt (include "break-glass.seconds" .Values.defaultDuration | int) (include "break-glass.minSeconds" . | int) -}}{{- fail "break-glass: defaultDuration is shorter than the shortest grant" -}}{{- end -}}
{{- $seen := dict -}}
{{- range .Values.scopes -}}
{{- if hasKey $seen .name -}}{{- fail (printf "break-glass: scope %q is declared twice" .name) -}}{{- end -}}
{{- $_ := set $seen .name true -}}
{{- end -}}
{{- end }}
{{- /* The shortest grant: 1m, or 10s only with the test-only override. */}}
{{- define "break-glass.minSeconds" -}}
{{ ternary 10 60 .Values.testing.allowShortDurations }}
{{- end }}
{{- /* The username the apiserver records for a ServiceAccount. */}}
{{- define "break-glass.controllerUser" -}}
{{ printf "system:serviceaccount:%s:break-glass-controller" .Release.Namespace }}
{{- end }}
{{- define "break-glass.authnUser" -}}
{{ printf "system:serviceaccount:%s:%s" .Values.authn.serviceAccount.namespace .Values.authn.serviceAccount.name }}
{{- end }}
{{- /* Every identity allowed to approve a client-certificate CSR: authn, then any listed. */}}
{{- define "break-glass.csrApprovers" -}}
{{ concat (list (include "break-glass.authnUser" .)) .Values.csrApproverUsers | uniq | toJson }}
{{- end }}
{{- /* A status field read from the new object or the old one ("" when absent or when there is no old object). */}}
{{- define "break-glass.newField" -}}object.?status.?{{ . }}.orValue(""){{- end }}
{{- define "break-glass.oldField" -}}request.operation == "UPDATE" ? oldObject.?status.?{{ . }}.orValue("") : ""{{- end }}
{{- /* The declared scope names, as a JSON list. */}}
{{- define "break-glass.scopeNames" -}}
{{- $n := list -}}{{- range .Values.scopes -}}{{- $n = append $n .name -}}{{- end -}}
{{ $n | toJson }}
{{- end }}
{{- /*
The refusal for a missing step-up group. With stepUpAcr set it starts with the machine marker the portal's step-up flow reads in a 403
(`krateo:step-up-required acr=<acr> capability=<capability>;`, then the text shown to the person), so the portal offers the step-up
sign-in instead of an ordinary refusal. Empty stepUpAcr: the text alone.
*/}}
{{- define "break-glass.stepUpMessage" -}}
{{- if .root.Values.stepUpAcr -}}
{{ printf "krateo:step-up-required acr=%s capability=%s; %s" .root.Values.stepUpAcr .capability .text }}
{{- else -}}
{{ .text }}
{{- end -}}
{{- end }}
