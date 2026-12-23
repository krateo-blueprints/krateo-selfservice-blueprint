{{- /*
The platform-admin group rule, in ONE place (the delete policy, the re-login policy and the reaper's exemption all use it).

authn stores a group as the identity source states it: "admins", or with the full path "/admins" (as on OVH, where the bindings are for /admins). A group of the
annotation authn.krateo.io/groups and a configured adminGroups entry are compared WITHOUT one leading slash (authn's own Unslash trims one too), so both
spellings are the same group.

  trial-reaper.adminGroupsList   the configured groups without a leading slash, one per line (the reaper's ADMIN_GROUPS; the script trims the annotation side)
  trial-reaper.adminGroupsJson   the same as a JSON list, for CEL
  trial-reaper.isAdminGroup      a CEL expression: the variable g (a group of the annotation) is an administrator group
*/ -}}
{{- define "trial-reaper.adminGroupsNormalized" -}}
{{- $a := list }}{{ range .Values.adminGroups }}{{ $a = append $a (trimPrefix "/" .) }}{{ end }}{{ toJson $a }}
{{- end -}}
{{- define "trial-reaper.adminGroupsJson" -}}{{ include "trial-reaper.adminGroupsNormalized" . }}{{- end -}}
{{- define "trial-reaper.adminGroupsList" -}}{{ join "\n" (fromJsonArray (include "trial-reaper.adminGroupsNormalized" .)) }}{{- end -}}
{{- define "trial-reaper.isAdminGroup" -}}(g.startsWith('/') ? g.substring(1) : g) in {{ include "trial-reaper.adminGroupsJson" . }}{{- end -}}

{{- /* true when tenancy.word is "organization", empty for "tenant"; any other word is refused here too (the schema does it, this holds without it). */ -}}
{{- define "trial-reaper.org" -}}
{{- $w := ((.Values.tenancy | default dict).word | default "tenant") -}}
{{- if not (has $w (list "tenant" "organization")) -}}
{{- fail (printf "tenancy.word must be \"tenant\" or \"organization\", got %q" $w) -}}
{{- end -}}
{{- if eq $w "organization" }}true{{ end -}}
{{- end -}}

{{- /* A whole sentence in the owner's word: the first text for "tenant", the second for "organization" (tenancy.word). */ -}}
{{- define "trial-reaper.say" -}}
{{- if include "trial-reaper.org" (first .) }}{{ index . 2 }}{{ else }}{{ index . 1 }}{{ end -}}
{{- end -}}

{{- /*
The two switches behind dryRun. Each is the answer to ONE question, as the text "true" (practice mode: report only) or "false" (live):
  trial-reaper.dryTeardown   is tearing down an expired trial in practice mode?   tearDownExpired true -> false, false -> true; unset -> dryRun
  trial-reaper.dryCredits    is blocking over-limit customers in practice mode?   blockOverLimit true -> false, false -> true; unset -> dryRun
A key that is left out of the values follows dryRun, so a values file written before the switches existed keeps its meaning on an upgrade: dryRun true = both in
practice mode, dryRun false = both live. Setting one never changes the other.
*/ -}}
{{- define "trial-reaper.dryTeardown" -}}
{{- if kindIs "bool" .Values.tearDownExpired }}{{ not .Values.tearDownExpired }}{{ else }}{{ .Values.dryRun }}{{ end -}}
{{- end -}}
{{- define "trial-reaper.noticesDry" -}}
{{- and .Values.dryRun (not (kindIs "bool" .Values.blockOverLimit)) -}}
{{- end -}}
{{- define "trial-reaper.dryCredits" -}}
{{- if kindIs "bool" .Values.blockOverLimit }}{{ not .Values.blockOverLimit }}{{ else }}{{ .Values.dryRun }}{{ end -}}
{{- end -}}
