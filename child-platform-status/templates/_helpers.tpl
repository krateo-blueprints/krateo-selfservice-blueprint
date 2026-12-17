{{/* child-platform-status.groupName: a group string as the name part of a Kubernetes object name.

     A group claim may be a full path ("/acme/dev"), and "/" is illegal in a name. A string with no "/" is returned UNCHANGED, so a
     bare group such as "admins" names its objects exactly as before. Any other becomes <sanitised>-<first 8 hex of sha256(the
     full string)>: lowercased, runs of characters outside [a-z0-9-] turned into "-", trimmed, cut to 40 characters ("g" when
     nothing is left). The same definition is used by every chart of this repository that names an object from a group.
     The subject of a binding is never passed through this: it stays the group string exactly as the token carries it. */}}
{{- define "child-platform-status.groupName" -}}
{{- $g := . -}}
{{- if not (contains "/" $g) -}}
{{- $g -}}
{{- else -}}
{{- $s := regexReplaceAll "[^a-z0-9-]+" (lower $g) "-" | trimAll "-" | trunc 40 | trimSuffix "-" -}}
{{- printf "%s-%s" (default "g" $s) (sha256sum $g | trunc 8) -}}
{{- end -}}
{{- end -}}

{{/* child-platform-status.readerName: the Role and RoleBinding name of one reader group. Both are namespaced objects, whose
     name may have 253 characters: a longer name fails the render, it is never cut. */}}
{{- define "child-platform-status.readerName" -}}
{{- $n := printf "%s-read-platform-status-page" (include "child-platform-status.groupName" .) -}}
{{- if gt (len $n) 253 -}}
{{- fail (printf "readerGroups: the group %q gives the object name %q, which is longer than 253 characters" . $n) -}}
{{- end -}}
{{- $n -}}
{{- end -}}
