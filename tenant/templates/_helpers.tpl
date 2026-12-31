{{/*
The team's namespace, checked once. helm does not apply the generated CRD's rules, so the chart refuses the same names itself.
*/}}
{{- define "tenant.namespace" -}}
{{- $team := required "team is required: the name of the team" .Values.team -}}
{{- if or (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $team)) (gt (len $team) 58) -}}
{{- fail "team must be lowercase letters, digits and '-', at most 58 characters" -}}
{{- end -}}
{{- $ns := printf "team-%s" $team -}}
{{- if contains "-x-" $ns -}}
{{- fail "this team name is reserved by the platform: it can't start with 'x-' or contain '-x-'" -}}
{{- end -}}
{{- $ns -}}
{{- end -}}

{{/*
A team is a namespace this release creates. One that exists is accepted only with this release's own Helm marks.
*/}}
{{- define "tenant.namespaceOwner" -}}
{{- $found := lookup "v1" "Namespace" "" (include "tenant.namespace" .) -}}
{{- if $found -}}
{{- $marks := (($found.metadata | default dict).annotations) | default dict -}}
{{- if or (ne (index $marks "meta.helm.sh/release-name" | default "") .Release.Name) (ne (index $marks "meta.helm.sh/release-namespace" | default "") .Release.Namespace) -}}
{{- fail "a namespace for this team name already exists and this team does not manage it: choose another name" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "tenant.labels" -}}
app.kubernetes.io/name: tenant
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{/*
The services. "offered" may be given: the kind's CompositionDefinition is in the namespace krateo-catalog, where an administrator registers the
blueprints meant for teams, and has been read by the platform (status). A name that is not there is refused, with one exception: a kind this team already
had, whose definition has left the namespace since, is "notOffered". It gives no right to create, and the rest of the team goes on. Without a cluster
(helm template) nothing can be looked up: every name is "notOffered". A name that is no kind is refused, and so are kinds that are never given, wherever
they are registered (the same list as in values.schema.json: tests/check_refused_kinds.py).
*/}}
{{- define "tenant.services" -}}
{{- $catalog := dict -}}
{{- $had := dict -}}
{{- range $rule := ((lookup "rbac.authorization.k8s.io/v1" "Role" (include "tenant.namespace" .) "team-member") | default dict).rules | default list -}}
{{- range $r := $rule.resources -}}
{{- $_ := set $had $r true -}}
{{- end -}}
{{- end -}}
{{- $cluster := false -}}
{{- range $ns := ((lookup "v1" "Namespace" "" "") | default dict).items | default list -}}
{{- $cluster = true -}}
{{- if eq $ns.metadata.name "krateo-catalog" -}}
{{- range $d := ((lookup "core.krateo.io/v1alpha1" "CompositionDefinition" "krateo-catalog" "") | default dict).items | default list -}}
{{- $status := $d.status | default dict -}}
{{- if and $status.resource (hasPrefix "composition.krateo.io/" ($status.apiVersion | default "")) -}}
{{- $_ := set $catalog $status.resource true -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $offered := list -}}
{{- $notOffered := list -}}
{{- range $s := .Values.services | default list -}}
{{- if not (regexMatch "^[a-z][-a-z0-9]*$" (toString $s)) -}}
{{- fail "services: each entry must be the plural of a composition kind (lowercase letters, digits and '-'); a wildcard is refused" -}}
{{- end -}}
{{- if has $s (list "selfservicekrateoes" "selfservicekrateos" "selfservicekrateo" "tenants" "vclusters" "installers" "compositiondefinitions") -}}
{{- fail "services lists one of the platform's own kinds, which can't be given to a team" -}}
{{- end -}}
{{- if hasKey $catalog $s -}}
{{- $offered = append $offered $s -}}
{{- else if and $cluster (not (hasKey $had $s)) -}}
{{- fail "services names a blueprint that isn't registered in the namespace krateo-catalog, so it can't be given to a team: register it there, or correct the name in the form" -}}
{{- else -}}
{{- $notOffered = append $notOffered $s -}}
{{- end -}}
{{- end -}}
{{- dict "offered" ($offered | uniq | sortAlpha) "notOffered" ($notOffered | uniq | sortAlpha) | toJson -}}
{{- end -}}

{{/*
The members, split in two: "added" may be bound, "waiting" may not (yet). A name is bound only when the platform has given that exact name
a namespace of its own at sign-in (annotation krateo.io/tenant-username on a tenant-* namespace, written by tenant onboarding) and that
namespace is not marked as without access; if one of several is marked, the name is closed. A name nobody has signed in with is never bound: a binding would reserve it.
*/}}
{{- define "tenant.members" -}}
{{- $known := dict -}}
{{- $shut := dict -}}
{{- $list := lookup "v1" "Namespace" "" "" -}}
{{- range $ns := (($list | default dict).items) | default list -}}
{{- $user := index (($ns.metadata.annotations) | default dict) "krateo.io/tenant-username" -}}
{{- $closed := eq (index (($ns.metadata.labels) | default dict) "identity.krateo.io/access" | default "") "none" -}}
{{- if and $user (hasPrefix "tenant-" $ns.metadata.name) -}}
{{- $_ := set (ternary $shut $known $closed) $user true -}}
{{- end -}}
{{- end -}}
{{- $added := list -}}
{{- $waiting := list -}}
{{- $closed := list -}}
{{- range $m := .Values.members | default list -}}
{{- $name := required "members: each entry needs a name" $m.name -}}
{{- if hasKey $shut $name -}}
{{- $closed = append $closed $name -}}
{{- else if hasKey $known $name -}}
{{- $added = append $added $name -}}
{{- else -}}
{{- $waiting = append $waiting $name -}}
{{- end -}}
{{- end -}}
{{- dict "added" ($added | uniq | sortAlpha) "waiting" ($waiting | uniq | sortAlpha) "closed" ($closed | uniq | sortAlpha) | toJson -}}
{{- end -}}

{{/*
Services the team had and no longer has, from the Role this release wrote before. Members keep reading what they ordered of those kinds and
can't create, change or delete it; the orders themselves stay. Argument: dict "root" $ "current" <services>.
*/}}
{{- define "tenant.withdrawn" -}}
{{- $out := list -}}
{{- $role := lookup "rbac.authorization.k8s.io/v1" "Role" (include "tenant.namespace" .root) "team-member" -}}
{{- range $rule := (($role | default dict).rules) | default list -}}
{{- range $r := $rule.resources -}}
{{- if not (has $r $.current) -}}
{{- $out = append $out $r -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $out | uniq | sortAlpha | toJson -}}
{{- end -}}
