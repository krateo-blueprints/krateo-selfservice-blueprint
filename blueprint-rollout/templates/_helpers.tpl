{{- /*
The rules a switch turns on, as a JSON array of numbers, ascending, for the settings ConfigMap key activeRules (templates/settings.yaml): a page reads it to know
whether a rule is in force. Rules that are always on are not listed. One line per switchable rule, appended in ASCENDING order (Helm has no numeric sort):
  71  the definition delete guard (definitionGuard.enabled)
  72  a new application of a removed blueprint is refused, by the blueprint-close chart (blueprintClose.enabled: checked against the cluster at render)
  73  a removed blueprint takes no new approval, in the record guard (blueprintClose.enabled)
A rule added later puts its own line below the last one, with the value that switches it.
*/}}
{{- define "blueprint-rollout.activeRules" -}}
{{- $r := list -}}
{{- if .Values.definitionGuard.enabled }}{{- $r = append $r 71 }}{{- end -}}
{{- if .Values.blueprintClose.enabled }}{{- $r = append $r 72 }}{{- $r = append $r 73 }}{{- end -}}
{{- $r | toJson -}}
{{- end -}}

{{- /*
The version of the install.* rules the record guard carries (the annotation blueprints.krateo.io/install-rules on its policy), and the value of the settings key
installRules. ONE source for both: a unit test fails if they differ. A program that acts on install.* reads it first.
*/ -}}
{{- define "blueprint-rollout.installRulesVersion" -}}1{{- end -}}
