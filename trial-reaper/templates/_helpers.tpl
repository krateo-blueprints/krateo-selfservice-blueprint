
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
