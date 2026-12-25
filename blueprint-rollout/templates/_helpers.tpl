{{- /*
The rules a switch turns on, as a JSON array of numbers, ascending, for the settings ConfigMap key activeRules (templates/settings.yaml): a page reads it to know
whether a rule is in force. Rules that are always on are not listed. One line per switchable rule, appended in ASCENDING order (Helm has no numeric sort):
  71  the definition delete guard (definitionGuard.enabled)
A rule added later puts its own line below the last one, with the value that switches it.
*/}}
{{- define "blueprint-rollout.activeRules" -}}
{{- $r := list -}}
{{- if .Values.definitionGuard.enabled }}{{- $r = append $r 71 }}{{- end -}}
{{- $r | toJson -}}
{{- end -}}
