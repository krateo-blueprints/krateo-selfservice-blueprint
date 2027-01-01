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

{{- define "tenant.adminsOnly" -}}
This service can only be ordered by the platform's administrators.
{{- end -}}

{{/*
The kinds no team is ever given. An empty list means a broken package, and nothing is rendered from one.
*/}}
{{- define "tenant.neverOffered" -}}
{{- $kinds := .Files.Get "files/never-offered.yaml" | fromYamlArray -}}
{{- if not $kinds -}}
{{- fail "files/never-offered.yaml is missing or empty in this package of the chart" -}}
{{- end -}}
{{- $kinds | toJson -}}
{{- end -}}

{{/*
The services. "offered" may be given: the kind's CompositionDefinition is in the namespace krateo-catalog, where an administrator registers the
blueprints meant for teams, and has been read by the platform (status). Every other name is "notOffered" and gives no right. A name that is no kind is
refused, and so are the kinds no team is ever given, wherever they are registered (files/never-offered.yaml). The form's rule refuses those before the order
is stored; here they stop a new team, but never one that exists: it gets no right on them and the rest of its form still applies ("adminsOnly").
*/}}
{{- define "tenant.services" -}}
{{- $catalog := dict -}}
{{- range $ns := ((lookup "v1" "Namespace" "" "") | default dict).items | default list -}}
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
{{- $adminsOnly := list -}}
{{- $never := include "tenant.neverOffered" . | fromJsonArray -}}
{{- $exists := lookup "v1" "Namespace" "" (include "tenant.namespace" .) -}}
{{- $n := 0 -}}
{{- $refusal := include "tenant.adminsOnly" . -}}
{{- range $s := .Values.services | default list -}}
{{- $n = add1 $n -}}
{{- if not (regexMatch "^[a-z][-a-z0-9]*$" (toString $s)) -}}
{{- fail "services: each entry must be the plural of a composition kind (lowercase letters, digits and '-'); a wildcard is refused" -}}
{{- end -}}
{{- if has $s $never -}}
{{- if not $exists -}}
{{- fail (printf "services: entry %d: %s" (int $n) $refusal) -}}
{{- end -}}
{{- $adminsOnly = append $adminsOnly $s -}}
{{- $notOffered = append $notOffered $s -}}
{{- else if hasKey $catalog $s -}}
{{- $offered = append $offered $s -}}
{{- else -}}
{{- $notOffered = append $notOffered $s -}}
{{- end -}}
{{- end -}}
{{- dict "offered" ($offered | uniq | sortAlpha) "notOffered" ($notOffered | uniq | sortAlpha) "adminsOnly" ($adminsOnly | uniq | sortAlpha) | toJson -}}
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
can't create, change or delete it; the orders themselves stay. A kind of files/never-offered.yaml isn't readable either. Argument: dict "root" $ "current" <services>.
*/}}
{{- define "tenant.withdrawn" -}}
{{- $out := list -}}
{{- $never := include "tenant.neverOffered" .root | fromJsonArray -}}
{{- $role := lookup "rbac.authorization.k8s.io/v1" "Role" (include "tenant.namespace" .root) "team-member" -}}
{{- range $rule := (($role | default dict).rules) | default list -}}
{{- range $r := $rule.resources -}}
{{- if not (or (has $r $.current) (has $r $never)) -}}
{{- $out = append $out $r -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $out | uniq | sortAlpha | toJson -}}
{{- end -}}
