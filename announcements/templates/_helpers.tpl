{{- /*
jq definitions for the values announcements-service takes from the request extras and splices into a path. A value is
spliced only if it is a DNS-1123 name (dns1123: subdomain, for a group, a composition or a blueprint name; label1123: label,
for a namespace and an API version) and the Kind is a plain identifier. Anything else makes the iterator yield nothing, so
no call is made and the caller gets the home list.
*/ -}}
{{- define "announcements.validate" -}}
def dns1123: type == "string" and length >= 1 and length <= 253 and test("^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$");
def label1123: type == "string" and length >= 1 and length <= 63 and test("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$");
def kindname: type == "string" and length >= 1 and length <= 63 and test("^[A-Za-z][A-Za-z0-9]*$");
def str: if type == "string" then . else "" end;
{{- end -}}

{{- /* The stage filter: keeps what the final filter needs, drops the rest of each object (managedFields and the like). */ -}}
{{- define "announcements.stageFilter" -}}
[.announcements.items[]? | { name: .metadata.name, namespace: .metadata.namespace, spec: (.spec // {}) }]
{{- end -}}

{{- /*
The final filter. Argument: the jq expression that decides whether an item is shown, over $bp (the requested blueprint,
"" on the home page) and the item's own blueprint (.spec.blueprint).
Output: { count, items: [ { name, namespace, scope, severity, title, text, startsAt, endsAt, [blueprint], [titleKey], [titleParams], [textKey], [textParams] } ] }
  scope  "platform" (platform namespace, no blueprint), "tenant" (any other namespace, no blueprint), "service" (blueprint set)
Active now: startsAt <= now < endsAt. An object whose timestamps cannot be read is dropped, never shown.
Sorted error, warning, info, then startsAt, namespace, name; cut at maxItems after sorting: the same input gives the same bytes.
Argument "derive": true on the service action, which takes the blueprint from the explicit extra `blueprint` when present and
otherwise from the composition it read as the caller (.composition.cd and .composition.cdns, see restaction-service.yaml).
Argument "page": true on the blueprint-page action, whose extras `name` and `namespace` are the blueprint's own (a CompositionDefinition's).
A notice that sets spec.blueprintNamespace matches only that namespace ($ns); with the explicit `blueprint` override ($anyns) it
matches the name only. See "announcements.matchBlueprint".
THE ORDER IS A GUARANTEED CONTRACT: the portal takes the first N items as returned and never sorts client-side.
titleKey/titleParams and textKey/textParams are emitted only when set; title and text are always present (the fallback).
*/ -}}
{{- /* The select expression of the two actions that show service notices: no blueprint, or this blueprint (and, when the notice names a namespace, that namespace). */ -}}
{{- define "announcements.matchBlueprint" -}}
(bp == "" or (bp == $bp and ((.spec.blueprintNamespace // "") as $w | $w == "" or $anyns or $w == $ns)))
{{- end -}}

{{- define "announcements.finalFilter" -}}
def ts: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
def rank: { "error": 0, "warning": 1, "info": 2 }[.] // 3;
def bp: (.spec.blueprint // "");
def active($now): (try ((.spec.startsAt | ts) <= $now and $now < (.spec.endsAt | ts)) catch false);
{{- if .derive }}
{{ include "announcements.validate" . }}
((.blueprint // "") | if type == "string" then . else "" end) as $override
| ((try .composition.cd catch "") | if dns1123 then . else "" end) as $derived
| (if $override != "" then $override else $derived end) as $bp
| ((try .composition.cdns catch "") | if label1123 then . else "" end) as $ns
| ($override != "") as $anyns
{{- else if .page }}
{{ include "announcements.validate" . }}
((.name // "") | str | if dns1123 then . else "" end) as $bp
| ((.namespace // "") | str | if label1123 then . else "" end) as $ns
| false as $anyns
{{- else }}
"" as $bp | "" as $ns | false as $anyns
{{- end }}
| now as $now
| ([ (.announcements // [])[]
     | select(active($now))
     | select({{ .select }}) ]
   | sort_by([(.spec.severity | rank), .spec.startsAt, .namespace, .name])
   | .[:{{ .max }}]
   | map({ name: .name,
           namespace: .namespace,
           scope: (if bp != "" then "service" elif .namespace == "{{ .platform }}" then "platform" else "tenant" end),
           severity: .spec.severity,
           title: .spec.title,
           text: .spec.text,
           startsAt: .spec.startsAt,
           endsAt: .spec.endsAt }
         + (if bp != "" then { blueprint: bp } else {} end)
         + (if (.spec.titleKey // "") != "" then { titleKey: .spec.titleKey } else {} end)
         + (if (.spec.titleParams // {}) != {} then { titleParams: .spec.titleParams } else {} end)
         + (if (.spec.textKey // "") != "" then { textKey: .spec.textKey } else {} end)
         + (if (.spec.textParams // {}) != {} then { textParams: .spec.textParams } else {} end))) as $items
| { count: ($items | length), items: $items }
{{- end -}}

{{- /* The namespace of the admin page objects, and the groups that may read them. */ -}}
{{- define "announcements.portalNs" -}}
{{- default .Values.platformNamespace .Values.portal.namespace -}}
{{- end -}}
{{- define "announcements.portalAdmins" -}}
{{- $g := default .Values.adminGroups .Values.portal.adminGroups -}}
{{- range $g -}}
{{- if or (hasPrefix "system:" .) (contains "*" .) -}}
{{- fail (printf "portal.adminGroups: %q is refused (system:* groups and * are never granted the admin page)" .) -}}
{{- end -}}
{{- end -}}
{{- toJson $g -}}
{{- end -}}

{{- /*
The word the page's texts use for the owner of a namespace: "tenant" (the default) or "organization". Anything else is refused here
as well as by the schema, so a render with --skip-schema-validation refuses it too.
*/ -}}
{{- define "announcements.word" -}}
{{- $w := ((.Values.tenancy | default dict).word | default "tenant") -}}
{{- if not (has $w (list "tenant" "organization")) -}}
{{- fail (printf "tenancy.word must be \"tenant\" or \"organization\", got %q" $w) -}}
{{- end -}}
{{- $w -}}
{{- end -}}

{{- /* The ending of the second catalog key a sentence has when the word is "organization": the first key stays as it is. */ -}}
{{- define "announcements.keyEnd" -}}
{{- if eq (include "announcements.word" .) "organization" }}-organization{{ end -}}
{{- end -}}

{{- /* The query string of the namespace list: tenancy.label as a label selector, URL-encoded. A bare key means key=true. */ -}}
{{- define "announcements.tenantSelector" -}}
{{- $l := ((.Values.tenancy | default dict).label | default "krateo.io/tenant") -}}
{{- (ternary $l (printf "%s=true" $l) (contains "=" $l)) | urlquery -}}
{{- end -}}
