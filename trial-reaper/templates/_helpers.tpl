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
