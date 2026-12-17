{{- /* The stage filter: keeps what the final filter needs, drops the rest of each object (managedFields and the like). */ -}}
{{- define "announcements.stageFilter" -}}
[.announcements.items[]? | { name: .metadata.name, namespace: .metadata.namespace, spec: (.spec // {}) }]
{{- end -}}

{{- /*
The final filter. Argument: the jq expression that decides whether an item is shown, over $bp (the requested blueprint,
"" on the home page) and the item's own blueprint (.spec.blueprint).
Output: { count, items: [ { name, namespace, scope, severity, title, text, startsAt, endsAt, [blueprint], [key], [params] } ] }
  scope  "platform" (platform namespace, no blueprint), "tenant" (any other namespace, no blueprint), "service" (blueprint set)
Active now: startsAt <= now < endsAt. An object whose timestamps cannot be read is dropped, never shown.
Sorted error, warning, info, then startsAt, namespace, name; cut at maxItems after sorting: the same input gives the same bytes.
*/ -}}
{{- define "announcements.finalFilter" -}}
def ts: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
def rank: { "error": 0, "warning": 1, "info": 2 }[.] // 3;
def bp: (.spec.blueprint // "");
def active($now): (try ((.spec.startsAt | ts) <= $now and $now < (.spec.endsAt | ts)) catch false);
(.blueprint // "" | if type == "string" then . else "" end) as $bp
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
         + (if (.spec.key // "") != "" then { key: .spec.key } else {} end)
         + (if (.spec.params // {}) != {} then { params: .spec.params } else {} end))) as $items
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
