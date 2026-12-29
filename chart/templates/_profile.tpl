{{/*
The ChildPlatformProfile (selfservice.krateo.io/v1alpha1, cluster-scoped), shipped by the child-platform-profile chart.

Every platform-wide setting of a child Krateo (the vcluster substrate, the child installer lineage, the catalog blueprints,
the operators, the gated actions, ...) is the spec of the profile named `default`. It is NOT a value of this chart and
NOT in values.schema.json: a blueprint's schema holds only what a tenant may set per composition.

The render FAILS when the profile is absent. There are no defaults to fall back to: a chart that guessed would give every
child a setting nobody chose. `lookup` returns an empty object both when the profile does not exist and when the
render has no cluster (plain `helm template`), and both are refused the same way, with the same message. The
render tests therefore stub the profile (helm-unittest kubernetesProvider; hack/render-with-profile.sh for `helm template`).

The one exception is core-provider's image render, which has no cluster by design (its `lookup` is empty) and renders with
render-values.yaml. That file sets renderPreview: true, and only then, with no profile found, the stand-in in
files/render-profile.yaml (generated from the child-platform-profile chart by hack/gen-chart-ci.sh) is used. The flag cannot
reach an installed instance: the generated CRD refuses it (values.schema.json).

The lookup is anchored: kind, apiVersion and the name `default` are literals, never read from a value. It is its own
named template so that hack/render-with-profile.sh can swap exactly this one for a file read when there is no cluster.
*/}}
{{- define "selfservice-krateo.profileCR" -}}
{{- toJson (lookup "selfservice.krateo.io/v1alpha1" "ChildPlatformProfile" "" "default") -}}
{{- end -}}

{{/*
The profile's spec as JSON, or a failed render. Also the way to read profile keys that this chart does not merge
into .Values (childAccess), without a second lookup contract.
*/}}
{{- define "selfservice-krateo.profileSpec" -}}
{{- $cr := include "selfservice-krateo.profileCR" . | fromJson | default dict -}}
{{- $spec := get $cr "spec" -}}
{{/* The render-only stand-in. Taken ONLY when the lookup answered nothing AND renderPreview is the boolean true (set by
     render-values.yaml alone; the CRD refuses it in a composition). A real profile always wins, and a render without the flag
     fails below exactly as before. */}}
{{- if and (not (and (kindIs "map" $spec) $spec)) (eq (.Values.renderPreview | default false) true) -}}
{{-   $spec = get (.Files.Get "files/render-profile.yaml" | include "selfservice-krateo.parsed" | fromYaml) "spec" -}}
{{- end -}}
{{- if not (and (kindIs "map" $spec) $spec) -}}
{{-   fail "the ChildPlatformProfile named \"default\" (selfservice.krateo.io/v1alpha1, cluster-scoped) is absent or empty. The platform-wide settings of a child Krateo come from it and this chart has no defaults for them: install the child-platform-profile chart (an installer component) before creating a SelfserviceKrateo." -}}
{{- end -}}
{{- toJson $spec -}}
{{- end -}}

{{/* Recursive merge of src into dst: maps merge key by key, everything else (arrays, scalars, false, 0, "") replaces. */}}
{{- define "selfservice-krateo.deepSet" -}}
{{- $dst := index . 0 -}}
{{- $src := index . 1 -}}
{{- range $k, $v := $src -}}
{{-   if and (kindIs "map" $v) (kindIs "map" (get $dst $k)) -}}
{{-     include "selfservice-krateo.deepSet" (list (get $dst $k) $v) -}}
{{-   else -}}
{{-     $_ := set $dst $k $v -}}
{{-   end -}}
{{- end -}}
{{- end -}}

{{/*
selfservice-krateo.applyProfile: merge the profile's spec into .Values, in place and idempotently, so every template
reads the platform-wide keys at the same paths the chart's values.yaml carried before the profile existed.
Called first by applyPlatform and by the helpers that read nameOverride. The keys the profile must carry are
checked here, each by name, so a half-written profile fails with the missing path and not with a nil dereference.
*/}}
{{- define "selfservice-krateo.applyProfile" -}}
{{- $v := .Values -}}
{{- if not (hasKey $v "_profileApplied") -}}
{{-   $spec := include "selfservice-krateo.profileSpec" . | fromJson -}}
{{-   range $path := list "etcdSnapshots" "logShipper" "vcluster" "childKrateo" "childKrateo.releaseName" "childKrateo.namespace" "childKrateo.installer" "childKrateo.openstack" "childKrateo.authBasic" "childKrateo.agents.registryPull" "childKrateo.agents.kagentSettle" "childKrateo.telemetryGateway" "childKrateo.snowplow" "childKrateo.coreProvider" "childKrateo.blueprintRollout" "childKrateo.platformStatus" "childKrateo.gatedActions" "childKrateo.serviceDesk.platform" "childKrateo.nodes" "childKrateo.exposure" "childKrateo.ssoFederation.chart" "childKrateo.ssoFederation.identityChart" "childKrateo.ssoFederation.keystoneImage" "childKrateo.operators" -}}
{{-     $node := $spec -}}
{{-     $found := true -}}
{{-     range $part := splitList "." $path -}}
{{-       if and $found (kindIs "map" $node) (hasKey $node $part) -}}{{- $node = get $node $part -}}{{- else -}}{{- $found = false -}}{{- end -}}
{{-     end -}}
{{-     if not $found -}}
{{-       fail (printf "the ChildPlatformProfile \"default\" has no spec.%s; this chart has no default for it" $path) -}}
{{-     end -}}
{{-   end -}}
{{-   range $k := list "etcdSnapshots" "logShipper" "vcluster" "nameOverride" -}}
{{-     if hasKey $spec $k -}}{{- $_ := set $v $k (get $spec $k) -}}{{- end -}}
{{-   end -}}
{{-   include "selfservice-krateo.deepSet" (list $v.childKrateo $spec.childKrateo) -}}
{{-   $_ := set $v "_profileApplied" true -}}
{{- end -}}
{{- end -}}
