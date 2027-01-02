{{/*
Child access (docs/child-access.md): a read-only identity inside the child and a kubeconfig for it on the
parent, for whatever reads the child from the parent. Everything here is behind childAccess.enabled
(default false): with it off, no helper below is called and every rendered byte is what it was before.

What the contract promises (the vcluster mechanics stay in this chart):
  - in the child: ServiceAccount showback-reader in the child's krateo-system, a ClusterRole and a
    ClusterRoleBinding of the same name, and a long-lived service-account token Secret, all seeded in the
    init manifests (vcluster.yaml);
  - on the parent, in the composition's own namespace: a Secret <cluster>-child-access with the key
    kubeconfig (child-access.yaml);
  - on the composition: status.childAccess {version, secretRef, identity, observedAt}, read from the
    state ConfigMap <cluster>-child-access-state through the selfservice-status RESTAction.

How the token reaches the parent with no Job and no credential in the CR: the child's token Secret carries
vcluster's force-sync annotation, so the syncer (which runs in the host namespace, out of the tenant's
reach) copies it to a host Secret, converting its type to Opaque. The chart reads that copy with a lookup
and writes the kubeconfig Secret from it.
*/}}

{{/*
The platform's child access settings, as JSON: (include "selfservice-krateo.childAccessConfig" .) | fromJson. They are the platform's, never
the composition's: they come from the cluster-scoped ChildPlatformProfile named default (selfservice.krateo.io/v1alpha1),
.spec.childAccess. With no profile, or no childAccess in it, or enabled not true, the feature is off. Only enabled and rotationDays are
required of the profile; the others are optional and default as shown (rotationEpoch 0, readers empty, pluralOverrides empty, readResources
empty). readers is who may read the parent Secret, a list of {namespace, name}. DEPRECATED, for this version only: while readers is empty the
one account of collectorServiceAccount (default cmp-usage-collector in krateo-system) keeps the right, so a profile written before readers
existed loses nothing. The next version drops that key, and an empty list then means nobody.
*/}}
{{- define "selfservice-krateo.childAccessConfig" -}}
{{- /* A lookup of a kind the API server does not serve is an error in a real install, not an empty answer, so it is guarded by what the cluster serves. */ -}}
{{- $p := dict -}}
{{- if .Capabilities.APIVersions.Has "selfservice.krateo.io/v1alpha1/ChildPlatformProfile" -}}
{{-   $p = lookup "selfservice.krateo.io/v1alpha1" "ChildPlatformProfile" "" "default" | default dict -}}
{{- end -}}
{{- $ca := (($p.spec | default dict).childAccess | default dict) -}}
{{- $readers := $ca.readers | default list -}}
{{- if not $readers -}}
{{-   $sa := $ca.collectorServiceAccount | default dict -}}
{{-   $readers = list (dict "namespace" ($sa.namespace | default "krateo-system") "name" ($sa.name | default "cmp-usage-collector")) -}}
{{- end -}}
{{- dict "enabled" (eq (toString $ca.enabled) "true") "days" (int ($ca.rotationDays | default 90)) "epoch" (int ($ca.rotationEpoch | default 0)) "readers" $readers "pluralOverrides" ($ca.pluralOverrides | default dict) "readResources" ($ca.readResources | default list) | toJson -}}
{{- end -}}

{{/*
The rotation and identity state, as JSON: (include "selfservice-krateo.childAccessState" .) | fromJson.
  generation   names the child's token Secret (showback-reader-token-<generation>); a new one is a new
               Secret, and vcluster deletes the old one when it leaves the init manifests, which also
               invalidates the old token.
  rotatedAt    when the generation last changed (RFC3339, UTC).
  due          true when rotation.days have passed, or rotation.epoch moved: the generation steps once.
It reads the state ConfigMap this release wrote, so it is stable between renders; with no ConfigMap (a first
render, or a CI render with no cluster) the generation is 1.
*/}}
{{- define "selfservice-krateo.childAccessState" -}}
{{- $ca := include "selfservice-krateo.childAccessConfig" . | fromJson -}}
{{- $days := int $ca.days -}}
{{- $epoch := int $ca.epoch -}}
{{- $cluster := include "selfservice-krateo.clusterName" . -}}
{{- $now := dateInZone "2006-01-02T15:04:05Z" now "UTC" -}}
{{- $gen := 1 -}}
{{- $rotatedAt := $now -}}
{{- $observedGen := 0 -}}
{{- $observedAt := "" -}}
{{- $stored := false -}}
{{- with (lookup "v1" "ConfigMap" .Release.Namespace (printf "%s-child-access-state" $cluster)) -}}
{{-   $d := .data | default dict -}}
{{-   if $d.generation -}}
{{-     $stored = true -}}
{{-     $gen = int $d.generation -}}
{{-     $rotatedAt = $d.rotatedAt | default $now -}}
{{-     $observedGen = int ($d.observedGeneration | default 0) -}}
{{-     $observedAt = $d.observedAt | default "" -}}
{{-     $age := sub (now | unixEpoch | int64) ((toDate "2006-01-02T15:04:05Z07:00" $rotatedAt).Unix | int64) -}}
{{-     if or (ge (int64 $age) (mul (int64 $days) 86400)) (ne (int ($d.epoch | default 0)) $epoch) -}}
{{-       $gen = add1 $gen -}}
{{-       $rotatedAt = $now -}}
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- dict "generation" $gen "rotatedAt" $rotatedAt "epoch" $epoch "stored" $stored "observedGeneration" $observedGen "observedAt" $observedAt "now" $now "tokenName" (printf "showback-reader-token-%d" $gen) "secretName" (printf "%s-child-access" $cluster) "stateName" (printf "%s-child-access-state" $cluster) | toJson -}}
{{- end -}}

{{/*
The kind -> resource plural the reader role needs. A MeterDefinition names a kind, an RBAC rule names a
resource, and the chart cannot ask the child's API for the mapping, so it applies the Kubernetes default
(lower case; es after s, x, z, ch, sh; ies after a consonant and y; s otherwise). A kind whose plural
differs is listed in the profile's childAccess.pluralOverrides as "<group>/<Kind>": "<plural>".
*/}}
{{- define "selfservice-krateo.childAccessPlural" -}}
{{- $root := index . 0 -}}
{{- $group := index . 1 -}}
{{- $kind := index . 2 -}}
{{- $over := ((include "selfservice-krateo.childAccessConfig" $root | fromJson).pluralOverrides) -}}
{{- $l := lower $kind -}}
{{- if hasKey $over (printf "%s/%s" $group $kind) -}}
{{- index $over (printf "%s/%s" $group $kind) -}}
{{- else if or (hasSuffix "s" $l) (hasSuffix "x" $l) (hasSuffix "z" $l) (hasSuffix "ch" $l) (hasSuffix "sh" $l) -}}
{{- $l }}es
{{- else if and (hasSuffix "y" $l) (not (regexMatch "[aeiou]y$" $l)) -}}
{{- trimSuffix "y" $l }}ies
{{- else -}}
{{- $l }}s
{{- end -}}
{{- end -}}

{{/*
The extra read grants, as a YAML list of ClusterRole rules: one rule per API group, the resources sorted.
They come from the MeterDefinition resources on the parent (showback.krateo.io/v1alpha1, cluster-scoped),
read with a lookup, guarded by Capabilities (a lookup of a kind the cluster does not serve is an error, not an empty answer), so
the list is empty when the kind is not served (showback not installed) or has no object. Only a well-formed group and kind count; the core group's secrets and configmaps are never granted,
whatever a MeterDefinition says; what the base rules already cover is not repeated.
*/}}
{{- define "selfservice-krateo.childAccessMeterRules" -}}
{{- $byGroup := dict -}}
{{- $base := dict "" (list "pods" "persistentvolumeclaims" "namespaces" "services") "metrics.k8s.io" (list "pods" "nodes") -}}
{{- $meters := list -}}
{{- if $.Capabilities.APIVersions.Has "showback.krateo.io/v1alpha1/MeterDefinition" -}}
{{-   $meters = (lookup "showback.krateo.io/v1alpha1" "MeterDefinition" "" "").items | default list -}}
{{- end -}}
{{- range $meters -}}
{{-   $res := ((.spec | default dict).match | default dict).resource | default dict -}}
{{-   $g := $res.group | default "" | toString -}}
{{-   $k := $res.kind | default "" | toString -}}
{{-   if and (regexMatch "^[A-Za-z][A-Za-z0-9]*$" $k) (regexMatch "^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$|^$" $g) (ne $g "composition.krateo.io") -}}
{{-     $r := include "selfservice-krateo.childAccessPlural" (list $ $g $k) -}}
{{-     if not (and (eq $g "") (has $r (list "secrets" "configmaps"))) -}}
{{-       if not (has $r (index $base $g | default list)) -}}
{{-         $_ := set $byGroup $g (append (index $byGroup $g | default list) $r | uniq | sortAlpha) -}}
{{-       end -}}
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- $rules := list -}}
{{- range $g := keys $byGroup | sortAlpha -}}
{{-   $rules = append $rules (dict "apiGroups" (list $g) "resources" (index $byGroup $g) "verbs" (list "get" "list" "watch")) -}}
{{- end -}}
{{- $rules | include "selfservice-krateo.yaml" -}}
{{- end -}}

{{/*
The platform's own extra read grants (profile childAccess.readResources, a list of {group, resource}, empty by default), as a YAML list of
ClusterRole rules after the ones above: one rule per API group, the resources sorted, get and list only. Refused here as well as by the
profile's schema, because a profile may be older than its schema or written past it: anything but these two fields; a group without a dot
(the core group, apps, batch); any *.k8s.io group (RBAC, authentication, certificates); a wildcard or a subresource; and every group or
resource whose name speaks of a credential. A name says little about what a kind holds, so the last rule is deliberately too strict.
*/}}
{{- define "selfservice-krateo.childAccessReadRules" -}}
{{- $list := (include "selfservice-krateo.childAccessConfig" . | fromJson).readResources -}}
{{- $credential := "secret|token|credential|passw|kubeconfig|vault|key|auth" -}}
{{- $byGroup := dict -}}
{{- if not (kindIs "slice" $list) -}}
{{-   fail "childAccess.readResources of the ChildPlatformProfile must be a list of {group, resource}." -}}
{{- end -}}
{{- range $e := $list -}}
{{-   if not (and (kindIs "map" $e) (eq (len $e) 2) (hasKey $e "group") (hasKey $e "resource")) -}}
{{-     fail "childAccess.readResources of the ChildPlatformProfile: every entry has exactly the fields group and resource." -}}
{{-   end -}}
{{-   $g := toString $e.group -}}
{{-   $r := toString $e.resource -}}
{{-   if or (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?([.][a-z0-9]([-a-z0-9]*[a-z0-9])?)+$" $g)) (regexMatch "k8s[.]io$" $g) (regexMatch $credential $g) -}}
{{-     fail "childAccess.readResources of the ChildPlatformProfile: a group must be a full API group name with a dot, not a Kubernetes group (*.k8s.io), and not one named after credentials." -}}
{{-   end -}}
{{-   if or (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $r)) (regexMatch $credential $r) -}}
{{-     fail "childAccess.readResources of the ChildPlatformProfile: a resource must be one lower-case plural, without a wildcard or a subresource, and not one named after credentials." -}}
{{-   end -}}
{{-   $_ := set $byGroup $g (append (index $byGroup $g | default list) $r | uniq | sortAlpha) -}}
{{- end -}}
{{- $rules := list -}}
{{- range $g := keys $byGroup | sortAlpha -}}
{{-   $rules = append $rules (dict "apiGroups" (list $g) "resources" (index $byGroup $g) "verbs" (list "get" "list")) -}}
{{- end -}}
{{- $rules | include "selfservice-krateo.yaml" -}}
{{- end -}}

{{/*
The child's objects, YAML documents for the init manifests: (include "selfservice-krateo.childAccessManifests" (list . <child namespace>)).
*/}}
{{- define "selfservice-krateo.childAccessManifests" -}}
{{- $root := index . 0 -}}
{{- $ns := index . 1 -}}
{{- $st := include "selfservice-krateo.childAccessState" $root | fromJson -}}
{{- $extra := concat (include "selfservice-krateo.childAccessMeterRules" $root | fromYamlArray) (include "selfservice-krateo.childAccessReadRules" $root | fromYamlArray) -}}
{{- $rules := concat (list
      (dict "apiGroups" (list "") "resources" (list "pods" "persistentvolumeclaims" "namespaces" "services") "verbs" (list "get" "list" "watch"))
      (dict "apiGroups" (list "composition.krateo.io") "resources" (list "*") "verbs" (list "get" "list" "watch"))
      (dict "apiGroups" (list "metrics.k8s.io") "resources" (list "pods" "nodes") "verbs" (list "get" "list" "watch")))
    $extra -}}
apiVersion: v1
kind: ServiceAccount
metadata:
  name: showback-reader
  namespace: {{ $ns | quote }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: showback-reader
rules:
{{ include "selfservice-krateo.yaml" $rules }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: showback-reader
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: showback-reader
subjects:
  - kind: ServiceAccount
    name: showback-reader
    namespace: {{ $ns | quote }}
---
apiVersion: v1
kind: Secret
type: kubernetes.io/service-account-token
metadata:
  name: {{ $st.tokenName }}
  namespace: {{ $ns | quote }}
  annotations:
    kubernetes.io/service-account.name: showback-reader
    vcluster.loft.sh/force-sync: "true"
{{- end -}}
