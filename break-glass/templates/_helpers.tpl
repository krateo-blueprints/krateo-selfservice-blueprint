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
{{- $n := 0 -}}
{{- range .Values.scopes -}}
{{- if hasKey $seen .name -}}{{- fail (printf "break-glass: scopes[%d].name is the name of an earlier scope: each scope needs its own name" (int $n)) -}}{{- end -}}
{{- $_ := set $seen .name true -}}
{{- $n = add1 $n -}}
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
{{- /*
The admin groups, as a JSON list: who may file a grant, approve, deny and revoke. A list so that two spellings of one group (a bare
name and a full path) are accepted together while a platform moves from one to the other. system:* groups, krateo:* groups and * are
refused: those are platform identities or wildcards, never a set of admins.
*/}}
{{- define "break-glass.adminGroups" -}}
{{- if not .Values.adminGroups -}}{{- fail "break-glass: adminGroups must name at least one group" -}}{{- end -}}
{{- range .Values.adminGroups -}}
{{- if or (not .) (hasPrefix "system:" .) (hasPrefix "krateo:" .) (contains "*" .) -}}
{{- fail "break-glass: adminGroups: an entry is refused (it must be non-empty, and system:* groups, krateo:* groups and * are never admins). Remove it from the list" -}}
{{- end -}}
{{- end -}}
{{- toJson .Values.adminGroups -}}
{{- end }}
{{- /* The admin groups as the CEL list literal, and as the words a refusal message uses. */}}
{{- define "break-glass.adminGroupsCel" -}}{{ include "break-glass.adminGroups" . }}{{- end }}
{{- define "break-glass.adminGroupsPhrase" -}}
{{- $g := include "break-glass.adminGroups" . | fromJsonArray -}}
{{- if eq (len $g) 1 -}}the group {{ first $g }}{{- else -}}one of the groups {{ join ", " $g }}{{- end -}}
{{- end }}
{{- /* The groups that may open the admin page: portal.adminGroups, else the admin groups. system:* groups and * are never granted it. */}}
{{- define "break-glass.portalAdmins" -}}
{{- $g := .Values.portal.adminGroups | default (include "break-glass.adminGroups" . | fromJsonArray) -}}
{{- range $g -}}
{{- if or (hasPrefix "system:" .) (contains "*" .) -}}
{{- fail "break-glass: portal.adminGroups: an entry is refused (system:* groups and * are never granted the admin page). Remove it from the list" -}}
{{- end -}}
{{- end -}}
{{- toJson $g -}}
{{- end }}
{{- /* The request form's durations: each within the shortest grant and 4h, and the default one of them. */}}
{{- define "break-glass.portalDurations" -}}
{{- range .Values.portal.durations -}}
{{- $s := include "break-glass.seconds" . | int -}}
{{- if or (gt $s 14400) (lt $s (include "break-glass.minSeconds" $ | int)) -}}
{{- fail "break-glass: portal.durations: an entry is outside the shortest grant and 4h. Change or remove it" -}}
{{- end -}}
{{- end -}}
{{- if not (has .Values.defaultDuration .Values.portal.durations) -}}
{{- fail "break-glass: defaultDuration must be one of portal.durations" -}}
{{- end -}}
{{- toJson .Values.portal.durations -}}
{{- end }}
{{- /* The list's stage filter: keeps what the final filter needs, drops the rest of each object (managedFields and the like). */}}
{{- define "break-glass.portalStageFilter" -}}
[.grants.items[]? | { name: .metadata.name, created: (.metadata.creationTimestamp // ""), spec: (.spec // {}), status: (.status // {}) }]
{{- end }}
{{- /*
The list's final filter. One row per Grant, newest first, cut at portal.maxRows. A grant the controller has not stamped yet has no
phase: it is a Requested one. `access` is the line the page shows on an Active grant: the way in is the gateway's route. `username` is
the signed-in person (identityContext), which the table uses to decide which row actions to draw and to record who decided.
*/}}
{{- define "break-glass.portalListFilter" -}}
((.username // "") | if type == "string" then . else "" end) as $u
| [ (.grants // [])[]
  | ((.status.phase // "") | if . == "" then "Requested" else . end) as $p
  | { name: .name,
      created: .created,
      requester: (.spec.requester // ""),
      scope: (.spec.scope // ""),
      reason: (.spec.reason // ""),
      duration: (.spec.duration // ""),
      phase: $p,
      approvedBy: (.status.approvedBy // ""),
      expiresAt: (.status.expiresAt // ""),
      readsSecrets: ((.status.scopeReadsSecrets // false) == true),
      access: (if (.status.reason // "") != "" then .status.reason elif $p == "Active" then "Through the PAM gateway route only" else "" end) } ]
| sort_by([.created, .name]) | reverse | .[:{{ .Values.portal.maxRows }}]
| { count: length, rows: map(del(.created)), username: $u }
{{- end }}
{{- /* The audit files, in the controller's checksum only while the records are on (off, the checksum input is what it always was). */}}
{{- define "break-glass.auditChecksumInput" -}}
{{- if .Values.controller.audit.endpoint -}}
{{ .Files.Get "files/audit-names.json" }}{{ .Files.Get "files/audit-records.jq" }}{{ toJson .Values.controller.audit }}
{{- end -}}
{{- end }}
