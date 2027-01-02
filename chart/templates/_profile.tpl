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
{{-   include "selfservice-krateo.ownInstaller" . -}}
{{-   include "selfservice-krateo.deskOrganization" . -}}
{{-   include "selfservice-krateo.rolloutPlace" . -}}
{{-   $_ := set $v "_profileApplied" true -}}
{{- end -}}
{{- end -}}

{{/*
selfservice-krateo.ownInstaller: childKrateo.installer.platforms (the profile only, never the CR) gives one platform its own inner installer.
An entry is for this platform when its namespace is the release namespace AND its name is the cluster name. It replaces
childKrateo.installer.version and .componentVersions AS A WHOLE: nothing of the default is mixed in. Without an entry, nothing changes.
Run inside applyProfile, so every template and every version floor reads the platform's own values.
Every refusal is a fixed text: the platform's owner reads it, so it names no other platform and no version.
*/}}
{{- define "selfservice-krateo.ownInstaller" -}}
{{- $v := .Values -}}
{{- $installer := $v.childKrateo.installer -}}
{{- $platforms := $installer.platforms | default list -}}
{{- if not (kindIs "slice" $platforms) -}}
{{-   fail "childKrateo.installer.platforms must be a list" -}}
{{- end -}}
{{- $cluster := include "selfservice-krateo.clusterName" . -}}
{{- $own := list -}}
{{- range $e := $platforms -}}
{{-   if and (kindIs "map" $e) (eq (toString $e.namespace) $.Release.Namespace) (eq (toString $e.name) $cluster) -}}
{{-     $own = append $own $e -}}
{{-   end -}}
{{- end -}}
{{- $_ := unset $installer "platforms" -}}
{{- if gt (len $own) 1 -}}
{{-   fail "childKrateo.installer.platforms has more than one entry for this platform" -}}
{{- end -}}
{{- if $own -}}
{{-   $e := first $own -}}
{{-   if not (and (kindIs "string" $e.version) (regexMatch (include "selfservice-krateo.exactVersion" .) (toString $e.version))) -}}
{{-     fail "childKrateo.installer.platforms: the entry for this platform needs a version that is an exact semantic version" -}}
{{-   end -}}
{{-   if not (and (hasKey $e "componentVersions") (kindIs "map" $e.componentVersions)) -}}
{{-     fail "childKrateo.installer.platforms: the entry for this platform needs componentVersions, a map of name to version ({} holds nothing)" -}}
{{-   end -}}
{{-   $_ := set $installer "version" $e.version -}}
{{-   $_ := set $installer "componentVersions" (deepCopy $e.componentVersions) -}}
{{-   $_ := set $v "_ownInstaller" (dict "version" $e.version "allowDowngradeFrom" ($e.allowDowngradeFrom | default "")) -}}
{{- end -}}
{{- end -}}

{{/*
selfservice-krateo.deskOrganization: childKrateo.serviceDesk.platform.organizations (the profile only, never the CR) says which organization
of the service desk a platform belongs to. An entry is for this platform when its namespace is the release namespace AND its name is the
cluster name, as in ownInstaller. The list itself is taken out of the values: no template sees another platform's entry. The number is
kept as text in _deskOrganizationId; without an entry the key is absent, and only childKrateo.serviceDesk.list needs it.
Every refusal is a fixed text: the platform's owner reads it, so it names no other platform and no number.
*/}}
{{- define "selfservice-krateo.deskOrganization" -}}
{{- $v := .Values -}}
{{- $sdp := dig "serviceDesk" "platform" dict $v.childKrateo -}}
{{- $orgs := $sdp.organizations | default list -}}
{{- if not (kindIs "slice" $orgs) -}}
{{-   fail "childKrateo.serviceDesk.platform.organizations must be a list" -}}
{{- end -}}
{{- $cluster := include "selfservice-krateo.clusterName" . -}}
{{- $own := list -}}
{{- range $e := $orgs -}}
{{-   if and (kindIs "map" $e) (eq (toString $e.namespace) $.Release.Namespace) (eq (toString $e.name) $cluster) -}}
{{-     $own = append $own $e -}}
{{-   end -}}
{{- end -}}
{{- $_ := unset $sdp "organizations" -}}
{{- if gt (len $own) 1 -}}
{{-   fail "childKrateo.serviceDesk.platform.organizations has more than one entry for this platform" -}}
{{- end -}}
{{- if $own -}}
{{/* JSON numbers arrive as float64: a whole number from 1 to 2^53-1, the largest one that is still exact. */}}
{{-   $id := (first $own).organizationId -}}
{{-   if not (and (or (kindIs "float64" $id) (kindIs "int64" $id) (kindIs "int" $id)) (eq (float64 $id) (floor $id)) (ge (float64 $id) 1.0) (le (float64 $id) 9007199254740991.0)) -}}
{{-     fail "childKrateo.serviceDesk.platform.organizations: the entry for this platform needs an organizationId that is a whole number above 0" -}}
{{-   end -}}
{{-   $_ := set $v "_deskOrganizationId" (printf "%d" (int64 $id)) -}}
{{- end -}}
{{- end -}}

{{/*
selfservice-krateo.platformEntry: this platform's entry in a list of the profile that holds one entry per platform, as JSON; {} without one. An
entry is for this platform when its namespace is the release namespace AND its name is the cluster name. Takes (list root theList itsPath).
The refusals are fixed texts: they name the list and no other platform.
*/}}
{{- define "selfservice-krateo.platformEntry" -}}
{{- $root := index . 0 -}}
{{- $entries := index . 1 | default list -}}
{{- $path := index . 2 -}}
{{- if not (kindIs "slice" $entries) -}}
{{-   fail (printf "%s must be a list" $path) -}}
{{- end -}}
{{- $cluster := include "selfservice-krateo.clusterName" $root -}}
{{- $own := list -}}
{{- range $e := $entries -}}
{{-   if and (kindIs "map" $e) (eq (toString $e.namespace) $root.Release.Namespace) (eq (toString $e.name) $cluster) -}}
{{-     $own = append $own $e -}}
{{-   end -}}
{{- end -}}
{{- if gt (len $own) 1 -}}
{{-   fail (printf "%s has more than one entry for this platform" $path) -}}
{{- end -}}
{{- if $own -}}{{- first $own | toJson -}}{{- else -}}{}{{- end -}}
{{- end -}}

{{/*
selfservice-krateo.rolloutPlace: childKrateo.blueprintRollout.platforms (the profile only, never the CR) says in which namespace INSIDE one
platform the blueprints of the rollout are registered. An entry is for this platform as in ownInstaller. The list itself is taken out of the
values. Without an entry the key _rolloutDefinitionNamespace is absent and the blueprints stay beside the platform's own parts, as always.
*/}}
{{- define "selfservice-krateo.rolloutPlace" -}}
{{- $v := .Values -}}
{{- $ro := $v.childKrateo.blueprintRollout | default dict -}}
{{- $own := include "selfservice-krateo.platformEntry" (list $ $ro.platforms "childKrateo.blueprintRollout.platforms") | fromJson -}}
{{- $_ := unset $ro "platforms" -}}
{{- if $own -}}
{{-   $place := $own.definitionNamespace | default "" | toString -}}
{{-   if not (has $place (list "krateo-system" "krateo-catalog")) -}}
{{-     fail "childKrateo.blueprintRollout.platforms: the entry for this platform needs a definitionNamespace, krateo-system or krateo-catalog" -}}
{{-   end -}}
{{-   $_ := set $v "_rolloutDefinitionNamespace" $place -}}
{{- end -}}
{{- end -}}

{{/*
selfservice-krateo.rolloutDefinitionNamespace: the namespace inside this platform that holds the CompositionDefinitions of the rollout's
blueprints. The one place that says it: whoever needs it calls this and does not work it out from another setting.
*/}}
{{- define "selfservice-krateo.rolloutDefinitionNamespace" -}}
{{- include "selfservice-krateo.applyProfile" . -}}
{{- .Values._rolloutDefinitionNamespace | default .Values.childKrateo.namespace -}}
{{- end -}}

{{/*
selfservice-krateo.rolloutStaysInPlace: a blueprint the platform already has from the rollout does not change its namespace. The inner
installer keeps the CompositionDefinition of such an entry when the entry goes (helm.sh/resource-policy: keep), so another namespace would
leave the old one behind and put a second one beside it. Compares what this render would write with what the platform's live Vcluster says,
by blueprint name; what cannot be read is refused, never guessed (an unanswered list by noDowngrade, which makes the same read first).
Takes (list root installerValues).
*/}}
{{- define "selfservice-krateo.rolloutStaysInPlace" -}}
{{- $root := index . 0 -}}
{{- $values := index . 1 -}}
{{- $ck := $root.Values.childKrateo -}}
{{- if or $root.Release.IsUpgrade ($root.Capabilities.APIVersions.Has "composition.krateo.io/v0-37-9/Vcluster") -}}
{{-   $cluster := include "selfservice-krateo.clusterName" $root -}}
{{-   $live := dict -}}
{{-   $there := false -}}
{{-   range $vc := ((lookup "composition.krateo.io/v0-37-9" "Vcluster" $root.Release.Namespace "").items | default list) -}}
{{-     if eq $vc.metadata.name $cluster -}}
{{-       $there = true -}}
{{-       range $h := (dig "spec" "experimental" "deploy" "vcluster" "helm" (list) $vc) -}}
{{-         if eq (dig "release" "name" "" $h) $ck.releaseName -}}{{- $live = $h -}}{{- end -}}
{{-       end -}}
{{-     end -}}
{{-   end -}}
{{-   if and $there (($ck.blueprintRollout | default dict).enabled) (not $live.values) -}}
{{-     fail "what this platform was given last cannot be read, so it cannot be told whether its blueprints would change their namespace; it stops here" -}}
{{-   end -}}
{{-   $was := dict -}}
{{-   range $c := (dig "components" (list) ($live.values | default "" | include "selfservice-krateo.parsed" | fromYaml)) -}}
{{-     if and $c.registerOnly (eq (toString $c.tier) "catalog") -}}{{- $_ := set $was (toString $c.name) ($c.namespace | default $ck.namespace | toString) -}}{{- end -}}
{{-   end -}}
{{-   if $was -}}
{{-     range $c := (dig "components" (list) ($values | include "selfservice-krateo.parsed" | fromYaml)) -}}
{{-       $n := toString $c.name -}}
{{-       if and $c.registerOnly (hasKey $was $n) (ne (get $was $n) ($c.namespace | default $ck.namespace | toString)) -}}
{{- /* Fixed texts, one for each place, so that the sentence can say what to put back and prints no value. */}}
{{-         if eq (get $was $n) "krateo-catalog" -}}
{{-           fail "the platform's blueprints are registered in krateo-catalog and this would register them a second time elsewhere; it stops here. Put this platform's entry in childKrateo.blueprintRollout.platforms back, with definitionNamespace krateo-catalog." -}}
{{-         end -}}
{{-         fail "the platform's blueprints are registered beside its own parts and this would register them a second time in another namespace; it stops here. Take this platform's entry out of childKrateo.blueprintRollout.platforms." -}}
{{-       end -}}
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- end -}}

{{/*
The first inner installer that accepts the request list's settings (zendesk-kog restDefinitions.list; list, organizationId and
listReaderGroups of an organisation) and pins both charts at 0.6.0 or later. The one place that says it. Empty: there is none yet, and
childKrateo.serviceDesk.list stops the render. hack/check-service-desk-list.sh runs the list's tests with a version filled in.
*/}}
{{- define "selfservice-krateo.deskListMinInstaller" -}}{{- "" -}}{{- end -}}

{{/* An exact semantic version: no range, no "v", no leading zero. */}}
{{- define "selfservice-krateo.exactVersion" -}}
^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$
{{- end -}}

{{/*
selfservice-krateo.noDowngrade: the inner installer and the held parts never go back by accident. Compares what this render would write
with what the platform's live Vcluster says, and stops when a version would go down, unless the platform's entry names the running
installer version in allowDowngradeFrom. Takes (list root installerValues). A hold that is removed goes to the installer's own pin, which
this chart cannot know: that case is for the check run before a profile change.
The read is made at every render that can make it, so that the controller is given the right to it.
*/}}
{{- define "selfservice-krateo.noDowngrade" -}}
{{- $root := index . 0 -}}
{{- $values := index . 1 -}}
{{- $ck := $root.Values.childKrateo -}}
{{- if or $root.Release.IsUpgrade ($root.Capabilities.APIVersions.Has "composition.krateo.io/v0-37-9/Vcluster") -}}
{{-   $list := lookup "composition.krateo.io/v0-37-9" "Vcluster" $root.Release.Namespace "" -}}
{{-   if and $root.Release.IsUpgrade (not $list) -}}
{{-     fail "the list of this platform's Vclusters was not answered, so it cannot be told whether a version would go back" -}}
{{-   end -}}
{{-   $cluster := include "selfservice-krateo.clusterName" $root -}}
{{-   $live := dict -}}
{{-   range $vc := ($list.items | default list) -}}
{{-     if eq $vc.metadata.name $cluster -}}
{{-       range $h := (dig "spec" "experimental" "deploy" "vcluster" "helm" (list) $vc) -}}
{{-         if eq (dig "release" "name" "" $h) $ck.releaseName -}}{{- $live = $h -}}{{- end -}}
{{-       end -}}
{{-     end -}}
{{-   end -}}
{{-   $exact := include "selfservice-krateo.exactVersion" $root -}}
{{-   $running := dig "chart" "version" "" $live | toString -}}
{{-   if regexMatch $exact $running -}}
{{-     $allowed := eq (dig "allowDowngradeFrom" "" ($root.Values._ownInstaller | default dict) | toString) $running -}}
{{-     if not $allowed -}}
{{-       if lt ((semver (toString $ck.installer.version)).Compare (semver $running)) 0 -}}
{{-         fail "this would take the platform's installer back to an older version; it stops here. An entry in childKrateo.installer.platforms for this platform must name the running version in allowDowngradeFrom." -}}
{{-       end -}}
{{-       $held := dict -}}
{{-       range $c := (dig "components" (list) ($live.values | default "" | include "selfservice-krateo.parsed" | fromYaml)) -}}
{{-         if and (hasKey $c "version") (hasKey ($ck.installer.componentVersions | default dict) (toString $c.name)) -}}
{{-           $_ := set $held (toString $c.name) (toString $c.version) -}}
{{-         end -}}
{{-       end -}}
{{-       range $name, $was := $held -}}
{{-         $will := get $ck.installer.componentVersions $name | toString -}}
{{-         if and (regexMatch $exact $was) (lt ((semver $will).Compare (semver $was)) 0) -}}
{{-           fail "this would take a held part of the platform back to an older version; it stops here. An entry in childKrateo.installer.platforms for this platform must name the running installer version in allowDowngradeFrom." -}}
{{-         end -}}
{{-       end -}}
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- end -}}
