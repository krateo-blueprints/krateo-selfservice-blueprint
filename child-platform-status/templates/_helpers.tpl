{{/* child-platform-status.groupName: a group string as a Kubernetes object name.

     A group claim may be a full path ("/acme/dev"), and "/" is illegal in a name. A string that is already a legal DNS-1123
     name (labels joined by dots, at most 200 characters) is returned UNCHANGED, so a bare group such as "admins" names its
     objects exactly as before. Any other string becomes <sanitised>-<first 8 hex of sha256(the full string)>: lowercased,
     every character outside [a-z0-9] turned into "-", the ends trimmed, cut to 54 characters, so the result is at most 63
     characters and two strings that sanitise alike (for example "/acme/dev" and "acme-dev") never share a name.
     The subject of a binding is never passed through this: it stays the group string exactly as the token carries it. */}}
{{- define "child-platform-status.groupName" -}}
{{- $g := toString . -}}
{{- if and (le (len $g) 200) (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$" $g) -}}
{{- $g -}}
{{- else -}}
{{- $s := regexReplaceAll "[^a-z0-9]" (lower $g) "-" | trimAll "-" | trunc 54 | trimAll "-" -}}
{{- $h := sha256sum $g | trunc 8 -}}
{{- if $s -}}{{- printf "%s-%s" $s $h -}}{{- else -}}{{- $h -}}{{- end -}}
{{- end -}}
{{- end -}}
