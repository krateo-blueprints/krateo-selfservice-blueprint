
{{- /* true when tenancy.word is "organization", empty for "tenant"; any other word is refused here too (the schema does it, this holds without it). */ -}}
{{- define "tenant-admission.org" -}}
{{- $w := ((.Values.tenancy | default dict).word | default "tenant") -}}
{{- if not (has $w (list "tenant" "organization")) -}}
{{- fail (printf "tenancy.word must be \"tenant\" or \"organization\", got %q" $w) -}}
{{- end -}}
{{- if eq $w "organization" }}true{{ end -}}
{{- end -}}
