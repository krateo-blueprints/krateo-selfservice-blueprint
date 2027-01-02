{{/*
Expand the name of the chart.
*/}}
{{- define "selfservice-krateo.name" -}}
{{- include "selfservice-krateo.applyProfile" . -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Fully qualified app name, capped at 63 chars.
*/}}
{{- define "selfservice-krateo.fullname" -}}
{{- include "selfservice-krateo.applyProfile" . -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Common labels.
*/}}
{{- define "selfservice-krateo.labels" -}}
app.kubernetes.io/name: {{ include "selfservice-krateo.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end -}}

{{/*
Name of the Vcluster CR (and therefore the vcluster instance + its namespace).
Derived from instanceName (falls back to the release name).
Must be a DNS-1123 label.
*/}}
{{- define "selfservice-krateo.clusterName" -}}
{{- $n := default .Release.Name .Values.instanceName -}}
{{- $n | lower | trunc 40 | trimSuffix "-" -}}
{{- end -}}

{{/*
The platform anchor. A platform is recognised ONLY by admin-owned ConfigMaps in the fixed
namespace krateo-system: selfservice-platform (platform settings) or tenant-onboarding (managed
onboarding). Tenants can create neither there.

It must never be found through a value of this chart. Tenants hold update/patch on this CR, and
every admin-owned input (the platform settings, the plan sources, the registry-pull Secret the
child copies) is addressed by namespace: a CR-supplied namespace would let a tenant point the
chart at a namespace with none of them, drop the whole admin overlay (tenant isolation
included), and have the chart read and copy any Secret its controller can read into the child.
So on a platform the broker namespace IS krateo-system, and parentBrokerNamespace in the CR is
read only by a standalone install, which has no platform to protect.
*/}}
{{- define "selfservice-krateo.onPlatform" -}}
{{- if or (lookup "v1" "ConfigMap" "krateo-system" "selfservice-platform") (lookup "v1" "ConfigMap" "krateo-system" "tenant-onboarding") -}}true{{- end -}}
{{- end -}}

{{/*
One key of the platform's ConfigMap: (list <root> <the ConfigMap's data> <key>). The key must be declared
in files/platform-keys.yaml (a name, or a pattern's prefix), or the render fails: the chart cannot read a
key that file does not list. Empty when the ConfigMap has no such key.
*/}}
{{- define "selfservice-krateo.platformKey" -}}
{{- $root := index . 0 -}}
{{- $key := index . 2 -}}
{{- $decl := $root.Files.Get "files/platform-keys.yaml" | include "selfservice-krateo.parsed" | fromYaml -}}
{{- $declared := hasKey ($decl.keys | default dict) $key -}}
{{- range ($decl.patterns | default list) -}}
{{-   if hasPrefix .prefix $key -}}{{- $declared = true -}}{{- end -}}
{{- end -}}
{{- if not $declared -}}
{{-   fail "a selfservice-platform key is read by the chart but not declared in files/platform-keys.yaml: add it there" -}}
{{- end -}}
{{- index (index . 1 | default dict) $key | default "" | toString -}}
{{- end -}}

{{/*
The Strict-Transport-Security lifetime, in seconds, that the platform key edge-hsts-max-age of the ConfigMap selfservice-platform asks for
(templates/ingress.yaml): empty when the key is absent or empty, else a whole number of seconds from 0 (off) to 31536000 (a year); anything
else stops the render. The default (86400, one day) and what an empty answer means are decided where the value is used.
*/}}
{{- define "selfservice-krateo.edgeHstsMaxAge" -}}
{{- $p := dict -}}
{{- with (lookup "v1" "ConfigMap" (include "selfservice-krateo.brokerNamespace" .) "selfservice-platform") -}}
{{-   $p = .data | default dict -}}
{{- end -}}
{{- $v := include "selfservice-krateo.platformKey" (list . $p "edge-hsts-max-age") | trim -}}
{{- if not $v -}}
{{- else if not (regexMatch "^[0-9]{1,8}$" $v) -}}
{{-   fail "selfservice-platform key edge-hsts-max-age must be a whole number of seconds from 0 (off) to 31536000" -}}
{{- else if gt ($v | int) 31536000 -}}
{{-   fail "selfservice-platform key edge-hsts-max-age must be at most 31536000 seconds (one year)" -}}
{{- else -}}{{ $v | int }}{{- end -}}
{{- end -}}

{{/*
Two infrastructure-dependent settings of child-sso-federation, platform-wide and required with no default. Neither can be guessed:
whether the OpenStack operator auth bridges can reach the OpenStack internal endpoints, and the tunnel MTU of the nodes the OpenStack
runs on, depend on the platform's infrastructure. Tenants must not set them, so they are keys of the platform's ConfigMap
krateo-system/selfservice-platform, or the one in the broker namespace of a standalone install (read through selfservice-krateo.platformKey, declared in files/platform-keys.yaml), never of the CR:
  osInterface   key os-interface: public, internal or admin, the OS_INTERFACE of every OpenStack operator auth bridge
  underlayMTU   key underlay-mtu: an integer from 1280 to 9216
Both are called only where SSO federation is active; a missing or invalid value fails the render with the ConfigMap, the key and an
example. The value that keeps the behaviour of earlier versions is os-interface: internal and underlay-mtu: "1460".
*/}}
{{- define "selfservice-krateo.osInterface" -}}
{{- $p := dict -}}
{{- $ns := include "selfservice-krateo.brokerNamespace" . -}}
{{- with (lookup "v1" "ConfigMap" $ns "selfservice-platform") -}}
{{-   $p = .data | default dict -}}
{{- end -}}
{{- $v := include "selfservice-krateo.platformKey" (list $ $p "os-interface") | trim -}}
{{- /* The image render (render-values.yaml, no cluster) has no ConfigMap to read; the value changes no image. */ -}}
{{- if and (not $v) (eq (.Values.renderPreview | default false) true) -}}{{- $v = "internal" -}}{{- end -}}
{{- if not (has $v (list "public" "internal" "admin")) -}}
{{-   fail "SSO federation is on, so the ConfigMap selfservice-platform (in krateo-system on a platform) must carry the key os-interface: the OpenStack catalog interface the operator auth bridges use, one of public, internal or admin (internal only where the OpenStack internal endpoints are reachable from the child). To keep the behaviour of earlier versions set os-interface: internal" -}}
{{- end -}}
{{- $v -}}
{{- end -}}
{{- define "selfservice-krateo.underlayMTU" -}}
{{- $p := dict -}}
{{- $ns := include "selfservice-krateo.brokerNamespace" . -}}
{{- with (lookup "v1" "ConfigMap" $ns "selfservice-platform") -}}
{{-   $p = .data | default dict -}}
{{- end -}}
{{- $v := include "selfservice-krateo.platformKey" (list $ $p "underlay-mtu") | trim -}}
{{- /* The image render (render-values.yaml, no cluster) has no ConfigMap to read; the value changes no image. */ -}}
{{- if and (not $v) (eq (.Values.renderPreview | default false) true) -}}{{- $v = "1460" -}}{{- end -}}
{{- if or (not (regexMatch "^[0-9]{4}$" $v)) (lt ($v | int) 1280) (gt ($v | int) 9216) -}}
{{-   fail "SSO federation is on, so the ConfigMap selfservice-platform (in krateo-system on a platform) must carry the key underlay-mtu: the tunnel NIC MTU of the nodes the OpenStack runs on, an integer from 1280 to 9216 (for example \"1460\" or \"1500\"). To keep the behaviour of earlier versions set underlay-mtu: \"1460\"" -}}
{{- end -}}
{{- $v -}}
{{- end -}}

{{/*
The PostgreSQL image of every CloudNativePG cluster the platform's own services create in a child: ONE platform key, postgres-image of
krateo-system/selfservice-platform (read through selfservice-krateo.platformKey, declared in files/platform-keys.yaml), shape
name:tag@sha256:<64 hex>. The federation chart (0.5.0 and later) requires it as keycloakDatabase.imageName and writes it to the Keycloak
database cluster; with no default there is no image to pick by accident. Called only where the federation release has its own Keycloak
(own sign-in) and its chart takes the key. An existing database keeps its data only if this image is the one it runs or a newer patch of the
same major version: a render cannot prove that, the handover Job checks it against the running cluster (files/keycloak-handover.sh).
*/}}
{{- define "selfservice-krateo.postgresImage" -}}
{{- $p := dict -}}
{{- $ns := include "selfservice-krateo.brokerNamespace" . -}}
{{- with (lookup "v1" "ConfigMap" $ns "selfservice-platform") -}}
{{-   $p = .data | default dict -}}
{{- end -}}
{{- $v := include "selfservice-krateo.platformKey" (list $ $p "postgres-image") | trim -}}
{{- /* The image render (render-values.yaml, no cluster) has no ConfigMap to read; the value changes no image the chart pulls. */ -}}
{{- if and (not $v) (eq (.Values.renderPreview | default false) true) -}}{{- $v = (.Files.Get "files/postgres-image.preview") | trim -}}{{- end -}}
{{- if not (regexMatch "^[a-z0-9][a-z0-9._-]*(:[0-9]+)?(/[a-z0-9._-]+)+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}$" $v) -}}
{{-   fail "The child's sign-in has its own Keycloak and the federation chart is 0.5.0 or later, so the ConfigMap selfservice-platform (in krateo-system on a platform) must carry the key postgres-image: the PostgreSQL image of the Keycloak database, with a tag and a digest, name:tag@sha256:<64 hex digits>. For a platform that already runs this database set the image it runs now, or a newer patch of the same major version; never another major version. Example: postgres-image: ghcr.io/cloudnative-pg/postgresql:17.12-system-bookworm@sha256:<digest>" -}}
{{- end -}}
{{- $v -}}
{{- end -}}

{{/*
The tenant edge's names, in ONE place: ingress.yaml renders the Gateway and the portal route from them, vcluster.yaml pins the
child frontend's URLs on the host, and the voice feature (childKrateo.voiceUi) attaches its route to the same Gateway on the
same host. Both read childKrateo.ingress.domain, so call them after applyPlatform.
  portalHost    <instanceName>.<ingress.domain>, the portal's host (every other tenant host is <component>.<portalHost>)
  edgeGateway   <instanceName>-edge, the per-tenant Gateway in the tenant's host namespace
*/}}
{{- define "selfservice-krateo.portalHost" -}}
{{- printf "%s.%s" (required "instanceName is required for ingress.domain" .Values.instanceName) .Values.childKrateo.ingress.domain -}}
{{- end -}}
{{/* The port the tenant edge Gateway listens on (its listeners in ingress.yaml) and the edge-ingress NetworkPolicy admits. */}}
{{- define "selfservice-krateo.edgePort" -}}443{{- end -}}

{{- define "selfservice-krateo.edgeGateway" -}}
{{- printf "%s-edge" (required "instanceName is required when childKrateo.ingress.domain is set" .Values.instanceName) -}}
{{- end -}}

{{/*
The child's authn: the Service name (the pod label the tenant edge's alias selects on is the same) and its port, in the child's
own namespace. ingress.yaml routes authn.<portalHost> to it and the voice feature reads its JWKS from it.
*/}}
{{- define "selfservice-krateo.childAuthn" -}}
{{- dict "name" "authn" "port" 8082 | toJson -}}
{{- end -}}

{{- define "selfservice-krateo.brokerNamespace" -}}
{{- if include "selfservice-krateo.onPlatform" . -}}krateo-system{{- else -}}{{ (.Values.childKrateo.agents | default dict).parentBrokerNamespace | default "krateo-system" }}{{- end -}}
{{- end -}}

{{/*
Platform settings (selfservice-krateo.applyPlatform). Every template calls this first; it
mutates .Values in place and is idempotent, so file render order does not matter.

1. <broker namespace>/selfservice-platform (an admin-owned ConfigMap on the parent) holds
   the settings that belong to the platform, not to a tenant:
     ingress-domain, cluster-issuer, gateway-class  -> childKrateo.ingress.*
     llm-gateway-url                                 -> childKrateo.agents.llmGatewayUrl
     agents-enabled ("true"/"false")                 -> childKrateo.agents.enabled
     sso-federation ("true"/"false")                 -> childKrateo.ssoFederation.enabled
     registry-pull-secret, registry-pull-secret-key  -> childKrateo.agents.registryPull (see below)
     tenant-isolation (JSON object)                  -> merged over the tenantIsolation defaults
   With the ConfigMap in place a tenant request needs no platform knowledge and no secret:
   instanceName and childAdmin are enough (instanceName alone with parent SSO on).

   Per-deployment settings (ingress.domain/clusterIssuer/gatewayClassName, agents.llmGatewayUrl/
   clientKey/parentBrokerNamespace/plan, agents.registryPull.secretName/
   secretNamespace/secretKey, tenantIsolation). Tenants hold update/patch on this CR, so ON A PLATFORM
   (selfservice-krateo.onPlatform) the CR never supplies them: each takes the platform key when
   present, else the chart default. The chart defaults are repeated here because a template
   cannot tell the chart's values.yaml apart from the CR's values (both arrive merged in
   .Values, and .Files does not serve values.yaml); tests/platform_class_b_defaults_test.yaml and
   tests/standalone_class_b_test.yaml pin them to values.yaml. A STANDALONE install (no
   platform) keeps taking them from the CR, a key present in a selfservice-platform ConfigMap
   in its broker namespace still winning. On a platform the Secret the child's pull token is
   copied from is therefore the platform's alone: name from registry-pull-secret (none => no
   copy), namespace the broker namespace, data key from registry-pull-secret-key (default
   token), since a CR value would let a tenant name any Secret in the cluster.

   Platform-wide fields (top level: vcluster, nameOverride, logShipper, etcdSnapshots; childKrateo: releaseName,
   namespace, installer, openstack, authBasic, operators, exposure, nodes, coreProvider, snowplow, gatedActions, ssoFederation chart/identityChart/keystoneImage, agents.registryPull
   repo/username, agents.kagentSettle.image, serviceDesk.platform) are not handled here: they are the spec of the
   ChildPlatformProfile `default`, merged into .Values by selfservice-krateo.applyProfile (_profile.tpl) before anything else, and
   they are not in values.schema.json, so a composition cannot carry them.
   childKrateo.telemetryGateway is platform-wide too (its `enabled` comes from the profile) and is handled below (platform key telemetry-gateway).

2. childKrateo.agents.clientKey, when empty and agents are enabled, is generated: 48 random
   characters, kept in the host-namespace Secret <cluster>-llm-client and reused from there
   on every later render (lookup), so the key is stable for the life of the tenant. It is
   generated only when nothing shows a key was ever issued (no Secret and no hash Secret in the
   broker namespace); a missing Secret with that evidence fails the render (see applyPlatform).
   _clientKeyManaged is set when the key was generated or found there (vcluster.yaml emits that Secret whenever
   agents are on, and syncs it into the child as selfservice-krateo.llmChildSecret). This is the FIRST key of an install only:
   every later key is made by External Secrets and adopted by selfservice-krateo.llmKeyRotation (docs/llm-key-rotation.md).
*/}}
{{/*
The tenant's name as parent SSO forms it into its group and client: <owner>.<instance>, the owner being the host namespace without
its tenant- prefix. "." joins them because neither may contain one. Used by the agents-tenants list.
*/}}
{{- define "selfservice-krateo.tenantName" -}}
{{- printf "%s.%s" (trimPrefix "tenant-" .Release.Namespace) .Values.instanceName -}}
{{- end -}}

{{/*
A platform key that lists tenants, as a JSON list of <owner>.<instance> (the name selfservice-krateo.tenantName forms), the one parser
for every such key (agents-tenants, openstack-sso-tenants). Called as (list $ $p "<key>"); returns the JSON object {"set": bool, "tenants": [...]}
(fromJson it). "set" is whether the key is PRESENT in the platform ConfigMap, a blank value included: an absent key and a present empty one are
different results, and each caller decides what they mean (agents-tenants: absent changes nothing, present and empty = nobody; openstack-sso-tenants:
either way no tenant). An entry
must be two DNS labels (a-z, 0-9, -) joined by one dot, the owner of at most 56 characters and the instance of at most 40; an empty
entry or a stray comma is refused. An entry that matches no tenant is not an error: the lists are written ahead of the tenants.
*/}}
{{- define "selfservice-krateo.tenantList" -}}
{{- $key := index . 2 -}}
{{- $withUid := and (gt (len .) 3) (eq (index . 3) "withUid") -}}
{{- $raw := include "selfservice-krateo.platformKey" (list (index . 0) (index . 1) $key) | trim -}}
{{- $set := hasKey (index . 1) $key -}}
{{- $out := list -}}
{{- $entries := list -}}
{{- $n := 0 -}}
{{- if $raw -}}
{{-   range $e := splitList "," $raw -}}
{{-     $n = add1 $n -}}
{{-     $e = trim $e -}}
{{-     $uid := "" -}}
{{-     if and $withUid (contains "/" $e) -}}
{{-       $bound := splitList "/" $e -}}
{{-       if or (ne (len $bound) 2) (not (regexMatch "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$" (index $bound 1))) -}}
{{-         fail (printf "entry %d of %s in krateo-system/selfservice-platform is not <owner>.<instance> or <owner>.<instance>/<namespace uid> (after the slash goes the UID of the customer's namespace, lower-case hex, 8-4-4-4-12)" (int $n) $key) -}}
{{-       end -}}
{{-       $e = index $bound 0 -}}
{{-       $uid = index $bound 1 -}}
{{-     end -}}
{{-     $parts := splitList "." $e -}}
{{-     if or (ne (len $parts) 2) (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" (index $parts 0))) (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" (index $parts 1))) (gt (len (index $parts 0)) 56) (gt (len (index $parts 1)) 40) -}}
{{-       fail (printf "krateo-system/selfservice-platform %s: an entry must be <owner>.<instance>: two DNS labels (a-z, 0-9, -) joined by one dot, the owner of at most 56 characters and the instance of at most 40; empty entries and stray commas are refused" $key) -}}
{{-     end -}}
{{-     $out = append $out $e -}}
{{-     $entries = append $entries (dict "name" $e "uid" $uid) -}}
{{-   end -}}
{{- end -}}
{{- dict "set" $set "tenants" $out "entries" $entries | toJson -}}
{{- end -}}

{{/*
The child-side name of the tenant's raw LLM client key Secret (data key apiKey), synced from the host Secret
<cluster>-llm-client. Fixed on purpose: agents.keySecretName is ignored (deprecated). Every name the key ever had as
an init-manifest object (the default llm-gateway-key, or a CR's own choice) is deleted by vcluster once the object
leaves the manifests, so a synced Secret of any of those names would race that delete. Do not reuse such a name.
*/}}
{{- define "selfservice-krateo.llmChildSecret" -}}llm-client-credential{{- end -}}

{{- define "selfservice-krateo.applyPlatform" -}}
{{- $v := .Values -}}
{{- if not (hasKey $v "_platformApplied") -}}
{{-   include "selfservice-krateo.applyProfile" . -}}
{{-   $ck := $v.childKrateo -}}
{{-   $agents := $ck.agents -}}
{{-   $onPlatform := include "selfservice-krateo.onPlatform" . -}}
{{-   $brokerNs := include "selfservice-krateo.brokerNamespace" . -}}
{{-   $_ := set $agents "parentBrokerNamespace" $brokerNs -}}
{{-   $p := dict -}}
{{-   with (lookup "v1" "ConfigMap" $brokerNs "selfservice-platform") -}}
{{-     $p = .data | default dict -}}
{{-   end -}}
{{-   if $onPlatform -}}
{{/*    Per-deployment settings: platform key, else chart default (values.yaml), never the CR. */}}
{{-     $_ := set $ck.ingress "domain" (include "selfservice-krateo.platformKey" (list $ $p "ingress-domain") | default "") -}}
{{-     $_ := set $ck.ingress "clusterIssuer" (include "selfservice-krateo.platformKey" (list $ $p "cluster-issuer") | default "") -}}
{{-     $_ := set $ck.ingress "gatewayClassName" (include "selfservice-krateo.platformKey" (list $ $p "gateway-class") | default "agentgateway") -}}
{{-     $_ := set $agents "llmGatewayUrl" (include "selfservice-krateo.platformKey" (list $ $p "llm-gateway-url") | default "") -}}
{{-     $_ := set $agents "clientKey" "" -}}
{{-     $_ := set $agents "plan" "trial" -}}
{{-     $_ := set $agents.registryPull "secretName" (include "selfservice-krateo.platformKey" (list $ $p "registry-pull-secret") | default "") -}}
{{-     $_ := set $agents.registryPull "secretNamespace" $brokerNs -}}
{{-     $_ := set $agents.registryPull "secretKey" (include "selfservice-krateo.platformKey" (list $ $p "registry-pull-secret-key") | default "token") -}}
{{-   else -}}
{{-     with (include "selfservice-krateo.platformKey" (list $ $p "ingress-domain")) }}{{ $_ := set $ck.ingress "domain" . }}{{ end -}}
{{-     with (include "selfservice-krateo.platformKey" (list $ $p "cluster-issuer")) }}{{ $_ := set $ck.ingress "clusterIssuer" . }}{{ end -}}
{{-     with (include "selfservice-krateo.platformKey" (list $ $p "gateway-class")) }}{{ $_ := set $ck.ingress "gatewayClassName" . }}{{ end -}}
{{-     with (include "selfservice-krateo.platformKey" (list $ $p "llm-gateway-url")) }}{{ $_ := set $agents "llmGatewayUrl" . }}{{ end -}}
{{-     with (include "selfservice-krateo.platformKey" (list $ $p "registry-pull-secret")) }}{{ $_ := set $agents.registryPull "secretName" . }}{{ end -}}
{{-   end -}}
{{-   with (include "selfservice-krateo.platformKey" (list $ $p "agents-enabled")) }}{{ $_ := set $agents "enabled" (eq . "true") }}{{ end -}}
{{/*  agents-tenants (platform key, optional): the tenants that may have the assistant, as <owner>.<instance> (the name parent SSO builds
      its group and client from, selfservice-krateo.tenantName). Key absent: nothing changes. Key present, even empty: nobody. Set: a tenant that is not listed has
      the assistant off, and so has everything that follows it (the key, the budget alert, the fleet and the gateway features, the
      agent host, the voice UI), because those all read agents.enabled, specialistAgents and voiceUi.enabled, which are set here. */}}
{{-   $atInfo := include "selfservice-krateo.tenantList" (list $ $p "agents-tenants") | fromJson -}}
{{-   $atOut := and $atInfo.set (not (has (include "selfservice-krateo.tenantName" .) $atInfo.tenants)) -}}
{{-   if $atOut -}}
{{-     $_ := set $agents "enabled" false -}}
{{-     $_ := set $ck.features "specialistAgents" false -}}
{{-     if $ck.voiceUi -}}{{- $_ := set $ck.voiceUi "enabled" false -}}{{- end -}}
{{-   end -}}
{{/*  Why the assistant is on or off for THIS tenant, shown on the portal route for the composition's status (no tenant name in it):
      the platform's own switch first, then the list, else the tenant's own settings. */}}
{{-   $why := "" -}}
{{-   if not $agents.enabled -}}
{{-     if eq (include "selfservice-krateo.platformKey" (list $ $p "agents-enabled")) "false" -}}
{{-       $why = "switched off for the platform (agents-enabled)" -}}
{{-     else if $atOut -}}
{{-       $why = "this tenant isn't on the platform's list (agents-tenants)" -}}
{{-     else -}}
{{-       $why = "switched off in the tenant's own settings" -}}
{{-     end -}}
{{-   end -}}
{{-   $_ := set $agents "_offReason" $why -}}
{{-   with (include "selfservice-krateo.platformKey" (list $ $p "sso-federation")) }}{{ $_ := set $ck.ssoFederation "enabled" (eq . "true") }}{{ end -}}
{{/*  Telemetry gateway: platform-owned. The platform key telemetry-gateway ("true"/"false") wins. On a
      platform the CR never supplies it (the schema also refuses a CR that sets it): absent key => off.
      A standalone install without the key keeps the chart value (default false). */}}
{{-   $tgKey := include "selfservice-krateo.platformKey" (list $ $p "telemetry-gateway") -}}
{{-   if not (has $tgKey (list "" "true" "false")) -}}
{{-     fail "selfservice-platform key telemetry-gateway must be \"true\" or \"false\"" -}}
{{-   end -}}
{{-   $tg := $ck.telemetryGateway | default dict -}}
{{-   if $onPlatform -}}
{{-     $_ := set $tg "enabled" (eq $tgKey "true") -}}
{{-   else if $tgKey -}}
{{-     $_ := set $tg "enabled" (eq $tgKey "true") -}}
{{-   end -}}
{{/*  The host DNS the child's CoreDNS forwards the gateway's name to: an explicit platform key, required
      when the flag is on, never looked up (blueprint lookups stay anchored in krateo-system). */}}
{{-   $tgIP := include "selfservice-krateo.platformKey" (list $ $p "telemetry-gateway-dns-ip") | trim -}}
{{-   if $tg.enabled -}}
{{-     if not (regexMatch "^((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\\.){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])$" $tgIP) -}}
{{-       fail "the telemetry gateway is on, so krateo-system/selfservice-platform must carry telemetry-gateway-dns-ip: the IPv4 address of the host cluster's DNS service (kubectl get svc -n kube-system kube-dns -o jsonpath='{.spec.clusterIP}')" -}}
{{-     end -}}
{{-   end -}}
{{-   $_ := set $tg "dnsIP" $tgIP -}}
{{-   $_ := set $ck "telemetryGateway" $tg -}}
{{/*  tenantIsolation is per-deployment too. On a platform it is the platform's tenant-isolation
      JSON merged over the CHART DEFAULTS, never over the CR: merged over the CR, any key the
      JSON does not name (enabled, allowedNamespaces, ...) would stay the tenant's. A standalone
      install keeps the CR, a tenant-isolation key in its broker namespace still merged over it. */}}
{{-   if $onPlatform -}}
{{-     $ti := include "selfservice-krateo.tenantIsolationDefaults" . | include "selfservice-krateo.parsed" | fromYaml -}}
{{-     with (include "selfservice-krateo.platformKey" (list $ $p "tenant-isolation")) }}{{ $ti = mergeOverwrite $ti (fromJson .) }}{{ end -}}
{{-     $_ := set $v "tenantIsolation" $ti -}}
{{-   else -}}
{{-     with (include "selfservice-krateo.platformKey" (list $ $p "tenant-isolation")) }}{{ $_ := mergeOverwrite $v.tenantIsolation (fromJson .) }}{{ end -}}
{{-   end -}}
{{-   if and $agents.enabled (not $agents.clientKey) -}}
{{-     $name := printf "%s-llm-client" (include "selfservice-krateo.clusterName" .) -}}
{{-     $key := "" -}}
{{-     with (lookup "v1" "Secret" .Release.Namespace $name) -}}
{{-       $key = (index (.data | default dict) "apiKey") | default "" | b64dec -}}
{{-     end -}}
{{/*    A render never replaces a key that exists. The key lives in the host Secret <cluster>-llm-client, which vcluster syncs into
        the child (the child's copy is deleted with it, so the host Secret is the ONLY raw copy), and it is no longer part of the
        vcluster config: a new key no longer restarts the control plane. Failing closed is kept all the same: a lookup that misses
        transiently would otherwise replace a live key (the hash on the parent and the child's synced copy would both change, the
        tenant's issued key with them), and the one that was lost cannot be derived again. A missing Secret is told apart by two
        independent facts, neither of which is helm's release phase:
          - EVIDENCE a key was issued before: on an UPGRADE, the parent's hash Secret <cluster>-llm-client-key (rendered
            by this same release, in the broker namespace) exists. Then the missing <cluster>-llm-client is an anomaly:
            FAIL CLOSED. An install never fails on it: no child holds a key yet, so generating cannot desynchronise one
            (this also lets a failed first install be retried).
          - SENTINEL that lookup works at all: the composition's own namespace is readable. On an upgrade it always
            exists, so if it is not seen the lookups are not answering: FAIL CLOSED, whatever else they said.
        Neither: agents are being enabled for the first time (an install, or an upgrade of a composition that never
        had agents), and the key is generated ONCE. Every later render finds the Secret and reuses it. */}}
{{-     if not $key -}}
{{-       if and .Release.IsUpgrade (or (lookup "v1" "Secret" $brokerNs (printf "%s-llm-client-key" (include "selfservice-krateo.clusterName" .))) (lookup "v1" "Secret" $brokerNs (printf "%s-llm-client-key-b" (include "selfservice-krateo.clusterName" .)))) -}}
{{-         fail "refusing to generate a new LLM client key: the LLM client Secret of this release in its namespace (key apiKey) is missing, but this composition was issued a key before (the gateway's hash Secret of this composition exists). A new key would replace the live one. If the lookup failed transiently, the next resync renders again. If the Secret was deleted, the key is lost: it was the only raw copy (the child's Secret is synced from it and is removed with it, and the parent holds only a hash), so the way forward is a rotation, which interrupts the tenant's agents until the child holds the new key" -}}
{{-       end -}}
{{-       if and .Release.IsUpgrade (not (lookup "v1" "Namespace" "" .Release.Namespace)) -}}
{{-         fail "refusing to generate a new LLM client key: this is an upgrade and the namespace of this release cannot be read, so lookups are not answering and a missing LLM client Secret proves nothing. The next resync renders again." -}}
{{-       end -}}
{{-     end -}}
{{-     $_ := set $agents "clientKey" ($key | default (randAlphaNum 48)) -}}
{{-     $_ := set $agents "_clientKeyManaged" true -}}
{{-   end -}}
{{/*  Key rotation (docs/llm-key-rotation.md): which parent hash Secrets are accepted and which raw key the child's host Secret holds.
      The two durations are platform-owned (a tenant edits its CR): on a platform the keys llm-key-refresh-interval and
      llm-key-grace-window of selfservice-platform, else the chart defaults; a standalone install may set childKrateo.agents.keyRotation. */}}
{{-   $kr := $agents.keyRotation | default dict -}}
{{-   $refresh := include "selfservice-krateo.platformKey" (list $ $p "llm-key-refresh-interval") -}}
{{-   $grace := include "selfservice-krateo.platformKey" (list $ $p "llm-key-grace-window") -}}
{{-   if not $onPlatform -}}
{{-     $refresh = $refresh | default ($kr.refreshInterval | default "") -}}
{{-     $grace = $grace | default ($kr.graceWindow | default "") -}}
{{-   end -}}
{{-   $_ := set $agents "_rotationRefresh" ($refresh | default "720h") -}}
{{-   $_ := set $agents "_rotationGrace" ($grace | default "24h") -}}
{{-   if and $agents.enabled $agents._clientKeyManaged -}}
{{-     include "selfservice-krateo.llmKeyRotation" . -}}
{{-   end -}}
{{-   $_ := set $v "_platformApplied" true -}}
{{- end -}}
{{- end -}}

{{/*
Chart defaults of tenantIsolation, for the platform branch of applyPlatform. A template cannot
read the chart's values.yaml apart from the CR's values (both arrive merged in .Values), so this
REPEATS chart/values.yaml tenantIsolation: change both. tests/standalone_tenant_isolation_test.yaml
pins values.yaml and tests/platform_tenant_isolation_test.yaml pins this copy to the same values.
*/}}
{{- define "selfservice-krateo.tenantIsolationDefaults" -}}
enabled: true
allowedNamespaces:
  - krateo-system
podCIDRs: []
serviceCIDRs: []
nodeCIDRs: []
apiServerCIDRs: []
apiServerPorts: []
apiServerEgress: address
dnsCIDRs: []
nodeResolverCIDRs: []
internetEgressTCPPorts:
  - 443
parentGateway:
  namespace: krateo-system
  name:
    - krateo-gateway
    - krateo-agent-gateway
    - krateo-agent-gateway-platform
edgeControlPlane:
  namespace: krateo-system
  podLabels:
    app.kubernetes.io/name: agentgateway
  port: 9978
tenantPolicy:
  tenantNamespaceLabel:
    key: krateo.io/tenant
    value: "true"
  platformNamespaces:
    - krateo-system
    - kube-system
    - kyverno
    - cert-manager
  telemetryCollector:
    namespace: krateo-system
    podLabels:
      app.kubernetes.io/name: opentelemetry-collector
      component: standalone-collector
    ports: [4317, 4318]
  privateCIDRs: [10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 100.64.0.0/10]
  allowedCIDRs: []
  modelGateway:
    enabled: false
    names: [krateo-agent-gateway]
    port: 443
{{- end -}}

{{/*
The tenant's LLM credit plan, from what the tenant cannot edit. Tenants hold update/patch on
this CR (composition.krateo.io), so its childKrateo.agents.plan would let them grant
themselves a bigger plan. In order:
  - the namespace annotation llm.krateo.io/plan (a namespace an admin made by hand);
  - <broker namespace>/tenant-plans[<namespace>] (per-tenant overrides, admin-written);
  - <broker namespace>/tenant-onboarding default-llm-plan (deploy-time config).
On a platform (selfservice-krateo.onPlatform) the CR is ignored outright and an empty result
means trial. Only a standalone install, with no platform around it, takes the CR's value, then
trial. Tenants cannot annotate their own namespace: a namespace is cluster-scoped and tenants
hold only a namespaced Role.
The plan is not read from an annotation onboarding stamps: a Kyverno-generated namespace has
its metadata rewritten on every synchronize.
Used by vcluster.yaml (the gateway key's plan, the trial card) and llm-budget-alert.yaml, so
the credit bucket and the budget alert can never disagree.
*/}}
{{- define "selfservice-krateo.plan" -}}
{{- $agents := .Values.childKrateo.agents | default dict -}}
{{- $brokerNs := include "selfservice-krateo.brokerNamespace" . -}}
{{- $nsAnn := dict -}}
{{- with (lookup "v1" "Namespace" "" .Release.Namespace) -}}
{{-   $nsAnn = .metadata.annotations | default dict -}}
{{- end -}}
{{- $tenantPlans := dict -}}
{{- with (lookup "v1" "ConfigMap" $brokerNs "tenant-plans") -}}
{{-   $tenantPlans = .data | default dict -}}
{{- end -}}
{{- $onboarding := lookup "v1" "ConfigMap" $brokerNs "tenant-onboarding" -}}
{{- $central := (index $nsAnn "llm.krateo.io/plan") | default (index $tenantPlans .Release.Namespace) | default (index (($onboarding | default dict).data | default dict) "default-llm-plan") -}}
{{- if include "selfservice-krateo.onPlatform" . -}}
{{-   $central | default "trial" -}}
{{- else -}}
{{-   $central | default $agents.plan | default "trial" -}}
{{- end -}}
{{- end -}}

{{/*
The name of the plan that is deliberately not metered. The trial-reaper meters only the trial and
standard plans (trial-reaper/files/llm-credit.py, evaluate: a plan with no allowance has no state
entry and is never reaped), so any other plan is unmetered by the reaper; this chart gives the one
plan named "unmetered" the matching rule: no LLM budget alert (llm-budget-alert.yaml).
*/}}
{{- define "selfservice-krateo.unmeteredPlan" -}}unmetered{{- end -}}

{{/*
The tenant's USD credit suspension, as a JSON object to merge into the gateway key's metadata:
{"suspended":"<reason>"} and, for a monthly limit, "suspended_until":"<RFC3339>"; "{}" otherwise.

Source of truth: <broker namespace>/llm-credit-state, written by the trial-reaper (credits.enabled),
one JSON entry per tenant namespace. Tenants cannot read or edit krateo-system.
FAIL OPEN HERE, on purpose: a missing ConfigMap, a missing or unparsable entry, or any state other
than "suspended" means active. This is safe only because the reaper fails CLOSED upstream: when it
cannot read the spend it keeps the entry it already wrote (a suspended tenant stays suspended) and
never suspends or restores anyone. Failing closed here would lock every tenant out whenever the
reaper is not installed.
The gateway refuses a key whose metadata carries `suspended`. The composition re-renders this
Secret on its resync (3 minutes by default), so a state change reaches the key within one resync.
*/}}
{{- define "selfservice-krateo.creditSuspension" -}}
{{- $brokerNs := include "selfservice-krateo.brokerNamespace" . -}}
{{- $out := dict -}}
{{- with (lookup "v1" "ConfigMap" $brokerNs "llm-credit-state") -}}
{{-   $raw := index (.data | default dict) $.Release.Namespace | default "" -}}
{{-   if $raw -}}
{{-     $e := fromJson $raw -}}
{{-     $reason := "" -}}
{{-     if kindIs "map" $e -}}{{- $reason = get $e "reason" | default "" | toString -}}{{- end -}}
{{/*    The gateway contract: suspended is exactly trial_exhausted or monthly_limit, absent when
        active (never empty); suspended_until (RFC 3339 UTC) only with monthly_limit. Any other
        value is treated as active rather than inventing a reason the gateway does not know. */}}
{{-     if and (kindIs "map" $e) (eq (get $e "state" | default "") "suspended") (has $reason (list "trial_exhausted" "monthly_limit")) -}}
{{-       $_ := set $out "suspended" $reason -}}
{{-       if and (eq $reason "monthly_limit") (get $e "suspendedUntil") -}}{{- $_ := set $out "suspended_until" (get $e "suspendedUntil" | toString) -}}{{- end -}}
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- toJson $out -}}
{{- end -}}

{{/*
The tenant's OWNER: the user, from the label krateo.io/tenant-user of the composition's namespace
(tenant-onboarding writes it), read with lookup at render time. Empty when the namespace has no such
label or the label is empty: the caller then renders no `owner` field, never an empty string.
The gateway key carries it as metadata.owner, beside metadata.tenant (the instance name); the usage
ledger (showback, source gateway, metric llm_cost_usd) records a tenant's LLM cost under it, and
trial-reaper reads spend by the same label, so the two always agree.
*/}}
{{- define "selfservice-krateo.owner" -}}
{{- with (lookup "v1" "Namespace" "" .Release.Namespace) -}}
{{-   index (.metadata.labels | default dict) "krateo.io/tenant-user" | default "" -}}
{{- end -}}
{{- end -}}

{{/* The metadata fragment for the key: {"owner":"<user>"}, or {} when there is no owner. */}}
{{- define "selfservice-krateo.keyOwner" -}}
{{- $o := include "selfservice-krateo.owner" . -}}
{{- if $o -}}{{- dict "owner" $o | toJson -}}{{- else -}}{}{{- end -}}
{{- end -}}

{{/*
For every object this chart writes OUTSIDE the customer's namespace: the metadata lines that make that namespace its owner, so the cluster's
garbage collector removes the object once the namespace is gone. A namespaced object may have a cluster-scoped owner. Neither `controller` nor
`blockOwnerDeletion: true`: setting it needs no right on the namespace. The uid makes it the namespace of THIS customer: a later one of the
same name does not keep the object. hack/check-outside-namespace.py refuses a template that leaves it out.

Argument: (list $ <apiVersion> <kind> <namespace> <name> <the object's own annotations, a dict>). Use it under `metadata:` with `nindent 2`;
it writes `annotations:` as well, so the caller writes none of its own.

The case of a namespace lookup that answers EMPTY is handled here and nowhere else. Helm answers so for "not found" and for a render with
no cluster; a REFUSED read stops the render instead. Then the reference the live object already carries is kept (Helm would otherwise remove
it); with no live reference none is written, never an empty or partial one, the render goes on and an annotation says so.
*/}}
{{- define "selfservice-krateo.ownedByNamespace" -}}
{{- $root := index . 0 -}}
{{- $av := index . 1 -}}
{{- $kind := index . 2 -}}
{{- $ns := index . 3 -}}
{{- $objName := index . 4 -}}
{{- $ann := deepCopy (index . 5) -}}
{{- $own := $root.Release.Namespace -}}
{{- $uid := "" -}}
{{- with (lookup "v1" "Namespace" "" $own) -}}
{{-   $uid = .metadata.uid | default "" | toString -}}
{{- end -}}
{{- $uids := list -}}
{{- if $uid -}}
{{-   $uids = list $uid -}}
{{- else if or (not (contains "/" $av)) ($root.Capabilities.APIVersions.Has (printf "%s/%s" $av $kind)) -}}
{{-   $live := lookup $av $kind $ns $objName -}}
{{-   if $live -}}
{{-     range ($live.metadata.ownerReferences | default list) -}}
{{-       if and (eq (.kind | default "") "Namespace") (eq (.apiVersion | default "") "v1") (eq (.name | default "") $own) .uid -}}
{{-         $uids = append $uids .uid -}}
{{-       end -}}
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- if not $uids -}}
{{-   $_ := set $ann "selfservice.krateo.io/namespace-owner" "not set: the customer's namespace could not be read" -}}
{{- end -}}
{{- with $ann -}}
annotations:
{{- include "selfservice-krateo.yaml" . | nindent 2 }}
{{- end -}}
{{- if $uids }}
ownerReferences:
{{- range $uids }}
  - apiVersion: v1
    kind: Namespace
    name: {{ $own | quote }}
    uid: {{ . | quote }}
    blockOwnerDeletion: false
{{- end }}
{{- end -}}
{{- end -}}

{{/*
When the tenant's trial ends, or nothing when the tenant is not on a trial. Computed exactly as
the trial-reaper computes the deadline it enforces: the namespace's creationTimestamp + the
namespace annotation trial.krateo.io/duration-hours, else the admin's per-tenant override
<broker namespace>/tenant-trial-durations[<namespace>] (hours, decimal allowed; an invalid entry is
ignored, as the reaper does), else tenant-onboarding trial-duration-hours; the last two when the
plan is trial.
Used by vcluster.yaml (the child's countdown card) and ingress.yaml (the composition's status),
so the two can never show different deadlines.
*/}}
{{- define "selfservice-krateo.trialExpires" -}}
{{- $brokerNs := include "selfservice-krateo.brokerNamespace" . -}}
{{- $nsAnn := dict -}}
{{- $nsCreated := "" -}}
{{- with (lookup "v1" "Namespace" "" .Release.Namespace) -}}
{{-   $nsAnn = .metadata.annotations | default dict -}}
{{-   $nsCreated = .metadata.creationTimestamp | default "" -}}
{{- end -}}
{{- $onboarding := lookup "v1" "ConfigMap" $brokerNs "tenant-onboarding" -}}
{{- $durations := dict -}}
{{- with (lookup "v1" "ConfigMap" $brokerNs "tenant-trial-durations") -}}
{{-   $durations = .data | default dict -}}
{{- end -}}
{{- $override := (index $durations .Release.Namespace) | default "" | toString | trim -}}
{{- if not (and (regexMatch "^[0-9]+(\\.[0-9]+)?$" $override) (gt ($override | float64) 0.0) (le ($override | float64) 87600.0)) -}}
{{-   $override = "" -}}
{{- end -}}
{{- $trialHours := (index $nsAnn "trial.krateo.io/duration-hours") | default "" -}}
{{- if and (not $trialHours) (eq (include "selfservice-krateo.plan" .) "trial") -}}
{{-   $trialHours = $override | default (index (($onboarding | default dict).data | default dict) "trial-duration-hours") | default "" -}}
{{- end -}}
{{- if and $trialHours $nsCreated -}}
{{-   $created := toDate "2006-01-02T15:04:05Z07:00" (toString $nsCreated) -}}
{{-   dateInZone "2006-01-02T15:04:05Z" (dateModify (printf "+%sh" (toString $trialHours)) $created) "UTC" -}}
{{- end -}}
{{- end -}}

{{/*
groups-full-path (platform key, OPTIONAL "true"/"false", default "false"): whether the token's groups claim carries
full Keycloak group paths ("/admins", "/acme/dev") instead of bare names. It is the platform installer's
`groupsFullPath` value, and must equal the parent realm's. Platform-owned like every setting here: read from
krateo-system/selfservice-platform, never from .Values (a tenant could otherwise change how the claim is formed).
It sets full.path on the parent-SSO client's groups mapper and is passed to child-sso-federation as
`groupsFullPath`. Emits "true" or "false"; any other value fails the render.
*/}}
{{- define "selfservice-krateo.groupsFullPath" -}}
{{- $p := dict -}}
{{- with (lookup "v1" "ConfigMap" "krateo-system" "selfservice-platform") -}}
{{-   $p = .data | default dict -}}
{{- end -}}
{{- $v := include "selfservice-krateo.platformKey" (list $ $p "groups-full-path") | default "false" | toString -}}
{{- if not (has $v (list "true" "false")) -}}
{{-   fail "krateo-system/selfservice-platform groups-full-path must be \"true\" or \"false\"" -}}
{{- end -}}
{{- $v -}}
{{- end -}}

{{/*
groups-dual-form (platform key, OPTIONAL "true"/"false", default "false"): the window in which a platform moves between bare and
full-path groups. "true" makes a CONSUMER that checks membership accept both forms of the group it derives: the child's step-up
admin group is passed to child-sso-federation as mfa.adminGroups [<group>, /<group>] instead of the single mfa.adminGroup. It
changes nothing a source emits. Platform-owned, read from krateo-system/selfservice-platform, never from .Values. Emits "true" or
"false"; any other value fails the render. Needs a child-sso-federation chart that reads mfa.adminGroups.
*/}}
{{- define "selfservice-krateo.groupsDualForm" -}}
{{- $p := dict -}}
{{- with (lookup "v1" "ConfigMap" "krateo-system" "selfservice-platform") -}}
{{-   $p = .data | default dict -}}
{{- end -}}
{{- $v := include "selfservice-krateo.platformKey" (list $ $p "groups-dual-form") | default "false" | toString -}}
{{- if not (has $v (list "true" "false")) -}}
{{-   fail "krateo-system/selfservice-platform groups-dual-form must be \"true\" or \"false\"" -}}
{{- end -}}
{{- $v -}}
{{- end -}}

{{/*
admin-groups (platform key, OPTIONAL, comma-separated like llm-gateway-service-names, default "admins"): the groups the child
portal treats as its administrators, as the child's tokens carry them. A list, so that a platform can carry the bare and the
full-path form at once ("admins,/admins") while it moves between them. They are the service desk's default requester groups and
the platform status page's default reader groups (the single "admins" the chart used to write). Platform-owned, read from
krateo-system/selfservice-platform and never from .Values. Emits the entries comma-joined, unchanged; an empty entry or a line
break fails the render. Group strings, not object names: no object of this chart is named from them.
*/}}
{{- define "selfservice-krateo.adminGroups" -}}
{{- $p := dict -}}
{{- with (lookup "v1" "ConfigMap" "krateo-system" "selfservice-platform") -}}
{{-   $p = .data | default dict -}}
{{- end -}}
{{- $v := include "selfservice-krateo.platformKey" (list $ $p "admin-groups") | default "admins" | toString -}}
{{- range $g := splitList "," $v -}}
{{-   if or (not (trim $g)) (contains "\n" $g) (contains "\r" $g) -}}
{{-     fail "krateo-system/selfservice-platform admin-groups must be a comma-separated list of non-empty single-line group names" -}}
{{-   end -}}
{{- end -}}
{{- $out := list -}}
{{- range $g := splitList "," $v -}}{{- $out = append $out (trim $g) -}}{{- end -}}
{{- join "," $out -}}
{{- end -}}

{{/* The customer's administrators, as the child's tokens name them: the entries of adminGroups plus, with parent SSO on, the instance's
     claim groups (parentSSO.claimGroups, the group of ALL the customer's members). The one place that says who administers a
     customer platform: the platform status page's readers, the service desk's requesters and the agent gateway's database tool
     read it, and nothing else spells this list. It is right while every member is an administrator. A customer that has members who
     are not administrators (readers) changes exactly this place: the claim groups must then name the administrators only. Emitted as a
     JSON list (read it with fromJsonArray). An empty result fails the render, so a consumer never receives an empty list. */}}
{{- define "selfservice-krateo.customerAdminGroups" -}}
{{- $groups := splitList "," (include "selfservice-krateo.adminGroups" $) -}}
{{- $sso := include "selfservice-krateo.parentSSO" $ | include "selfservice-krateo.parsed" | fromYaml -}}
{{- if $sso -}}{{- $groups = concat $groups ($sso.claimGroups | default list) -}}{{- end -}}
{{- if $sso -}}{{- $groups = concat $groups ($sso.adminClaimGroups | default list) -}}{{- end -}}
{{- if not $groups -}}
{{-   fail "the list of administrator groups is empty" -}}
{{- end -}}
{{- $groups | toJson -}}
{{- end -}}

{{/*
parent-sso-admin-group (platform key, OPTIONAL, default "off"): whether a customer's platform has a second group, child:<owner>.<instance>:admin,
next to child:<owner>.<instance>:member. "off": the render is exactly what it was without the key. "both": the group is made, the owner is put
into it (the same account the owner's member membership is bound to), and the child admits both groups as administrators and as sign-in groups; nobody
loses a right. Platform-owned, read from krateo-system/selfservice-platform, never from .Values. Emits "off" or "both"; any other value fails the render.
*/}}
{{- define "selfservice-krateo.adminGroupStage" -}}
{{- $p := dict -}}
{{- with (lookup "v1" "ConfigMap" "krateo-system" "selfservice-platform") -}}
{{-   $p = .data | default dict -}}
{{- end -}}
{{- $v := include "selfservice-krateo.platformKey" (list $ $p "parent-sso-admin-group") | default "off" | toString -}}
{{- if not (has $v (list "off" "both")) -}}
{{-   fail "krateo-system/selfservice-platform parent-sso-admin-group must be \"off\" or \"both\"" -}}
{{- end -}}
{{- $v -}}
{{- end -}}

{{/*
The owner's membership of the admin group (parent-sso-admin-group "both"): takes (list <root> <parentSSO settings> <ownerMembership result as a dict>)
and emits JSON, null while the stage is off or no owner membership is written. The object is <objectName>-admin. An existing one keeps exactly
the fields it has (the identity fields of a live membership cannot be changed); a new one is bound to the same account as the owner's member
membership (its account id when that route is on, else its recorded name with expectedUserId). Only the owner is ever put into the group here:
whoever else should administer a customer's platform is added by a person on the groups page.
*/}}
{{- define "selfservice-krateo.adminMembership" -}}
{{- $root := index . 0 -}}
{{- $sso := index . 1 -}}
{{- $om := index . 2 -}}
{{- $out := dict -}}
{{- /* The admin membership follows the owner's member membership: where ownerMembership writes none (the namespace carries the mark
       identity.krateo.io/access=none or krateo.io/tenant-retired, or no id is known), the admin one is not written either, whether it is live or not. */ -}}
{{- $src := $om.new | default $om.old -}}
{{- if and $sso.adminGroup $src -}}
{{-   $name := printf "%s-admin" $sso.objectName -}}
{{-   $live := lookup "identity.krateo.io/v1alpha1" "GroupMembership" $root.Release.Namespace $name -}}
{{-   $want := $src.accountId | default $src.expectedUserId | default $om.accountId | default "" | toString -}}
{{-   if $live -}}
{{-     $have := dig "spec" "accountId" (dig "spec" "expectedUserId" "" $live) $live | toString -}}
{{-     if and $want $have (ne $want $have) -}}
{{-       fail "owner membership: the account id recorded on the namespace differs from the one the existing membership is bound to; the render stops (a change of owner is a separate procedure)" -}}
{{-     end -}}
{{-     $out = dict "name" $name "noLabel" true -}}
{{-     if dig "spec" "accountId" "" $live -}}{{- $_ := set $out "accountId" (dig "spec" "accountId" "" $live) -}}
{{-     else -}}
{{-       $_ := set $out "username" (dig "spec" "username" "" $live) -}}
{{-       if dig "spec" "expectedUserId" "" $live -}}{{- $_ := set $out "expectedUserId" (dig "spec" "expectedUserId" "" $live) -}}{{- end -}}
{{-     end -}}
{{-   else -}}
{{-     $out = dict "name" $name "noLabel" true -}}
{{-     if $src.accountId -}}{{- $_ := set $out "accountId" $src.accountId -}}
{{-     else if $src.expectedUserId -}}
{{-       $_ := set $out "username" $src.username -}}{{- $_ := set $out "expectedUserId" $src.expectedUserId -}}
{{-     else if $om.accountId -}}
{{- /* an older owner membership holds the name alone: the id the namespace records is the guard, as for a new member membership */ -}}
{{-       $_ := set $out "username" $src.username -}}{{- $_ := set $out "expectedUserId" $om.accountId -}}
{{-     else -}}
{{-       fail "admin group: the owner's membership carries neither an account id nor an expected user id, so the owner cannot be put into the admin group; the render stops" -}}
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- ternary $out nil (gt (len $out) 0) | toJson -}}
{{- end -}}

{{/*
The state of the owner's admin membership, for the Vcluster annotation selfservice.krateo.io/admin-group: "" while the stage is off, else
"owner=proven" when the membership <objectName>-admin is read live as Member for the account it was made for (status.phase Member, status.member
true, status.userId equal to its accountId or expectedUserId), else "owner=not-proven". A read that answers nothing is not-proven, never proven.
While the namespace carries the mark identity.krateo.io/access=none or krateo.io/tenant-retired no membership is written, so nothing is proven either:
the object may still be read in the very render that leaves it out.
*/}}
{{- define "selfservice-krateo.adminGroupState" -}}
{{- $sso := include "selfservice-krateo.parentSSO" . | include "selfservice-krateo.parsed" | fromYaml -}}
{{- if and $sso $sso.adminGroup -}}
{{-   $live := lookup "identity.krateo.io/v1alpha1" "GroupMembership" .Release.Namespace (printf "%s-admin" $sso.objectName) -}}
{{-   $want := "" -}}
{{-   if $live -}}{{- $want = dig "spec" "accountId" (dig "spec" "expectedUserId" "" $live) $live | toString -}}{{- end -}}
{{-   $nsObj := lookup "v1" "Namespace" "" .Release.Namespace -}}
{{-   $noAccess := or (include "selfservice-krateo.ownerRetiredText" .) (eq (dig "metadata" "labels" "identity.krateo.io/access" "" $nsObj) "none") -}}
{{-   if and (not $noAccess) $live $want (eq (dig "status" "phase" "" $live) "Member") (eq (toString (dig "status" "member" "" $live)) "true") (eq (dig "status" "userId" "" $live) $want) -}}
owner=proven
{{-   else -}}
owner=not-proven
{{-   end -}}
{{- end -}}
{{- end -}}

{{/*
Parent SSO (gate 1): a child's portal signs its users in through the PARENT platform's Keycloak,
as a public OIDC client with PKCE, so the child stores no credential of the parent's.

Platform-owned, end to end. The switch and every setting come from the admin-owned ConfigMap
krateo-system/selfservice-platform, looked up in the FIXED namespace krateo-system (never the
broker namespace, which a standalone CR may choose), and never from .Values: tenants hold
update/patch on this CR, and a CR value would let them turn the feature on or point the child at
an issuer of their choosing. Keys:
  parent-sso-enabled               "true" turns it on; absent or "false" leaves the render exactly
                                   as without the feature (tests/parent_sso_off_*_test.yaml).
  parent-sso-issuer                the parent realm's public issuer URL (https, no trailing slash);
                                   the child authn reads <issuer>/.well-known/openid-configuration.
  parent-sso-realm                 the parent realm the client and group are created in.
  parent-sso-step-up               OPTIONAL "true"/"false", default "true": the child's OIDCConfig carries the
                                   step-up settings (child-parent-sso stepUp); "false" renders it without them.
  parent-sso-client-configuration  name of the KeycloakClientConfiguration in krateo-system.
  parent-sso-group-configuration   name of the KeycloakGroupConfiguration in krateo-system.
  The keycloak-config-kog Configurations above create the client and the group. Adding the tenant
  to the group is the identity-lifecycle GroupMembership's job, through its OWN service-account
  client, distinct from keycloak-config-kog's:
  parent-sso-hook-url              Keycloak base URL the identity-lifecycle controller calls.
  parent-sso-hook-realm            the realm of that client and of the tenant's user.
  parent-sso-hook-client-id        that client's id (realm-management view-users, manage-users).
  parent-sso-hook-secret           Secret in krateo-system holding that client's secret.
  parent-sso-hook-secret-key       data key in that Secret.
  groups-full-path                 OPTIONAL "true"/"false", default "false" (see selfservice-krateo.groupsFullPath): the
                                   full.path of the client's groups mapper.
  parent-sso-step-up-flow-alias    OPTIONAL. Alias of the parent realm's step-up (acr ladder) browser flow,
                                   bound to every child's sign-in client so a child user asking for acr=gold gets
                                   the OTP level. No default: with step-up on and no alias the render stops (the installer writes it from 0.3.1023 on);
                                   with parent-sso-step-up "false" and no alias the flow binding is not rendered.
                                   The flow is called krateo-portal-stepup-levels when the realm chart's stepUpLadder.realmFlow is on and krateo-portal-stepup when it is off; the wrong name never gets Ready, so whoever switches realmFlow changes this key in the same step.
All other keys are required once the switch is on: nothing here falls back to a chart default.

Names. owner is the host namespace without its tenant- prefix: the namespace is the only tenant
identity this chart cannot be lied to about. group and clientId EMBED the owner, so a tenant that
names an instance after another tenant still lands in its own names. owner and instanceName are
joined by ".", which neither may contain (each must be a DNS label): joined by "-", owner a +
instance b-c and owner a-b + instance c would both give child-a-b-c, handing one tenant's user the
other's group and client. With "." they give child-a.b-c and child-a-b.c.

Emits the resolved settings as YAML (fromYaml it), or nothing when the switch is off.
Used by parent-sso.yaml (parent side) and vcluster.yaml (the child's OIDCConfig).
*/}}
{{- define "selfservice-krateo.parentSSO" -}}
{{- include "selfservice-krateo.applyPlatform" . -}}
{{- $p := dict -}}
{{- with (lookup "v1" "ConfigMap" "krateo-system" "selfservice-platform") -}}
{{-   $p = .data | default dict -}}
{{- end -}}
{{- $switch := include "selfservice-krateo.platformKey" (list $ $p "parent-sso-enabled") | default "" | toString -}}
{{- if not (has $switch (list "" "true" "false")) -}}
{{-   fail "krateo-system/selfservice-platform parent-sso-enabled must be \"true\" or \"false\"" -}}
{{- end -}}
{{- if eq $switch "true" -}}
{{-   $dns := "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" -}}
{{-   $ns := .Release.Namespace -}}
{{-   if not (hasPrefix "tenant-" $ns) -}}
{{-     fail "parent SSO: the host namespace must be tenant-<owner>" -}}
{{-   end -}}
{{-   $owner := trimPrefix "tenant-" $ns -}}
{{-   if not (regexMatch $dns $owner) -}}
{{-     fail "parent SSO: the owner (the part of the host namespace after tenant-) must be a DNS label: a-z, 0-9 and -, no ." -}}
{{-   end -}}
{{-   $instance := required "parent SSO: instanceName is required" .Values.instanceName -}}
{{-   if not (regexMatch $dns $instance) -}}
{{-     fail "parent SSO: instanceName must be a DNS label: a-z, 0-9 and -, no . (it is joined to the owner with .)" -}}
{{-   end -}}
{{-   $domain := .Values.childKrateo.ingress.domain | default "" -}}
{{-   if not $domain -}}
{{-     fail "parent SSO needs the platform's ingress-domain in krateo-system/selfservice-platform: the client's redirect URI is the child portal's hostname" -}}
{{-   end -}}
{{-   $get := dict -}}
{{-   range $k := list "issuer" "realm" "client-configuration" "group-configuration" "hook-url" "hook-realm" "hook-client-id" "hook-secret" "hook-secret-key" -}}
{{-     $val := include "selfservice-krateo.platformKey" (list $ $p (printf "parent-sso-%s" $k)) | default "" | toString -}}
{{-     if not $val -}}
{{-       fail "parent SSO is on but a required key parent-sso-<name> is missing in krateo-system/selfservice-platform (the keys are listed in files/platform-keys.yaml)" -}}
{{-     end -}}
{{-     $_ := set $get $k $val -}}
{{-   end -}}
{{-   $issuer := trimSuffix "/" (index $get "issuer") -}}
{{-   if not (regexMatch "^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~%-]+)*$" $issuer) -}}
{{-     fail "krateo-system/selfservice-platform parent-sso-issuer must be an https URL" -}}
{{-   end -}}
{{-   if not (regexMatch "^https?://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~%-]+)*/?$" (index $get "hook-url")) -}}
{{-     fail "krateo-system/selfservice-platform parent-sso-hook-url must be an http(s) URL" -}}
{{-   end -}}
{{-   range $k := list "realm" "hook-realm" "hook-client-id" "hook-secret-key" -}}
{{-     if not (regexMatch "^[A-Za-z0-9._-]+$" (index $get $k)) -}}
{{-       fail "a key parent-sso-<name> of krateo-system/selfservice-platform may contain only letters, digits, ., _ and -" -}}
{{-     end -}}
{{-   end -}}
{{-   range $k := list "client-configuration" "group-configuration" "hook-secret" -}}
{{-     if not (regexMatch "^[a-z0-9]([-.a-z0-9]*[a-z0-9])?$" (index $get $k)) -}}
{{-       fail "a key parent-sso-<name> of krateo-system/selfservice-platform must be a Kubernetes object name" -}}
{{-     end -}}
{{-   end -}}
{{-   $stepUp := include "selfservice-krateo.platformKey" (list $ $p "parent-sso-step-up") | default "true" | toString -}}
{{-   if not (has $stepUp (list "true" "false")) -}}
{{-     fail "krateo-system/selfservice-platform parent-sso-step-up must be \"true\" or \"false\"" -}}
{{-   end -}}
{{-   $flow := include "selfservice-krateo.platformKey" (list $ $p "parent-sso-step-up-flow-alias") | toString -}}
{{-   if and (not $flow) (eq $stepUp "true") -}}
{{-     fail "krateo-system/selfservice-platform has step-up on and no parent-sso-step-up-flow-alias: write the key with the alias of the parent realm's step-up browser flow (the installer writes it from 0.3.1023 on), or decide against step-up knowingly with parent-sso-step-up set to \"false\"" -}}
{{-   end -}}
{{-   if and $flow (not (regexMatch "^[A-Za-z0-9][A-Za-z0-9._-]*$" $flow)) -}}
{{-     fail "krateo-system/selfservice-platform parent-sso-step-up-flow-alias may contain only letters, digits, ., _ and - (and start with a letter or digit)" -}}
{{-   end -}}
{{-   $portal := printf "https://%s.%s" $instance $domain -}}
{{- $tn := include "selfservice-krateo.tenantName" . -}}
owner: {{ $owner | quote }}
instance: {{ $instance | quote }}
group: {{ printf "child:%s:member" $tn | quote }}
{{- /* group is the Keycloak group's NAME (KeycloakGroup.spec.name, a top-level group). claimGroup is the string the
       token's groups claim carries for it: "/<name>" when the mapper emits full paths (groups-full-path "true"), else
       <name>. claimGroups is what a consumer that compares with the claim accepts: [claimGroup], or both forms while
       groups-dual-form is "true". Every consumer of the claim uses claimGroups, never group. */}}
{{- $claim := printf "child:%s:member" $tn -}}
{{- if eq (include "selfservice-krateo.groupsFullPath" .) "true" -}}{{- $claim = printf "/%s" $claim -}}{{- end }}
claimGroup: {{ $claim | quote }}
{{- if eq (include "selfservice-krateo.groupsDualForm" .) "true" }}
claimGroups: {{ list (trimPrefix "/" $claim) (printf "/%s" (trimPrefix "/" $claim)) | toJson }}
{{- else }}
claimGroups: {{ list $claim | toJson }}
{{- end }}
{{- if ne (include "selfservice-krateo.adminGroupStage" .) "off" }}
adminGroup: {{ printf "child:%s:admin" $tn | quote }}
{{- /* the same forms as claimGroup(s), for the admin group */}}
{{- $aclaim := printf "child:%s:admin" $tn -}}
{{- if eq (include "selfservice-krateo.groupsFullPath" .) "true" -}}{{- $aclaim = printf "/%s" $aclaim -}}{{- end }}
adminClaimGroup: {{ $aclaim | quote }}
{{- if eq (include "selfservice-krateo.groupsDualForm" .) "true" }}
adminClaimGroups: {{ list (trimPrefix "/" $aclaim) (printf "/%s" (trimPrefix "/" $aclaim)) | toJson }}
{{- else }}
adminClaimGroups: {{ list $aclaim | toJson }}
{{- end }}
{{- end }}
clientId: {{ printf "child-%s" $tn | quote }}
objectName: {{ printf "child-%s" $tn | quote }}
redirectURI: {{ printf "%s/auth?kind=oidc" $portal | quote }}
webOrigin: {{ $portal | quote }}
{{- /* Tenancy inside the customer's own platform (platform key child-tenancy-tenants, <owner>.<instance>, absent or not listed = off, and then NOTHING
       below is emitted). On: everyone else who signs in is a TENANT with a namespace of their own, in a second group child:<owner>.<instance>:tenant;
       the existing member group stays the administrators' group (today's behaviour for the owner), so switching on locks nobody out. */}}
{{- $tenancy := (include "selfservice-krateo.tenantList" (list $ $p "child-tenancy-tenants") | fromJson) -}}
{{- if has $tn $tenancy.tenants }}
tenancy: "true"
tenantGroup: {{ printf "child:%s:tenant" $tn | quote }}
{{- $tclaim := printf "child:%s:tenant" $tn -}}
{{- if eq (include "selfservice-krateo.groupsFullPath" .) "true" -}}{{- $tclaim = printf "/%s" $tclaim -}}{{- end }}
{{- if eq (include "selfservice-krateo.groupsDualForm" .) "true" }}
tenantClaimGroups: {{ list (trimPrefix "/" $tclaim) (printf "/%s" (trimPrefix "/" $tclaim)) | toJson }}
{{- else }}
tenantClaimGroups: {{ list $tclaim | toJson }}
{{- end }}
{{- /* What ordinary tenants may create, update, patch and delete in their own namespace: an EXPLICIT list of plurals of the composition.krateo.io group (platform key
       child-tenancy-compositions, comma-separated, empty by default). Never a wildcard. Empty: nothing is rendered and the chart's own preset applies, which names a kind
       that does not exist in a child, so a tenant creates nothing. Every blueprint added here is checked first for rights beyond the namespace (docs/configuration.md). */}}
{{- $comps := list -}}
{{- $compN := 0 -}}
{{- $never := $.Files.Get "files/never-offered.yaml" | fromYamlArray -}}
{{- if not (has "selfservicekrateoes" $never) -}}
{{-   fail "files/never-offered.yaml is missing or can't be read in this package of the chart" -}}
{{- end -}}
{{- range $e := splitList "," (include "selfservice-krateo.platformKey" (list $ $p "child-tenancy-compositions") | trim) -}}
{{-   $e = trim $e -}}
{{-   if $e -}}
{{-     if not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $e) -}}
{{-       fail "krateo-system/selfservice-platform child-tenancy-compositions: every entry must be the plural of a kind of the composition.krateo.io group (a-z, 0-9, -); a wildcard is refused" -}}
{{-     end -}}
{{-     $compN = add1 $compN -}}
{{-     if has $e $never -}}
{{-       fail (printf "krateo-system/selfservice-platform child-tenancy-compositions, entry %d: This service can only be ordered by the platform's administrators. Remove it from the list." (int $compN)) -}}
{{-     end -}}
{{-     $comps = append $comps $e -}}
{{-   end -}}
{{- end }}
{{- if $comps }}
tenantCompositions: {{ $comps | uniq | toJson }}
{{- end }}
{{- end }}
postLogoutRedirectURI: {{ printf "%s/login" $portal | quote }}
issuer: {{ $issuer | quote }}
realm: {{ index $get "realm" | quote }}
clientConfiguration: {{ index $get "client-configuration" | quote }}
groupConfiguration: {{ index $get "group-configuration" | quote }}
hookURL: {{ index $get "hook-url" | quote }}
hookRealm: {{ index $get "hook-realm" | quote }}
hookClientID: {{ index $get "hook-client-id" | quote }}
hookSecret: {{ index $get "hook-secret" | quote }}
hookSecretKey: {{ index $get "hook-secret-key" | quote }}
stepUp: {{ $stepUp | quote }}
stepUpFlowAlias: {{ $flow | quote }}
stepUpFlowAliasSet: {{ ne (include "selfservice-krateo.platformKey" (list $ $p "parent-sso-step-up-flow-alias") | toString) "" | toString | quote }}
groupsFullPath: {{ include "selfservice-krateo.groupsFullPath" . | quote }}
{{- end -}}
{{- end -}}

{{/*
The -os Keycloak client's console pair in this render, as JSON {"binding": <bool>, "minimum": <string or null>, "strict": <bool>}. Takes (list <root>
<openstackSso settings> <parentSSO settings>). Null minimum = the attribute is not sent at all.
The order is a rule (docs/openstack-sso.md): the minimum level is set before the flow binding and removed after it; each step waits until the provider
confirms the one before.
Helm does not order two objects of one pass,
so the live objects are read, one step per pass:
  SWITCH ON  pass 1: minimum = the level, no binding. Pass 2: the binding, once the live client holds this level in its spec AND is Ready=True AND the
             status.observedGeneration (one level above the conditions: the provider never writes it into a condition) is at least metadata.generation (a missing status.observedGeneration counts as not ready). Once the live
             binding exists it stays rendered whatever the client's state; a binding that is still being DELETED (deletionTimestamp, from an earlier OFF)
             counts as not there yet: minimum yes, binding no, and the next pass takes the normal way.
  SWITCH OFF pass 1: the binding is not rendered (it goes) and the minimum stays at the live value. Pass 2: minimum "", once the live binding object no
             longer exists (its deletion ends only when the provider has seen it gone in Keycloak). The chart never sets the deletion-policy orphan
             annotation, never changes the flowAlias of a binding that is being deleted, never touches a finalizer.
  AFTERWARDS key present and empty: "" stays written (an attribute left out stays in Keycloak, only "" removes it), no binding. Key absent: nothing
             is sent, the client is as before this feature.
  NO CLUSTER (plain helm template, kinds not served), or kinds served and no live client yet (a first render): with a level both together (nothing live
             to order against); empty: "".
The console's own Apache check refuses a token below the level at all times and is switched off LAST (federation Job).
*/}}
{{- define "selfservice-krateo.osClientPair" -}}
{{- $root := index . 0 -}}{{- $os := index . 1 -}}{{- $sso := index . 2 -}}
{{- $ns := $root.Release.Namespace -}}
{{- $keyPresent := eq $os.consoleKeyPresent "true" -}}
{{- $binding := false -}}
{{- $minimum := "" -}}
{{- $send := false -}}
{{- $served := and ($root.Capabilities.APIVersions.Has "keycloak.ogen.krateo.io/v1/KeycloakClient") ($root.Capabilities.APIVersions.Has "keycloak.ogen.krateo.io/v1/KeycloakClientFlowBinding") -}}
{{- $lb := dict -}}
{{- $lc := dict -}}
{{- if $served -}}
{{-   $lb = lookup "keycloak.ogen.krateo.io/v1" "KeycloakClientFlowBinding" $ns (printf "%s-stepup" $os.objectName) | default dict -}}
{{-   $lc = lookup "keycloak.ogen.krateo.io/v1" "KeycloakClient" $ns $os.objectName | default dict -}}
{{- end -}}
{{- $liveMin := dig "spec" "attributes" "minimum.acr.value" "" $lc | toString -}}
{{- if $os.consoleRequiresAcr -}}
{{-   if ne $sso.stepUp "true" -}}
{{-     fail "krateo-system/selfservice-platform openstack-console-requires-acr is set but parent-sso-step-up is \"false\": the level works only together with the step-up flow binding. Either set parent-sso-step-up to \"true\" or empty openstack-console-requires-acr (set it to an empty string)" -}}
{{-   end -}}
{{-   $minimum = $os.consoleRequiresAcr -}}
{{-   $send = true -}}
{{-   if and $lb (dig "metadata" "deletionTimestamp" "" $lb) -}}
{{-     $binding = false -}}
{{-   else if or (not $served) (not $lc) $lb -}}
{{-     $binding = true -}}
{{-   else -}}
{{-     $ready := false -}}
{{-     if eq $liveMin $os.consoleRequiresAcr -}}
{{-       range $c := (dig "status" "conditions" list $lc) -}}
{{-         if and (eq $c.type "Ready") (eq (toString $c.status) "True") (hasKey (dig "status" dict $lc) "observedGeneration") (ge (int64 (dig "status" "observedGeneration" 0 $lc)) (int64 (dig "metadata" "generation" 0 $lc))) -}}{{- $ready = true -}}{{- end -}}
{{-       end -}}
{{-     end -}}
{{-     $binding = $ready -}}
{{-   end -}}
{{- else if $keyPresent -}}
{{-   $send = true -}}
{{-   $minimum = "" -}}
{{-   if and $lb $liveMin -}}{{- $minimum = $liveMin -}}{{- end -}}
{{- else if and $served (or $lb $liveMin) -}}
{{-   fail "krateo-system/selfservice-platform openstack-console-requires-acr is absent, but the OpenStack console of a tenant still asks for a level (its Keycloak client holds a minimum level or a flow binding). Switch it off by setting the key empty (\"\") and keep the key until the switch-off has finished; do not remove the key." -}}
{{- end -}}
{{- dict "binding" $binding "minimum" (ternary $minimum nil $send) "strict" $keyPresent | toJson -}}
{{- end -}}

{{/*
What an administrator reads when the owner's account was deleted (annotation krateo.io/tenant-retired on the namespace, written only by
tenant-onboarding); nothing otherwise. Also the Vcluster annotation selfservice.krateo.io/owner-membership, which the status projects.
*/}}
{{- define "selfservice-krateo.ownerRetiredText" -}}
{{- if dig "metadata" "annotations" "krateo.io/tenant-retired" "" (lookup "v1" "Namespace" "" .Release.Namespace) -}}
the owner's account was deleted; no membership is written
{{- end -}}
{{- end -}}

{{/*
Which GroupMembership objects of the owner this render writes, and why. Takes (list <root> <parentSSO settings> <platform ConfigMap data>)
and emits JSON: {stage, state, accountId, old, new}. old and new are null, or {name, fields} with the spec fields to write.

The owner's membership is bound to the account's id. Platform key parent-sso-membership-by-id, three stages:
  off     (default) <objectName>-member: spec.username = the namespace's krateo.io/tenant-username when it holds a usable name, else the
          owner, plus spec.expectedUserId (the id is required for a new object). An existing object is kept as it is.
  add     the new object <objectName>-member-id (spec.accountId, no username) next to the old one, which stays while it exists.
  switch  only the new object. The old one is left out ONLY when the new one is read as Member (status.phase Member, status.member true,
          status.userId the stamped id); an old one that exists while the new one is not read as Member stops the render.
The id and its issuer are the namespace's annotations krateo.io/tenant-account-id and krateo.io/tenant-account-issuer, written only
by tenant-onboarding (an admission rule keeps everybody else out). The id counts only when the issuer is exactly the platform's own.

Never a silent change: an object that exists keeps its fields (expectedUserId and accountId cannot be added to or changed on a live
object); the stamped id that differs from the id of an existing object stops the render; a read that fails or answers nothing
while the release already exists stops the render and never leaves an object out. An object is left out on a POSITIVE read only:
the mark identity.krateo.io/access=none or the annotation krateo.io/tenant-retired on the namespace (the owner's account was deleted; both are the marks
tenant-onboarding reads), or the new object read as Member.
No text here carries an id, an issuer or a name.
*/}}
{{- define "selfservice-krateo.ownerMembership" -}}
{{- $root := index . 0 -}}
{{- $sso := index . 1 -}}
{{- $p := index . 2 -}}
{{- $ns := $root.Release.Namespace -}}
{{- $stage := include "selfservice-krateo.platformKey" (list $root $p "parent-sso-membership-by-id") | default "off" | toString -}}
{{- if not (has $stage (list "off" "add" "switch")) -}}
{{-   fail "krateo-system/selfservice-platform parent-sso-membership-by-id must be \"off\", \"add\" or \"switch\"" -}}
{{- end -}}
{{- /* the namespace: on an upgrade it exists, so an answer of nothing is a failed read */ -}}
{{- $nsObj := lookup "v1" "Namespace" "" $ns -}}
{{- if and $root.Release.IsUpgrade (not $nsObj) -}}
{{-   fail "owner membership: the tenant namespace could not be read on an upgrade; the render stops and changes no membership" -}}
{{- end -}}
{{- $ann := dig "metadata" "annotations" dict $nsObj -}}
{{- /* a deleted account leaves no id on the namespace; the mark is read, never concluded from a missing id */ -}}
{{- $retired := ne (index $ann "krateo.io/tenant-retired" | default "" | toString) "" -}}
{{- $noAccess := or $retired (eq (dig "metadata" "labels" "identity.krateo.io/access" "" $nsObj) "none") -}}
{{- $stampedId := index $ann "krateo.io/tenant-account-id" | default "" | toString -}}
{{- $stampedIss := index $ann "krateo.io/tenant-account-issuer" | default "" | toString -}}
{{- $platformIss := include "selfservice-krateo.platformKey" (list $root $p "parent-sso-issuer") | default "" | toString -}}
{{- $id := "" -}}
{{- $state := "" -}}
{{- $idProblem := "" -}}
{{- if and $stampedId $stampedIss -}}
{{-   if not (regexMatch "^[^\\x00-\\x1f\\x7f]{1,255}$" $stampedId) -}}
{{-     $state = "the account id recorded on the namespace is empty, too long or holds control characters; no new membership" -}}
{{-     $idProblem = "form" -}}
{{-   else if ne $stampedIss $platformIss -}}
{{-     $state = "the account id recorded on the namespace comes from another issuer than the one set in parent-sso-issuer; no new membership" -}}
{{-     $idProblem = "issuer" -}}
{{-   else -}}
{{-     $id = $stampedId -}}
{{-   end -}}
{{- end -}}
{{- /* the membership CRD: found, and which spec fields its served version declares */ -}}
{{- $crd := dict "found" false "fields" (list) -}}
{{- range $c := (lookup "apiextensions.k8s.io/v1" "CustomResourceDefinition" "" "").items | default list -}}
{{-   if eq $c.metadata.name "groupmemberships.identity.krateo.io" -}}
{{-     $_ := set $crd "found" true -}}
{{-     range $v := (dig "spec" "versions" list $c) -}}
{{-       if and $v.served (eq $v.name "v1alpha1") -}}
{{-         $_ := set $crd "fields" (keys (dig "schema" "openAPIV3Schema" "properties" "spec" "properties" dict $v)) -}}
{{-       end -}}
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- $oldName := printf "%s-member" $sso.objectName -}}
{{- $newName := printf "%s-member-id" $sso.objectName -}}
{{- $oldLive := dict -}}
{{- $newLive := dict -}}
{{- if $crd.found -}}
{{-   $oldLive = lookup "identity.krateo.io/v1alpha1" "GroupMembership" $ns $oldName -}}
{{-   $newLive = lookup "identity.krateo.io/v1alpha1" "GroupMembership" $ns $newName -}}
{{- end -}}
{{- /* taken once: an id that differs from the one an existing object was made for stops the render */ -}}
{{- if and (not $noAccess) $id $oldLive (dig "spec" "expectedUserId" "" $oldLive) (ne (dig "spec" "expectedUserId" "" $oldLive) $id) -}}
{{-   fail "owner membership: the account id recorded on the namespace differs from the one the existing membership is bound to; the render stops (a change of owner is a separate procedure)" -}}
{{- end -}}
{{- if and (not $noAccess) $id $newLive (ne (dig "spec" "accountId" "" $newLive) $id) -}}
{{-   fail "owner membership: the account id recorded on the namespace differs from the one the existing membership is bound to; the render stops (a change of owner is a separate procedure)" -}}
{{- end -}}
{{- $old := dict -}}
{{- $new := dict -}}
{{- $newMember := false -}}
{{- if $newLive -}}
{{-   $newMember = and (eq (dig "status" "phase" "" $newLive) "Member") (eq (toString (dig "status" "member" "" $newLive)) "true") (eq (dig "status" "userId" "" $newLive) $id) (ne $id "") -}}
{{- end -}}
{{- if $noAccess -}}
{{-   $state = ternary (include "selfservice-krateo.ownerRetiredText" $root) "the owner has no access; no membership is written" $retired -}}
{{- else -}}
{{- /* the old object: an existing one is kept exactly as it is */ -}}
{{-   if $oldLive -}}
{{-     $o := dict "name" $oldName "username" (dig "spec" "username" "" $oldLive) -}}
{{-     if dig "spec" "expectedUserId" "" $oldLive -}}{{- $_ := set $o "expectedUserId" (dig "spec" "expectedUserId" "" $oldLive) -}}{{- end -}}
{{- /* the label of ours is written only where the object already carries exactly that value (an object an earlier release made); an object made without it, whose label the controller sets, keeps what the controller set */ -}}
{{-     if ne (dig "metadata" "labels" "identity.krateo.io/user" "" $oldLive) $sso.owner -}}{{- $_ := set $o "noLabel" true -}}{{- end -}}
{{-     $old = $o -}}
{{-   end -}}
{{-   if eq $stage "switch" -}}
{{-     if and $old (not $newMember) -}}
{{-       fail "owner membership: the old membership exists and the new one is not read as Member; the render stops and removes nothing" -}}
{{-     end -}}
{{-     if $newMember -}}{{- $old = dict -}}{{- end -}}
{{-   end -}}
{{- /* the new object */ -}}
{{-   if or (eq $stage "add") (eq $stage "switch") -}}
{{-     if not $id -}}
{{-       if $newLive -}}
{{- /* no usable id: an existing new object is kept as it is, never left out on a missing read */ -}}
{{-         $new = dict "name" $newName "accountId" (dig "spec" "accountId" "" $newLive) "noLabel" true -}}
{{-       else if not $old -}}
{{-         if eq $idProblem "form" -}}
{{-   fail "owner membership: no membership is written (the account id recorded on the namespace is empty, too long or holds control characters)" -}}
{{- else if eq $idProblem "issuer" -}}
{{-   fail "owner membership: no membership is written (the account id recorded on the namespace comes from another issuer than the one set in parent-sso-issuer)" -}}
{{- else -}}
{{-   fail "owner membership: no account id is recorded on the namespace yet, so no membership is written (the owner signs in once to record it)" -}}
{{- end -}}
{{-       end -}}
{{-     else -}}
{{-       if not (has "accountId" $crd.fields) -}}
{{-         fail "owner membership: the membership kind served here does not declare spec.accountId (or the kind could not be read); the render stops" -}}
{{-       end -}}
{{-       $new = dict "name" $newName "accountId" $id "noLabel" true -}}
{{-       if and (eq $stage "switch") $newLive (not $newMember) (not $oldLive) -}}{{- $_ := set $new "note" "the old membership is gone and the new one is not read as Member yet; the old one is not restored" -}}{{- end -}}
{{-     end -}}
{{-   else if $newLive -}}
{{- /* stage off with a new object already there: kept as it is, never replaced by an old one */ -}}
{{-     $new = dict "name" $newName "accountId" (dig "spec" "accountId" "" $newLive) "noLabel" true -}}
{{-   else if and (not $old) (not $oldLive) -}}
{{- /* stage off, no existing object */ -}}
{{-     if not $id -}}
{{-       if eq $idProblem "form" -}}
{{-   fail "owner membership: no membership is written (the account id recorded on the namespace is empty, too long or holds control characters)" -}}
{{- else if eq $idProblem "issuer" -}}
{{-   fail "owner membership: no membership is written (the account id recorded on the namespace comes from another issuer than the one set in parent-sso-issuer)" -}}
{{- else -}}
{{-   fail "owner membership: no account id is recorded on the namespace yet, so no membership is written (the owner signs in once to record it)" -}}
{{- end -}}
{{-     end -}}
{{-     if not (has "expectedUserId" $crd.fields) -}}
{{-       fail "owner membership: the membership kind served here does not declare spec.expectedUserId (or the kind could not be read); the render stops" -}}
{{-     end -}}
{{- /* the recorded name, when the namespace carries it; the id next to it is the guard */ -}}
{{-     $uname := index $ann "krateo.io/tenant-username" | default "" | toString -}}
{{-     if not (regexMatch "^[^\\x00-\\x1f\\x7f]{1,255}$" $uname) -}}{{- $uname = $sso.owner -}}{{- end -}}
{{-     $old = dict "name" $oldName "username" $uname "expectedUserId" $id -}}
{{-     $_ := set $old "noLabel" true -}}
{{-   end -}}
{{- end -}}
{{- if and (not $noAccess) (eq $stage "switch") $newLive (not $newMember) (not $oldLive) -}}
{{-   $state = "the old membership is gone and the new one is not read as Member yet; the old one is not restored" -}}
{{- end -}}
{{- dict "stage" $stage "state" $state "accountId" $id "old" (ternary $old nil (gt (len $old) 0)) "new" (ternary $new nil (gt (len $new) 0)) | toJson -}}
{{- end -}}

{{/*
The level the OpenStack console asks for, and where it comes from. Takes (list <root> <platform key's level> <platform key present> <parentSSO settings>), emits
JSON {level, keyPresent, fromApproval}. The platform key openstack-console-requires-acr always wins when it names a level. Otherwise an approved version of the
blueprint may set it, for every tenant alike: key `openstack` of krateo-system/blueprint-console-levels (written by the gate-writer chart), only while it says
applies yes, and only for the console `keystone`.
  applies no                        the platform key alone, exactly as without this feature
  a mark that is a level            that level
  mark none (version and digest)    a level an approval set goes, in the order of selfservice-krateo.osClientPair; any other one is the platform key's business
  no mark, and never one            the platform key alone
  anything else                     unknown (no ConfigMap, no key, not readable, another console, applies notSet): what an approval set on the live client stays as it is;
                                    without that, the platform key alone
The same when the rule that protects the ConfigMap, or its binding, is not there, or the answer is older than either.
A live level that no approval set, with the platform key gone: the render stops as without this feature, whatever the ConfigMap says.
The live -os client remembers that its level came from an approval (annotation krateo.io/console-level-from). Without it a missing ConfigMap could not be told from
a level that was never approved, and the code would be switched off.
An approval must not stop a tenant's update: with the step-up off, or an OpenStack or federation release too old for a level, a mark is not applied for the first time.
Once it is in force the render stops instead, as it does for the platform key, because going on would switch the level off.
*/}}
{{- define "selfservice-krateo.consoleLevel" -}}
{{- $root := index . 0 -}}{{- $acr := index . 1 -}}{{- $keyPresent := index . 2 -}}{{- $sso := index . 3 -}}
{{- $platform := dict "level" $acr "keyPresent" $keyPresent "fromApproval" false -}}
{{- $out := $platform -}}
{{- $entry := dict -}}
{{- /* read in every render, also when the platform key decides, so that the right to read it is there before it is needed */ -}}
{{- with (lookup "v1" "ConfigMap" "krateo-system" "blueprint-console-levels") -}}
{{-   $entry = index (.data | default dict) "openstack" | default "" | toString | fromJson -}}
{{- end -}}
{{- /* The rule that keeps everybody but the gate writer from the ConfigMap's data, and its binding. Collection reads, filtered here: such a read never brings a right to change a
       policy. Both are read in every render, for the reason above. An answer counts only when it was written under the rule. */ -}}
{{- $rule := "krateo-console-levels-writer" -}}{{- $ruleSince := "" -}}{{- $boundSince := "" -}}
{{- range (lookup "admissionregistration.k8s.io/v1" "ValidatingAdmissionPolicy" "" "").items | default list -}}
{{-   if and (eq .metadata.name $rule) (not .metadata.deletionTimestamp) (ne (dig "spec" "failurePolicy" "Fail" .) "Ignore") -}}{{- $ruleSince = .metadata.creationTimestamp | default "" | toString -}}{{- end -}}
{{- end -}}
{{- range (lookup "admissionregistration.k8s.io/v1" "ValidatingAdmissionPolicyBinding" "" "").items | default list -}}
{{-   if and (eq .metadata.name $rule) (not .metadata.deletionTimestamp) (eq (dig "spec" "policyName" "" .) $rule) (has "Deny" (dig "spec" "validationActions" list .)) (not (dig "spec" "matchResources" dict .)) -}}{{- $boundSince = .metadata.creationTimestamp | default "" | toString -}}{{- end -}}
{{- end -}}
{{- $written := index $entry "checkedAt" | default "" | toString -}}
{{- if not (and $ruleSince $boundSince (ge $written $ruleSince) (ge $written $boundSince)) -}}{{- $entry = dict -}}{{- end -}}
{{- if not $acr -}}
{{-   $live := dict -}}{{- $liveBinding := dict -}}
{{-   if $root.Capabilities.APIVersions.Has "keycloak.ogen.krateo.io/v1/KeycloakClient" -}}
{{-     $live = lookup "keycloak.ogen.krateo.io/v1" "KeycloakClient" $root.Release.Namespace (printf "%s-os" $sso.objectName) | default dict -}}
{{-   end -}}
{{-   if $root.Capabilities.APIVersions.Has "keycloak.ogen.krateo.io/v1/KeycloakClientFlowBinding" -}}
{{-     $liveBinding = lookup "keycloak.ogen.krateo.io/v1" "KeycloakClientFlowBinding" $root.Release.Namespace (printf "%s-os-stepup" $sso.objectName) | default dict -}}
{{-   end -}}
{{-   $was := eq (dig "metadata" "annotations" "krateo.io/console-level-from" "" $live | toString) "approval" -}}
{{-   $liveLevel := dig "spec" "attributes" "minimum.acr.value" "" $live | toString -}}
{{-   $kept := $platform -}}
{{-   if $was -}}{{- $kept = dict "level" $liveLevel "keyPresent" true "fromApproval" true -}}{{- end -}}
{{-   $applies := index $entry "applies" | default "" | toString -}}
{{-   $mark := index $entry "mark" | default "" | toString -}}
{{-   $ours := eq (index $entry "clientId" | default "" | toString) "keystone" -}}
{{-   $out = $kept -}}
{{-   if eq $applies "no" -}}
{{-     $out = $platform -}}
{{-   else if and (not $was) (not $keyPresent) (or $liveLevel $liveBinding) -}}
{{-     $out = $platform -}}{{- /* the platform's own level, and its key is lost: the render stops (osClientPair), whatever was approved */ -}}
{{-   else if and (eq $applies "yes") $ours (eq $mark "none") (index $entry "version") (index $entry "digest") -}}
{{-     if $was -}}{{- $out = dict "level" "" "keyPresent" true "fromApproval" true -}}{{- end -}}
{{-   else if and (eq $applies "yes") $ours (ne $mark "none") (regexMatch "^[A-Za-z0-9._-]{1,64}$" $mark) -}}
{{-     $out = dict "level" $mark "keyPresent" true "fromApproval" true -}}
{{-   end -}}
{{-   if and $out.fromApproval $out.level -}}
{{-     $ck := $root.Values.childKrateo -}}
{{-     if or (ne $sso.stepUp "true") (semverCompare "<0.3.83" ($ck.openstack.version | toString)) (semverCompare "<0.5.3" ($ck.ssoFederation.chart.version | toString)) -}}
{{-       if and $was $liveLevel -}}
{{-         fail "the OpenStack console of this tenant asks for a level that an approved blueprint version set, and this render could not keep it: it needs parent-sso-step-up \"true\" in krateo-system/selfservice-platform, childKrateo.openstack.version 0.3.83 or later and childKrateo.ssoFederation.chart.version 0.5.3 or later. The console still asks for the level. What to do now: set the value that is off or too old back. To switch the step-up off later, take the level away first: openstack-console-requires-acr set to an empty string, then consoleLevels.apply of the gate-writer chart set to never, then wait until no tenant's OpenStack client holds a minimum level; only then set parent-sso-step-up to \"false\"" -}}
{{-       end -}}
{{-       $out = $kept -}}
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- $out | toJson -}}
{{- end -}}

{{/*
OpenStack sign-in through the platform's own Keycloak, for ONE dedicated tenant (childKrateo.openstackSso, platform key
openstack-sso-tenants). Emits the resolved settings as YAML (fromYaml it), or nothing when this tenant does not use it.
  tenant: childKrateo.openstackSso.enabled, false by default. Off => nothing here, the render is exactly as without the feature.
  platform: the tenant must be listed (<owner>.<instance>, selfservice-krateo.tenantList) in openstack-sso-tenants, and parent SSO
            must be on. A tenant that enables it without being listed is refused, so a tenant cannot give itself the feature; the
            list unset or empty means nobody.
  The child then holds no Keycloak of its own for OpenStack: Keystone and Horizon trust the platform's issuer (parent-sso-issuer)
  with a PUBLIC client of its own, child-<owner>.<instance>-os, and admit the tenant's own group (parentSSO claimGroup).
*/}}
{{- define "selfservice-krateo.openstackSso" -}}
{{- $os := (.Values.childKrateo.openstackSso | default dict) -}}
{{- if $os.enabled -}}
{{-   include "selfservice-krateo.applyPlatform" . -}}
{{-   $p := dict -}}
{{-   with (lookup "v1" "ConfigMap" "krateo-system" "selfservice-platform") -}}
{{-     $p = .data | default dict -}}
{{-   end -}}
{{-   $tn := include "selfservice-krateo.tenantName" . -}}
{{-   if not (has $tn (include "selfservice-krateo.tenantList" (list . $p "openstack-sso-tenants") | fromJson).tenants) -}}
{{-     fail "childKrateo.openstackSso.enabled is true, but this tenant is not listed in krateo-system/selfservice-platform openstack-sso-tenants: the platform decides which tenant has OpenStack sign-in through the platform's Keycloak" -}}
{{-   end -}}
{{-   $sso := include "selfservice-krateo.parentSSO" . | include "selfservice-krateo.parsed" | fromYaml -}}
{{-   if not $sso -}}
{{-     fail "childKrateo.openstackSso.enabled needs parent SSO: set parent-sso-enabled to \"true\" in krateo-system/selfservice-platform" -}}
{{-   end -}}
{{-   if not .Values.childKrateo.ingress.domain -}}
{{-     fail "childKrateo.openstackSso.enabled needs childKrateo.ingress.domain (the platform key ingress-domain): Keystone and Horizon are reached through the tenant's edge, so without a domain there is nothing to sign in to" -}}
{{-   end -}}
{{-   $base := include "selfservice-krateo.portalHost" . -}}
{{-   $project := $os.project | default .Values.instanceName | toString -}}
{{-   if not (regexMatch "^[A-Za-z0-9][A-Za-z0-9 ._-]{0,63}$" $project) -}}
{{-     fail "childKrateo.openstackSso.project must be letters, digits, space, . _ -, start with a letter or a digit and have at most 64 characters (it is written into the federation chart's values)" -}}
{{-   end -}}
{{-   $acr := include "selfservice-krateo.platformKey" (list . $p "openstack-console-requires-acr") | default "" | toString | trim -}}
{{-   if and $acr (not (regexMatch "^[A-Za-z0-9._-]{1,64}$" $acr)) -}}
{{-     fail "krateo-system/selfservice-platform openstack-console-requires-acr may hold only letters, digits, dot, underscore and dash (at most 64): it is written into the console's Apache configuration" -}}
{{-   end -}}
{{-   $console := include "selfservice-krateo.consoleLevel" (list . $acr (hasKey ($p | default dict) "openstack-console-requires-acr") $sso) | fromJson -}}
tenant: {{ $tn | quote }}
project: {{ $project | quote }}
clientId: {{ printf "%s-os" $sso.clientId | quote }}
objectName: {{ printf "%s-os" $sso.objectName | quote }}
group: {{ $sso.claimGroup | quote }}
issuer: {{ $sso.issuer | quote }}
keystoneHost: {{ printf "keystone.%s" $base | quote }}
horizonHost: {{ printf "horizon.%s" $base | quote }}
redirectURI: {{ printf "https://keystone.%s/v3/auth/OS-FEDERATION/identity_providers/platform/protocols/openid/redirect_uri" $base | quote }}
backchannelLogoutURL: {{ printf "https://horizon.%s/auth/backchannel-logout/" $base | quote }}
consoleRequiresAcr: {{ $console.level | quote }}
consoleKeyPresent: {{ $console.keyPresent | toString | quote }}
consoleFromApproval: {{ $console.fromApproval | toString | quote }}
{{- end -}}
{{- end -}}

{{/*
"true" when the child's control plane keeps its data in etcd, else empty.

What the namespace already holds decides; the CR's `datastore` only chooses for a child that has no
control plane yet. A switch deletes the other store's StatefulSet and its disk, and the CR can't be
trusted to remember: a write through an older served version of the composition, which lacks the
field, prunes it. So:
  - <child>-etcd exists                 -> etcd;
  - <child> exists as a StatefulSet     -> sqlite (a child on etcd has a Deployment instead);
  - both exist                          -> refuse to render: one of them would be deleted;
  - neither                             -> the CR's datastore, sqlite when it has none (the CRD admits
                                           no new CR on sqlite or without a datastore; this keeps a render
                                           with no cluster, and older CRs, as they were).
A CR without `datastore` follows what exists. A CR that names the OTHER store is refused, so that it
never says one thing while the child runs another: the render fails and nothing in the child changes.
A COLLECTION read, like the node and policy lookups in vcluster.yaml and for their reason (the right
stays read-only whatever chart-inspector can make of the render, see vcluster.yaml). It fails the render when it is forbidden, and is empty only in a
render with no cluster.
*/}}
{{- define "selfservice-krateo.etcd" -}}
{{- $cluster := include "selfservice-krateo.clusterName" . -}}
{{- $hasSqlite := false -}}
{{- $hasEtcd := false -}}
{{- range (lookup "apps/v1" "StatefulSet" .Release.Namespace "").items | default list -}}
{{-   if eq .metadata.name $cluster -}}{{- $hasSqlite = true -}}{{- end -}}
{{-   if eq .metadata.name (printf "%s-etcd" $cluster) -}}{{- $hasEtcd = true -}}{{- end -}}
{{- end -}}
{{- if and $hasSqlite $hasEtcd -}}
{{-   fail "the namespace of this release holds both a SQLite control plane (a StatefulSet) and an etcd one (a StatefulSet with the suffix -etcd): rendering either would delete the other's disk. Find out which one is the child's and remove the other by hand." -}}
{{- end -}}
{{- $asked := .Values.datastore | default "" -}}
{{- $runs := ternary "etcd" (ternary "sqlite" "" $hasSqlite) $hasEtcd -}}
{{- if and $asked $runs (ne $asked $runs) -}}
{{-   if eq $runs "etcd" -}}
{{-     fail "datastore must be etcd: this child runs on etcd, and the store is chosen when a child is created and can't be changed. Set datastore to etcd, or remove it." -}}
{{-   end -}}
{{-   fail "datastore must be sqlite: this child runs on sqlite, and the store is chosen when a child is created and can't be changed. Set datastore to sqlite, or remove it." -}}
{{- end -}}
{{- if or $hasEtcd (and (not $hasSqlite) (eq (.Values.datastore | default "sqlite") "etcd")) -}}true{{- end -}}
{{- end -}}

{{/*
The StorageClass of the child's volumes: JSON {state, asked, applied, reason}. `asked` is the platform key
childKrateo.storageClass ("" = none: the cluster's default class takes every volume, as before). `applied` is the class
this render writes into the control store's volume claim and into the platform parts that keep data (ClickHouse and its
keeper). `state` is one of: new, existing, claim-only, no-cluster.

What the namespace holds decides, never the key (a StatefulSet's volumeClaimTemplates cannot change, so a render that
moved the class of a platform that exists would be refused by the API and the upgrade would fail):
  - the control store's StatefulSet exists (<child> for SQLite, <child>-etcd for etcd) -> `existing`: applied is the
    class its `data` claim template names, "" when it names none. The key, changed to another class or removed, changes
    nothing. A platform created with class A therefore renders A while it exists, and a platform created without a
    class renders none;
  - no StatefulSet but its claim (data-<child>-0, data-<child>-etcd-0) is there (the StatefulSet was deleted by hand for a
    repair) -> `claim-only`: applied is "". The claim carries a class even when none was named (the default is written
    into it), so what was named can't be read from it, and naming one could differ from the volume's;
  - neither -> `new`: applied is the key. Only then is the class checked: it must exist in the cluster (a volume claim that names a class the cluster
    does not have sits Pending without a word, in the control store and in a claim made inside the child alike;
    measured on kind with vcluster 0.37.9), and childKrateo.installer.version must be at least the one that accepts the class keys. A render
    with no cluster can check only the format.
`no-cluster` is told from `new` by the answer, not by its content: a collection lookup that reached a cluster returns an
object with `items` (empty when nothing is there), a render with no cluster returns an empty object. A cluster that
refuses the read fails the render, as for every lookup here; an empty answer is never taken for "new" on a real cluster.
COLLECTION reads, for the reason given at selfservice-krateo.etcd.
*/}}
{{- define "selfservice-krateo.storageClass" -}}
{{- $ck := .Values.childKrateo -}}
{{- $asked := $ck.storageClass | default "" -}}
{{- $cluster := include "selfservice-krateo.clusterName" . -}}
{{- $sts := lookup "apps/v1" "StatefulSet" .Release.Namespace "" | default dict -}}
{{- $answered := hasKey $sts "items" -}}
{{- $exists := false -}}
{{- $claimClass := "" -}}
{{- range $sts.items | default list -}}
{{-   if or (eq .metadata.name $cluster) (eq .metadata.name (printf "%s-etcd" $cluster)) -}}
{{-     $exists = true -}}
{{-     range ((.spec | default dict).volumeClaimTemplates | default list) -}}
{{-       if eq .metadata.name "data" -}}{{- $claimClass = ((.spec | default dict).storageClassName | default "") -}}{{- end -}}
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- $claimOnly := false -}}
{{- if and $answered (not $exists) -}}
{{-   range (lookup "v1" "PersistentVolumeClaim" .Release.Namespace "").items | default list -}}
{{-     if or (eq .metadata.name (printf "data-%s-0" $cluster)) (eq .metadata.name (printf "data-%s-etcd-0" $cluster)) -}}{{- $claimOnly = true -}}{{- end -}}
{{-   end -}}
{{- end -}}
{{- $state := ternary (ternary "existing" (ternary "claim-only" "new" $claimOnly) $exists) "no-cluster" $answered -}}
{{- $applied := "" -}}
{{- $reason := "" -}}
{{- if eq $state "existing" -}}
{{-   $applied = $claimClass -}}
{{-   if and $asked (ne $asked $claimClass) -}}
{{-     $reason = ternary (printf "the platform exists and its control store was created with class %s; a platform keeps the class it was created with, the key applies to new platforms only" $claimClass) "the platform exists and its control store was created without a class; a platform keeps the class it was created with, the key applies to new platforms only" (ne $claimClass "") -}}
{{-   end -}}
{{- else if eq $state "claim-only" -}}
{{-   if $asked -}}{{- $reason = "the volume claim of the control store exists without its StatefulSet (deleted for a repair?); the class it was created with cannot be read from the claim, so none is applied" -}}{{- end -}}
{{- else if $asked -}}
{{-   if not (regexMatch "^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$" $asked) -}}
{{-     fail "childKrateo.storageClass is not a valid StorageClass name (lower-case letters, digits, '-' and '.', at most 253 characters)" -}}
{{-   end -}}
{{-   if $answered -}}
{{-     $found := false -}}
{{-     range (lookup "storage.k8s.io/v1" "StorageClass" "" "").items | default list -}}
{{-       if eq .metadata.name $asked -}}{{- $found = true -}}{{- end -}}
{{-     end -}}
{{-     if not $found -}}
{{-       fail "childKrateo.storageClass names a StorageClass that the cluster does not have. A new platform's volumes would not be created (or would take another class unnoticed). Name an existing class, or remove the key to use the cluster's default." -}}
{{-     end -}}
{{-   end -}}
{{-   if $answered -}}
{{/*   Leftovers: claims of this platform's COMPONENTS (vcluster labels what it syncs to the host with its managed-by label) that are
       still there on another class, from a platform that was deleted and is being created again under the same name. A new platform
       would take them over, with the old data in them, and its volumes would be on two classes. The control store's own claims are
       not looked at here (they make the state claim-only above). Refused, naming them; the sentence says what to do. */}}
{{-     $left := list -}}
{{-     range (lookup "v1" "PersistentVolumeClaim" $.Release.Namespace "").items | default list -}}
{{-       if and (eq (index ((.metadata.labels) | default dict) "vcluster.loft.sh/managed-by" | default "") $cluster) (ne ((.spec | default dict).storageClassName | default "") $asked) -}}
{{-         $left = append $left .metadata.name -}}
{{-       end -}}
{{-     end -}}
{{-     if $left -}}
{{-       fail "childKrateo.storageClass is set, but volume claims of an earlier platform of this name are still in the release namespace on another class (list them with kubectl get pvc -n <namespace> -l vcluster.loft.sh/managed-by=<platform name>). A new platform would take them over, old data included. Back them up or remove them first, then render again." -}}
{{-     end -}}
{{-   end -}}
{{-   $floor := "0.3.982-0" -}}
{{-   if semverCompare (printf "<%s" $floor) $ck.installer.version -}}
{{-     fail (printf "childKrateo.storageClass needs childKrateo.installer.version >= %s (the first child installer whose schema accepts the storage class of every volume it creates). Raise the installer, or remove the key." $floor) -}}
{{-   end -}}
{{-   $applied = $asked -}}
{{/*   One volume is not covered: the agents' own database (the bundled PostgreSQL of the agent runtime) has no class key in the child installer's schema. With agents on it takes the cluster's default class, and the status says so (no silent gap). */}}
{{-   if (($ck.agents | default dict).enabled | default false) -}}{{- $reason = "the database of the agents still takes the default class of the cluster: the child installer has no storage class key for it" -}}{{- end -}}
{{- end -}}
{{- dict "state" $state "asked" $asked "applied" $applied "reason" $reason | toJson -}}
{{- end -}}

{{/*
Blueprints exposed by the blueprint-rollout chart (docs/blueprint-rollout.md), as child installer
`components` entries. Empty unless childKrateo.blueprintRollout.enabled (platform-owned, off by default),
so the disabled render is byte-identical to a chart without the feature.

Reads, as COLLECTION lookups filtered by name in the template (chart-inspector derives this controller's
RBAC from the calls a render makes; see vcluster.yaml for named reads):
  - Namespaces: this render's own namespace (.Release.Namespace) and its krateo.io/tenant-user label, the
    tenant's username. That value, never the namespace name, is what `<name>.tenants` lists. No label
    means "not selected": there is no fallback to the namespace name.
  - ConfigMap <configNamespace>/<configName>: per blueprint `<name>.stage` (platform | selected | all) and
    `<name>.tenants` (comma-separated usernames).
  - ConfigMaps <recordNamespace>/<recordPrefix><name>: the onboarding record. chart.url (oci://.../<chart>)
    is written by the portal's Register step; approved.by, approved.at, approved.version and approved.digest
    by its Approve step (a second admin; the record guard of the blueprint-rollout chart enforces that the
    approved version is the validated, tested one).

A blueprint becomes an entry when its stage makes it visible to this tenant (all: yes; selected: this
tenant is listed; platform, absent or unknown: no) AND its record is approved: a well-formed chart.url and
all four approved.* fields present. The entry's version is approved.version, never chart.version, so a
newer registered or validated version changes nothing a tenant has until it is approved. Anything else is
skipped. Names the child already renders (otel-collector-daemonset, openstack, krateo-auth-basic) are skipped.
Entries are sorted by name. kind is the chart name in PascalCase (openstack -> Openstack).
Each entry also carries apiRef (the composition-images RESTAction, installed in the child's namespace by a helm entry of
the Vcluster, templates/vcluster.yaml) and the statusDataTemplate entries that project its result to status.runningImages,
status.reports and status.reportsOmitted (docs/composition-images.md); the installer renders both into the CompositionDefinition it owns for a registerOnly entry.

Fail closed: on a live render (the cluster lists namespaces) a missing rollout ConfigMap fails the render.
An empty list would make the child installer prune every CompositionDefinition it had exposed. With no
cluster (helm template, the CI render) every lookup is empty: the result is empty and nothing fails.
Needs a child installer that keeps the CompositionDefinition of an appended registerOnly entry (since 0.3.751) and whose schema
takes every key of the entry (statusDataTemplate[].schema since 0.3.785): an older one refuses its whole component list.
*/}}
{{- define "selfservice-krateo.rolloutComponents" -}}
{{- $ro := (.Values.childKrateo).blueprintRollout | default dict -}}
{{- if $ro.enabled -}}
{{-   $minInstaller := "0.3.785" -}}
{{-   $instVersion := (.Values.childKrateo.installer).version | default "" -}}
{{-   if semverCompare (printf "<%s" $minInstaller) $instVersion -}}
{{-     fail (printf "childKrateo.blueprintRollout.enabled needs childKrateo.installer.version >= %s (it takes the entry of an exposed blueprint and keeps its CompositionDefinition). An older one refuses the entry, or a later render that drops an entry would prune the CompositionDefinition and core-provider would uninstall its instances. Raise the installer, or switch the rollout off." $minInstaller) -}}
{{-   end -}}
{{-   $ciNs := .Values.childKrateo.namespace -}}
{{- /* The place of the CompositionDefinitions. Beside the platform's own parts (the default) the entry says nothing and no reader is ever named: a Role
       there would show every part of the platform. In a namespace of their own, the group of the teams reads them, when the platform has teams. */}}
{{-   $place := include "selfservice-krateo.rolloutDefinitionNamespace" . -}}
{{-   $readers := list -}}
{{-   if ne $place $ciNs -}}
{{-     $sso := include "selfservice-krateo.parentSSO" . | include "selfservice-krateo.parsed" | fromYaml -}}
{{-     if $sso.tenancy -}}{{- $readers = $sso.tenantClaimGroups -}}{{- end -}}
{{-   end -}}
{{-   $cfgNs := $ro.configNamespace | default "krateo-system" -}}
{{-   $cfgName := $ro.configName | default "blueprint-rollout" -}}
{{-   $recNs := $ro.recordNamespace | default "krateo-blueprint-records" -}}
{{-   $recPrefix := $ro.recordPrefix | default "blueprint-record-" -}}
{{-   $namespaces := (lookup "v1" "Namespace" "" "").items | default list -}}
{{-   $tenant := "" -}}
{{-   $cfg := dict -}}
{{-   $found := false -}}
{{-   range (lookup "v1" "ConfigMap" $cfgNs "").items | default list -}}
{{-     if eq .metadata.name $cfgName -}}{{- $found = true -}}{{- $cfg = .data | default dict -}}{{- end -}}
{{-   end -}}
{{-   if and $namespaces (not $found) -}}
{{-     fail "childKrateo.blueprintRollout.enabled but the rollout ConfigMap (childKrateo.blueprintRollout.configNamespace, default krateo-system, and its name) does not exist: rendering without it would drop every blueprint exposed to this tenant, and the child installer would prune their CompositionDefinitions. Install the blueprint-rollout chart and create the ConfigMap, or set childKrateo.blueprintRollout.enabled to false." -}}
{{-   end -}}
{{-   range $namespaces -}}
{{-     if eq .metadata.name $.Release.Namespace -}}{{- $tenant = index (.metadata.labels | default dict) "krateo.io/tenant-user" | default "" -}}{{- end -}}
{{-   end -}}
{{-   $records := dict -}}
{{-   range (lookup "v1" "ConfigMap" $recNs "").items | default list -}}
{{-     if hasPrefix $recPrefix .metadata.name -}}{{- $_ := set $records (trimPrefix $recPrefix .metadata.name) (.data | default dict) -}}{{- end -}}
{{-   end -}}
{{-   $names := list -}}
{{-   range $k, $_ := $cfg -}}
{{-     if hasSuffix ".stage" $k -}}{{- $names = append $names (trimSuffix ".stage" $k) -}}{{- end -}}
{{-   end -}}
{{-   $reserved := list "otel-collector-daemonset" "openstack" "krateo-auth-basic" -}}
{{-   range $name := sortAlpha $names -}}
{{-     $stage := index $cfg (printf "%s.stage" $name) | default "" | toString -}}
{{-     $listed := list -}}
{{-     range splitList "," (index $cfg (printf "%s.tenants" $name) | default "" | toString) -}}
{{-       if trim . -}}{{- $listed = append $listed (trim .) -}}{{- end -}}
{{-     end -}}
{{-     $visible := or (eq $stage "all") (and (eq $stage "selected") $tenant (has $tenant $listed)) -}}
{{-     $r := index $records $name | default dict -}}
{{-     $url := index $r "chart.url" | default "" | toString -}}
{{-     $ver := index $r "approved.version" | default "" | toString -}}
{{-     $approved := and $ver (index $r "approved.by" | default "") (index $r "approved.at" | default "") (index $r "approved.digest" | default "") -}}
{{-     $consistent := and (regexMatch "^oci://[^ ]+/[^/ ]+$" $url) $approved -}}
{{-     if and $visible $consistent (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $name) (not (has $name $reserved)) -}}
{{-       $chart := regexFind "[^/]+$" $url -}}
{{-       $kind := "" -}}
{{-       range splitList "-" ($chart | replace "_" "-") -}}{{- $kind = printf "%s%s" $kind (title .) -}}{{- end }}
  - name: {{ $name }}
    kind: {{ $kind | quote }}
    version: {{ $ver | quote }}
    tier: catalog
    registerOnly: true
    repo: {{ regexReplaceAll "/[^/]+$" $url "" | quote }}
    chart: {{ $chart | quote }}
{{-       if ne $place $ciNs }}
    namespace: {{ $place | quote }}
{{-         if $readers }}
    readerGroups: {{ $readers | toJson }}
{{-         end }}
{{-       end }}
    apiRef:
      name: composition-images
      namespace: {{ $ciNs | quote }}
    statusDataTemplate:
      - forPath: runningImages
        expression: '${ .api.images // empty }'
        schema:
          type: array
          maxItems: 64
          items:
            type: string
      - forPath: reports
        expression: '${ .api.reports.items // empty }'
        schema:
          type: array
          items:
            type: object
            properties:
              kind: {type: string}
              state: {type: string}
              message: {type: string}
              notHeld:
                type: array
                items:
                  type: object
                  properties:
                    key: {type: string}
                    reason: {type: string}
              truncated: {type: boolean}
      - forPath: reportsOmitted
        expression: '${ .api.reports.omitted // empty }'
        schema:
          type: integer
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- end -}}

{{/*
The ClickHouse source filter for a non-empty list of validated cost sources ({serviceName, scopeName}). Sources are
grouped by scope in order of first appearance. One scope renders "ServiceName IN (...) AND ScopeName = '...'", several are
ORed in parentheses. Values are escaped (backslash, then quote) on top of the caller's validation.
*/}}
{{- define "selfservice-krateo.costSourceFilter" -}}
{{- $scopes := list -}}
{{- $byScope := dict -}}
{{- range . -}}
{{-   $scp := .scopeName -}}
{{-   if not (hasKey $byScope $scp) -}}
{{-     $scopes = append $scopes $scp -}}
{{-     $_ := set $byScope $scp list -}}
{{-   end -}}
{{-   $_ := set $byScope $scp (append (index $byScope $scp) (printf "'%s'" (.serviceName | replace "\\" "\\\\" | replace "'" "''"))) -}}
{{- end -}}
{{- $groups := list -}}
{{- range $scopes -}}
{{-   $groups = append $groups (printf "ServiceName IN (%s) AND ScopeName = '%s'" (join ", " (index $byScope .)) (. | replace "\\" "\\\\" | replace "'" "''")) -}}
{{- end -}}
{{- if gt (len $groups) 1 -}}
{{-   $wrapped := list -}}
{{-   range $groups -}}{{- $wrapped = append $wrapped (printf "(%s)" .) -}}{{- end -}}
{{- printf "(%s)" (join " OR " $wrapped) -}}
{{- else -}}
{{- first $groups -}}
{{- end -}}
{{- end -}}

{{/*
A duration like 720h, 90m, 30s or 1h30m (or 0) as whole seconds. Anything else fails the render naming the setting. Call: include ... (list "<setting name>" "<value>").
*/}}
{{- define "selfservice-krateo.durationSeconds" -}}
{{- $name := index . 0 -}}
{{- $v := index . 1 | toString -}}
{{- if eq $v "0" -}}0
{{- else -}}
{{-   $parts := regexFindAll "[0-9]+[hms]" $v -1 -}}
{{-   if or (not $parts) (ne (join "" $parts) $v) -}}
{{-     fail (printf "%s must be 0 or a duration made of hours, minutes and seconds such as 720h, 90m or 1h30m" $name) -}}
{{-   end -}}
{{-   $total := 0 -}}
{{-   range $parts -}}
{{-     $n := int (trimSuffix "s" (trimSuffix "m" (trimSuffix "h" .))) -}}
{{-     if hasSuffix "h" . -}}{{- $total = add $total (mul $n 3600) -}}
{{-     else if hasSuffix "m" . -}}{{- $total = add $total (mul $n 60) -}}
{{-     else -}}{{- $total = add $total $n -}}{{- end -}}
{{-   end -}}
{{- $total -}}
{{- end -}}
{{- end -}}

{{/*
The instance name guard: a platform name that another customer already uses is refused at render. Called with
(list $ apiVersion kind namespace name), it reads the live object (a lookup; only its metadata is read, never its data) and fails when the
object carries Helm's marks meta.helm.sh/release-name or meta.helm.sh/release-namespace and either names another release. Nothing of the other
release goes into the message. Not refused: no live object (a first install, a CI render with no cluster), an object of this release, and an
object with neither mark (it is adopted, as before). A kind the cluster doesn't serve (no Alert CRD) has no object to find, so it isn't looked up.
*/}}
{{- define "selfservice-krateo.instanceNameGuard" -}}
{{- $root := index . 0 -}}
{{- $av := index . 1 -}}
{{- $o := dict -}}
{{- if or (not (contains "/" $av)) ($root.Capabilities.APIVersions.Has (printf "%s/%s" $av (index . 2))) -}}
{{-   $o = lookup $av (index . 2) (index . 3) (index . 4) -}}
{{- end -}}
{{- if $o -}}
{{-   $a := (($o.metadata | default dict).annotations) | default dict -}}
{{-   $rn := index $a "meta.helm.sh/release-name" | default "" -}}
{{-   $rns := index $a "meta.helm.sh/release-namespace" | default "" -}}
{{-   if or (and $rn (ne $rn $root.Release.Name)) (and $rns (ne $rns $root.Release.Namespace)) -}}
{{-     fail "instanceName is already used by another platform: choose another instanceName" -}}
{{-   end -}}
{{- end -}}
{{- end -}}

{{/*
LLM client key rotation, per tenant, automatic (docs/llm-key-rotation.md). External Secrets makes the NEXT key (a Password generator and an
ExternalSecret, refreshInterval from childKrateo.agents._rotationRefresh) into the staging Secret <cluster>-llm-client-next; the host Secret
<cluster>-llm-client, the one the child is synced from, stays the chart's own, so the child never holds a key the gateway has not accepted yet.
The state is read from the objects the previous render left, never from a counter and never from an annotation on the namespace:
  hash Secrets in the broker namespace: <cluster>-llm-client-key (slot a), <cluster>-llm-client-key-b (slot b), one entry each
  host Secret <cluster>-llm-client            the key the child holds (synced into it); its hash is the CURRENT slot
  staging Secret <cluster>-llm-client-next    the newest generated key (G)
One step per render (a render is the composition's reconcile, so a step takes one resync period):
  idle     G absent, or G is the key the child holds: nothing pending.
  stage    G exists, differs from the host key, and no slot holds its hash: the free slot takes hash(G). The child still holds the old key.
  promote  a slot already holds hash(G) (it was rendered by an earlier render, so the gateway has had it for a resync): the host Secret takes G, the
           child's synced copy follows, kagent rolls the agents. The old slot stays, stamped krateo.io/superseded-at with the time of this render.
  retire   the other slot is not current, G is not pending and superseded-at + graceWindow has passed: the slot is no longer rendered (deleted).
           A slot with no stamp that is not current (a staged key that never got used) is stamped first, then retired the same way.
  defer    G is pending but the other slot is an old key still inside its grace window: nothing is staged until it retires (an old key is never
           cut before its window ends; to cut it sooner, shorten llm-key-grace-window).
A hash is never replaced in place, except a slot nobody holds (a staged hash whose G was replaced by another generation before it was promoted).
The host Secret changes only to a key whose hash a slot held in the previous render. If the key the child holds matches neither slot the render
fails and replaces nothing. No render ever generates a key after the first one of an install: the next key is only ever made by External Secrets.
Sets on .Values.childKrateo.agents: clientKey (what the host Secret holds), _rotationHashes (hash Secrets to render: name, hash, supersededAt).
*/}}
{{- define "selfservice-krateo.llmKeyRotation" -}}
{{- $agents := .Values.childKrateo.agents -}}
{{- $c := include "selfservice-krateo.clusterName" . -}}
{{- $ns := .Release.Namespace -}}
{{- $brokerNs := $agents.parentBrokerNamespace -}}
{{- $inst := .Values.instanceName -}}
{{- $names := dict "a" (printf "%s-llm-client-key" $c) "b" (printf "%s-llm-client-key-b" $c) -}}
{{- /* The instance name guard (selfservice-krateo.instanceNameGuard) comes first. */ -}}
{{- range $slot, $n := $names -}}{{- include "selfservice-krateo.instanceNameGuard" (list $ "v1" "Secret" $brokerNs $n) -}}{{- end -}}
{{- $refreshS := int (include "selfservice-krateo.durationSeconds" (list "llm-key-refresh-interval" $agents._rotationRefresh)) -}}
{{- $graceS := int (include "selfservice-krateo.durationSeconds" (list "llm-key-grace-window" $agents._rotationGrace)) -}}
{{- if and (ne $refreshS 0) (lt $refreshS 60) -}}
{{-   fail "llm-key-refresh-interval is shorter than one minute: a key is promoted one resync after it is staged, so a shorter interval rotates faster than it can be adopted. Use 0 to rotate only on demand" -}}
{{- end -}}
{{- $hostKey := $agents.clientKey -}}
{{- $hostHash := printf "sha256:%s" ($hostKey | sha256sum) -}}
{{- $now := int64 (now | unixEpoch) -}}
{{/* An install has no earlier state: a stale hash Secret of a failed first install is overwritten by this render's key (applyPlatform). */}}
{{- $sec := dict "a" (ternary (lookup "v1" "Secret" $brokerNs (index $names "a")) "" .Release.IsUpgrade) "b" (ternary (lookup "v1" "Secret" $brokerNs (index $names "b")) "" .Release.IsUpgrade) -}}
{{- $hashOf := dict "a" "" "b" "" -}}
{{- $supOf := dict "a" "" "b" "" -}}
{{- range $slot, $s := $sec -}}
{{-   if $s -}}
{{-     $entry := index ($s.data | default dict) $inst | default "" | b64dec -}}
{{-     if not $entry -}}{{- fail "a hash Secret of the LLM gateway has no entry for this composition" -}}{{- end -}}
{{-     $_ := set $hashOf $slot ((fromJson $entry).keyHash | default "") -}}
{{-     $_ := set $supOf $slot (index (($s.metadata | default dict).annotations | default dict) "krateo.io/superseded-at" | default "") -}}
{{-   end -}}
{{- end -}}
{{- $cur := "a" -}}
{{- if or (index $hashOf "a") (index $hashOf "b") -}}
{{-   if eq (index $hashOf "a") $hostHash -}}{{- $cur = "a" -}}
{{-   else if eq (index $hashOf "b") $hostHash -}}{{- $cur = "b" -}}
{{-   else -}}{{- fail "LLM key rotation: the key in the host LLM client Secret of this release matches neither hash Secret of the gateway. A render replaces neither: the key the child holds would not be accepted by the gateway. A person has to decide which one is right" -}}
{{-   end -}}
{{- end -}}
{{- $oth := ternary "b" "a" (eq $cur "a") -}}
{{- $othHash := index $hashOf $oth -}}
{{- $othSup := index $supOf $oth -}}
{{/* A stamp from the future (a clock that moved back) counts as now: the window never starts later than the render that reads it. */}}
{{- $othSupAt := 0 -}}
{{- if $othSup -}}{{- $othSupAt = min (int64 $othSup) $now -}}{{- end -}}
{{/* G, the newest generated key; a value that is not a 48-character key is ignored, like an absent one. */}}
{{- $g := "" -}}
{{- with (lookup "v1" "Secret" $ns (printf "%s-llm-client-next" $c)) -}}{{- $g = index (.data | default dict) "apiKey" | default "" | b64dec -}}{{- end -}}
{{- if lt (len $g) 32 -}}{{- $g = "" -}}{{- end -}}
{{- $gHash := "" -}}
{{- if $g -}}{{- $gHash = printf "sha256:%s" ($g | sha256sum) -}}{{- end -}}
{{- $out := list -}}
{{- if and $g (ne $gHash $hostHash) -}}
{{-   if eq $othHash $gHash -}}
{{/*    promote */}}
{{-     $_ := set $agents "clientKey" $g -}}
{{-     $out = list (dict "name" (index $names $oth) "hash" $gHash "sup" "") (dict "name" (index $names $cur) "hash" $hostHash "sup" (toString $now)) -}}
{{-   else if and $othHash $othSup (lt $now (add $othSupAt $graceS)) -}}
{{/*    defer: the other slot is an old key inside its grace window */}}
{{-     $out = list (dict "name" (index $names $cur) "hash" $hostHash "sup" "") (dict "name" (index $names $oth) "hash" $othHash "sup" $othSup) -}}
{{-   else -}}
{{/*    stage */}}
{{-     $out = list (dict "name" (index $names $cur) "hash" $hostHash "sup" "") (dict "name" (index $names $oth) "hash" $gHash "sup" "") -}}
{{-   end -}}
{{- else -}}
{{-   $out = list (dict "name" (index $names $cur) "hash" $hostHash "sup" "") -}}
{{-   if $othHash -}}
{{-     $sup := ternary (toString $othSup) (toString $now) (ne $othSup "") -}}
{{-     if lt $now (add (ternary $othSupAt $now (ne $othSup "")) $graceS) -}}
{{-       $out = append $out (dict "name" (index $names $oth) "hash" $othHash "sup" $sup) -}}
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- $_ := set $agents "_rotationHashes" $out -}}
{{- end -}}

{{/*
"true" when the cluster's Alert CRD (alerts.observability.krateo.io) declares spec.maintenancePolicy in a SERVED version, else empty.
The field exists from alert-provider CRD chart 0.2.98; an older CRD would prune it silently and a controller comparing desired and live
state would see a permanent difference, so the Alerts carry it only where the CRD declares it. With no cluster (helm template, CI) the lookup
answers nothing and the answer is empty: the render is what it was before the field existed.
The CRD list is read as a COLLECTION and filtered by name here, like the other CRD read in this chart (_child-admin.tpl): chart-inspector
grants a collection read get/list/watch in every case (see vcluster.yaml for named reads).
It lists every CRD of the cluster (each with its whole schema): call it once per render and reuse the result.
*/}}
{{- define "selfservice-krateo.alertDeclaresMaintenancePolicy" -}}
{{- $declares := false -}}
{{- range $crd := (lookup "apiextensions.k8s.io/v1" "CustomResourceDefinition" "" "").items | default list -}}
{{-   if eq $crd.metadata.name "alerts.observability.krateo.io" -}}
{{-     range $v := (dig "spec" "versions" list $crd) -}}
{{-       if and $v.served (hasKey (dig "schema" "openAPIV3Schema" "properties" "spec" "properties" dict $v) "maintenancePolicy") -}}{{- $declares = true -}}{{- end -}}
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- if $declares -}}true{{- end -}}
{{- end -}}

{{/*
The Keystone image of the federation release: ONE source, the child-sso-federation chart the profile pins, which names the image
(mod_auth_openidc included) it was proven with. childKrateo.ssoFederation.keystoneImage is empty by default and then nothing is
passed (this helper returns ""). Set it only to replace that image on purpose, and then with a digest: a value without @sha256:<64 hex>
is refused, naming the key. Returns the line "keystoneImage: <ref>\n" for the release values, or nothing. Both modes.
*/}}
{{- define "selfservice-krateo.keystoneImageLine" -}}
{{- $v := (.Values.childKrateo.ssoFederation.keystoneImage | default "") | toString | trim -}}
{{- if $v -}}
{{-   if not (regexMatch "^[A-Za-z0-9./_:-]+@sha256:[0-9a-f]{64}$" $v) -}}
{{-     fail "childKrateo.ssoFederation.keystoneImage must carry a digest (name@sha256:<64 hex>): empty means the image the pinned child-sso-federation chart names, and a replacement must be pinned exactly" -}}
{{-   end -}}
{{ printf "keystoneImage: %s\n" ($v | quote) }}
{{- end -}}
{{- end -}}

{{/*
"true" when this customer is listed, else empty. Called as (list $ <the "entries" of selfservice-krateo.tenantList called with "withUid" for the platform key
llm-external-models-tenants or llm-external-speech-tenants> "<uid of the customer's namespace, or empty when it is not known>"). An entry is <owner>.<instance> (any namespace of that name) or
<owner>.<instance>/<namespace uid> (the entry is bound to one namespace: it lists the customer only while its namespace has that UID). An entry with a UID never lists a customer whose namespace UID is not known (a render without a cluster, lookups that do not answer). The
entry is parsed by selfservice-krateo.tenantList, which refuses a malformed one by its position, never by its text.
*/}}
{{- define "selfservice-krateo.llmListed" -}}
{{- $name := include "selfservice-krateo.tenantName" (index . 0) -}}
{{- $uid := index . 2 -}}
{{- $listed := "" -}}
{{- range $e := (index . 1) -}}
{{-   if and (eq $e.name $name) (or (not $e.uid) (and $uid (eq $e.uid $uid))) -}}
{{-     $listed = "true" -}}
{{-   end -}}
{{- end -}}
{{- $listed -}}
{{- end -}}

{{/*
The permissions a customer's LLM client key carries for outside models and outside speech, and the identity they are matched on, as ONE JSON object
that both the key's metadata (the hash Secret, templates/vcluster.yaml) and the ConfigMap <namespace>-<cluster>-llm-permissions are built from, so the two
always say the same. Fields appear only when they hold something:
  tenantUid       the UID of the customer's namespace on this platform (lookup of the Namespace). An upgrade that cannot read the namespace stops the render
                  (the lookups are not answering; an empty UID is never written). A render without a cluster (install, helm template) leaves the field out.
  externalModels  "allowed" when the customer is listed (selfservice-krateo.llmListed) in the platform key llm-external-models-tenants, else absent
  externalSpeech  "allowed" when the customer is listed in the platform key llm-external-speech-tenants, else absent
The switches are platform keys of krateo-system/selfservice-platform (comma-separated <owner>.<instance>, parsed like agents-tenants), never a field of the
customer's own object. Not listed, or the key absent: not allowed.
*/}}
{{- define "selfservice-krateo.llmPermissions" -}}
{{- $p := dict -}}
{{- with (lookup "v1" "ConfigMap" (include "selfservice-krateo.brokerNamespace" .) "selfservice-platform") -}}
{{-   $p = .data | default dict -}}
{{- end -}}
{{- $out := dict -}}
{{- $uid := "" -}}
{{- with (lookup "v1" "Namespace" "" .Release.Namespace) -}}
{{-   $uid = .metadata.uid | default "" -}}
{{- end -}}
{{- if $uid -}}
{{-   $_ := set $out "tenantUid" $uid -}}
{{- else if .Release.IsUpgrade -}}
{{-   fail "refusing to render the LLM client key's permissions: this is an upgrade and this customer's namespace cannot be read, so its UID is unknown and lookups are not answering. The next resync renders again." -}}
{{- end -}}
{{- if include "selfservice-krateo.llmListed" (list . (include "selfservice-krateo.tenantList" (list . $p "llm-external-models-tenants" "withUid") | fromJson).entries $uid) -}}
{{-   $_ := set $out "externalModels" "allowed" -}}
{{- end -}}
{{- if include "selfservice-krateo.llmListed" (list . (include "selfservice-krateo.tenantList" (list . $p "llm-external-speech-tenants" "withUid") | fromJson).entries $uid) -}}
{{-   $_ := set $out "externalSpeech" "allowed" -}}
{{- end -}}
{{- $out | toJson -}}
{{- end -}}

{{/* The namespace the per-customer permissions ConfigMaps go to: the platform key llm-permissions-namespace, one DNS label; empty (key absent) = none rendered. */}}
{{- define "selfservice-krateo.llmPermissionsNamespace" -}}
{{- $p := dict -}}
{{- with (lookup "v1" "ConfigMap" (include "selfservice-krateo.brokerNamespace" .) "selfservice-platform") -}}
{{-   $p = .data | default dict -}}
{{- end -}}
{{- $v := include "selfservice-krateo.platformKey" (list . $p "llm-permissions-namespace") | trim -}}
{{- if and $v (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $v)) -}}
{{-   fail "selfservice-platform key llm-permissions-namespace must be one namespace name: lower-case letters, digits and -" -}}
{{- end -}}
{{- $v -}}
{{- end -}}

{{/*
"true" when the namespace for the permissions ConfigMaps (selfservice-krateo.llmPermissionsNamespace) is KNOWN to be missing, else empty. Known means that
lookups answer (the namespace of this release can be read) and the named namespace cannot be. Without an answering cluster (helm template, a CI render,
lookups that do not work) nothing is known: empty, and the ConfigMap is rendered as before. The key's permissions (the hash Secret's metadata) do not
depend on it; the ConfigMap appears on the first render after the namespace exists.
*/}}
{{- define "selfservice-krateo.llmPermissionsNamespaceMissing" -}}
{{- $ns := include "selfservice-krateo.llmPermissionsNamespace" . -}}
{{- if and $ns (lookup "v1" "Namespace" "" .Release.Namespace) (not (lookup "v1" "Namespace" "" $ns)) -}}true{{- end -}}
{{- end -}}

{{/*
assistantsNeedGateway: takes the finished child installer values (a YAML string) and stops the render when they do not parse as YAML, when features.coreAgents
is on with features.agentGateway off, or when the kagent controller's auth mode is present and is not trusted-proxy. The auth mode is checked whatever the
assistants' switch says: no other mode is right on a customer platform. Nothing is printed back from the values.
*/}}
{{- define "selfservice-krateo.assistantsNeedGateway" -}}
{{- $iv := . | fromYaml -}}
{{- if hasKey $iv "Error" -}}
{{-   fail "the child installer values do not parse as YAML" -}}
{{- end -}}
{{- if and (dig "features" "coreAgents" false $iv) (not (dig "features" "agentGateway" false $iv)) -}}
{{-   fail "assistants need the agent gateway: features.coreAgents is on in the child installer values while features.agentGateway is off" -}}
{{- end -}}
{{- $mode := dig "componentValues" "kagent" "kagentapp" "controller" "auth" "mode" "" $iv -}}
{{- if and $mode (ne $mode "trusted-proxy") -}}
{{-   fail "componentValues.kagent.kagentapp.controller.auth.mode must be trusted-proxy when the assistants' gateway is used" -}}
{{- end -}}
{{- end -}}

{{/*
selfservice-krateo.addUnsetPath: takes (list <child installer values as a YAML string> <path>) and returns the string with <path> in the
installer's top-level componentValuesUnset list, so the installer writes an explicit null for it on the customer's Installer object (it is
applied as a merge patch, where an omitted key is kept: a key this chart stopped writing would stay on the customer for ever). <path> is
dotted and relative to componentValues, as the installer reads it (0.3.973 and later; templates/_helpers.tpl inst.componentValuesPatch).
An existing block list is extended, never replaced, and a path that is already in it is not written twice. A list written in flow form
is refused: nothing in this chart writes one, and guessing would drop an entry.
*/}}
{{- define "selfservice-krateo.addUnsetPath" -}}
{{- $v := index . 0 -}}
{{- $path := index . 1 -}}
{{- if and (contains "\ncomponentValuesUnset:" (printf "\n%s" $v)) (contains (printf "\n  - %s\n" $path) (printf "%s\n" $v)) -}}
{{-   $v -}}
{{- else if contains "\ncomponentValuesUnset:\n" (printf "\n%s" $v) -}}
{{-   replace "\ncomponentValuesUnset:\n" (printf "\ncomponentValuesUnset:\n  - %s\n" $path) (printf "\n%s" $v) | trimPrefix "\n" -}}
{{- else if contains "\ncomponentValuesUnset:" (printf "\n%s" $v) -}}
{{-   fail "componentValuesUnset in the child installer values is not a block list: this chart cannot extend it safely" -}}
{{- else -}}
{{-   printf "%s\ncomponentValuesUnset:\n  - %s\n" ($v | trimSuffix "\n") $path -}}
{{- end -}}
{{- end -}}

{{/*
Instance names that are host names of the platform itself are refused to a new instance: an instance takes <instanceName>.<domain> and
*.<instanceName>.<domain>. The list is the platform key reserved-host-names (comma separated host labels); absent or empty, the default below
stands: the hosts of the platform's own components, www, mail and api. A value replaces the default. The name is compared with each entry as a
whole, in lower case. An instance whose own Gateway (the one this release created: its name and Helm's release marks) already serves its host
name is not refused. The Gateway is read only for a reserved name, and only in the release namespace.
*/}}
{{- define "selfservice-krateo.hostNameGuard" -}}
{{- $root := . -}}
{{- $p := dict -}}
{{- with (lookup "v1" "ConfigMap" (include "selfservice-krateo.brokerNamespace" $root) "selfservice-platform") -}}
{{-   $p = .data | default dict -}}
{{- end -}}
{{- $list := include "selfservice-krateo.platformKey" (list $root $p "reserved-host-names") | default "authn,snowplow,sse,krateo-sse-proxy,frontend,portal,grafana,keycloak,keycloak-service,identity-lifecycle-intake,krateo-agent-gateway,llm,www,mail,api" -}}
{{- $reserved := false -}}
{{- range splitList "," $list -}}
{{-   $r := trim . -}}
{{-   if $r -}}
{{-     if not (regexMatch "^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$" $r) -}}
{{-       fail "selfservice-platform key reserved-host-names must be a comma separated list of host labels: lower-case letters, digits and -" -}}
{{-     end -}}
{{-     if eq $r (lower $root.Values.instanceName) -}}{{- $reserved = true -}}{{- end -}}
{{-   end -}}
{{- end -}}
{{- if $reserved -}}
{{-   $holds := false -}}
{{-   $ns := $root.Release.Namespace -}}
{{-   $base := include "selfservice-krateo.portalHost" $root | lower -}}
{{-   range (lookup "gateway.networking.k8s.io/v1" "Gateway" $ns "").items | default list -}}
{{-     $marks := .metadata.annotations | default dict -}}
{{-     if and (eq .metadata.name (include "selfservice-krateo.edgeGateway" $root)) (eq (index $marks "meta.helm.sh/release-name" | default "") $root.Release.Name) (eq (index $marks "meta.helm.sh/release-namespace" | default "") $ns) -}}
{{-       range ((.spec | default dict).listeners | default list) -}}
{{-         if eq (lower (.hostname | default "")) $base -}}{{- $holds = true -}}{{- end -}}
{{-       end -}}
{{-     end -}}
{{-   end -}}
{{-   if not $holds -}}
{{-     fail "an instance whose host name is already in use on the platform is refused: the platform reserves this instanceName, choose another one" -}}
{{-   end -}}
{{- end -}}
{{- end -}}

{{/*
User names, the same limits as values.schema.json (which only acts when an order is written). Takes the name.
checkNameLength: at most 255 characters, no control character, no line break.
checkAccountName: a name that becomes an account, limited to what Keycloak accepts in a user name by default
(UsernameProhibitedCharactersValidator): no white space, no control character and none of <>&"'$%!#?§,;:*~/\|^=[]{}()`.
Letters of any alphabet, digits, "." "_" "-" "+" and "@" (e-mail addresses) pass. An empty name is checked elsewhere.
*/}}
{{- define "selfservice-krateo.checkNameLength" -}}
{{- if not (regexMatch "^[^\\x00-\\x1f\\x7f-\\x{9f}\\x{2028}\\x{2029}]{0,255}$" (toString .)) -}}
{{-   fail "childAdmin.username: at most 255 characters, without control characters and line breaks" -}}
{{- end -}}
{{- end -}}

{{- define "selfservice-krateo.checkAccountName" -}}
{{- if not (regexMatch "^[^<>&\"'$%!#?§,;:*~/\\\\|^=\\[\\]{}()`\\x00-\\x20\\x7f-\\x{a0}\\x{1680}\\x{180e}\\x{2000}-\\x{200a}\\x{2028}\\x{2029}\\x{202f}\\x{205f}\\x{3000}]{0,255}$" (toString .)) -}}
{{-   fail "a user name that becomes an account (childKrateo.ssoFederation.username, the namespace annotation krateo.io/tenant-username or childAdmin.username) takes at most 255 characters, without white space, control characters and <>&\"'$%!#?§,;:*~/\\|^=[]{}()`" -}}
{{- end -}}
{{- end -}}

{{/*
Group and project of the federation, the same limits as values.schema.json: Keycloak keeps a group name of up to 255 characters, Keystone takes a
project name of 1 to 64 characters that is not all blank (keystone/resource/schema.py). Neither takes a control character or a line break here.
*/}}
{{- define "selfservice-krateo.checkGroupName" -}}
{{- if not (regexMatch "^([^\\x00-\\x1f\\x7f-\\x{9f}\\x{2028}\\x{2029}]*[^ \\x00-\\x1f\\x7f-\\x{9f}\\x{2028}\\x{2029}][^\\x00-\\x1f\\x7f-\\x{9f}\\x{2028}\\x{2029}]*)?$" (toString .)) -}}
{{-   fail "childKrateo.ssoFederation.adminGroup: not blank, without control characters and line breaks" -}}
{{- end -}}
{{- if gt (len (splitList "" (toString .))) 255 -}}
{{-   fail "childKrateo.ssoFederation.adminGroup: at most 255 characters" -}}
{{- end -}}
{{- end -}}

{{- define "selfservice-krateo.checkProjectName" -}}
{{- if not (regexMatch "^([^\\x00-\\x1f\\x7f-\\x{9f}\\x{2028}\\x{2029}]*[^ \\x00-\\x1f\\x7f-\\x{9f}\\x{2028}\\x{2029}][^\\x00-\\x1f\\x7f-\\x{9f}\\x{2028}\\x{2029}]*)?$" (toString .)) -}}
{{-   fail "childKrateo.ssoFederation.openstackProject: not blank, without control characters and line breaks" -}}
{{- end -}}
{{- if gt (len (splitList "" (toString .))) 64 -}}
{{-   fail "childKrateo.ssoFederation.openstackProject: at most 64 characters" -}}
{{- end -}}
{{- end -}}

{{/*
The Git server(s) the token of a customer's git-provider-credentials is for: the platform key git-provider-server-host of the ConfigMap selfservice-platform
(read through selfservice-krateo.platformKey; a platform key, never a tenant field). Exact host names separated by commas with no spaces, lower case, a port
only when it is not the default, no wildcard; absent or empty means github.com. Anything else stops the render with a fixed text that does not repeat the
value. It is written as the annotation git.krateo.io/server-host on the ExternalSecret's target (templates/vcluster.yaml). The git-provider-token chart
writes its own serverHost on the parent's token Secret and refuses to render when it differs from this key, so the two cannot differ unnoticed.
Called with (list <root> <the ConfigMap's data>).
*/}}
{{- define "selfservice-krateo.gitServerHost" -}}
{{- $v := include "selfservice-krateo.platformKey" (list (index . 0) (index . 1) "git-provider-server-host") | trim -}}
{{- if not $v -}}github.com
{{- else if include "selfservice-krateo.isGitHostList" $v -}}{{ $v }}
{{- else -}}{{- fail "selfservice-platform key git-provider-server-host must be exact host names separated by commas with no spaces, lower case, a port only when it is not the default, and no wildcard (for example github.com or git.example.org,git.example.org:8443); it is the Git server the token is for" -}}
{{- end -}}
{{- end -}}

{{/* "true" when the text is one or more exact Git host names in the form selfservice-krateo.gitServerHost describes, else empty. */}}
{{- define "selfservice-krateo.isGitHostList" -}}
{{- if regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*(:[0-9]{1,5})?(,[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*(:[0-9]{1,5})?)*$" . -}}true{{- end -}}
{{- end -}}

{{/*
Where this customer's Git credential comes from. A customer has ONE source at any time. Returns JSON {source, offered, serverHost}:
  source "connection"  the customer's own connection (a release of the git-connection chart in krateo-system): the ClusterSecretStore
                       git-connection-<host namespace> and the Secret git-connection-<host namespace>-token, always these two names.
         "platform"    no connection now or before: the platform keys git-provider-token-store and git-provider-token-secret, when set.
         "none"        there was a connection and it was removed: no credential, unless the customer is named in the platform key
                       git-provider-token-after-disconnect (then "platform").
  offered              the platform offers connections, or this customer has or had one: the mapping into the customer's platform is then
                       always there, so connecting and disconnecting never change the vcluster configuration.
What is read, all of it ConfigMaps of krateo-system, which no customer can write:
  git-connection-<host namespace>               the connection. It is there as long as the connection is, whatever its state (also Lost and
                                                Unverified), and goes with it. Its keys store and secret must be exactly the two names above
                                                (or both empty, before the first token): anything else stops the render. So one customer's
                                                object can never name another customer's store, whoever wrote it.
  git-connection-record-<host namespace>-<uid>  written when a connection is proven, before its first token, and kept when it is removed
                                                (helm.sh/resource-policy: keep). It is how a removed connection differs from none ever. The
                                                first 8 characters of the namespace's UID are part of the name: a namespace made again under
                                                the same name is another customer.
  git-connection-platform                       the platform offers connections; key serverHost (absent = github.com).
With a record the connection's names are used even while its store is empty: a proven connection waits for its token, it does not fall back.

What `lookup` can tell apart: a refused read (403) and any other API error stop the render by themselves. A missing object and a render without a
cluster (helm template) both answer nothing. So:
  - without a cluster there is no platform either (selfservice-krateo.onPlatform): the source is "platform" with no keys, and nothing is rendered;
  - on a platform the ConfigMaps are read as ONE list, and that list must hold the ConfigMap that made this a platform. If it does not, the
    list did not answer and the render stops; "removed" and "never there" are only ever concluded from a list that did;
  - a record exists but the namespace's UID cannot be read: the render stops, it is not known whose record it is.
A render that stops changes nothing: the last release stays as it is. The list is a collection read on purpose, a collection read is read-only.
*/}}
{{- define "selfservice-krateo.gitSource" -}}
{{- $out := dict "source" "platform" "offered" false "serverHost" "github.com" -}}
{{- if include "selfservice-krateo.onPlatform" . -}}
{{-   $ns := .Release.Namespace -}}
{{-   $base := printf "git-connection-%s" $ns -}}
{{-   $recordForm := printf "^git-connection-record-%s-[^-]{8}$" (regexQuoteMeta $ns) -}}
{{-   $answered := false -}}
{{-   $platform := dict -}}
{{-   $offer := dict -}}
{{-   $conn := dict -}}
{{-   $records := list -}}
{{-   range (lookup "v1" "ConfigMap" "krateo-system" "").items | default list -}}
{{-     $name := .metadata.name -}}
{{-     if has $name (list "selfservice-platform" "tenant-onboarding") -}}{{- $answered = true -}}{{- end -}}
{{-     if eq $name "selfservice-platform" -}}{{- $platform = .data | default dict -}}{{- end -}}
{{-     if eq $name "git-connection-platform" -}}{{- $offer = dict "data" (.data | default dict) -}}{{- end -}}
{{-     if eq $name $base -}}{{- $conn = dict "data" (.data | default dict) -}}{{- end -}}
{{-     if regexMatch $recordForm $name -}}{{- $records = append $records $name -}}{{- end -}}
{{-   end -}}
{{-   if not $answered -}}
{{-     fail "the customer's Git connection cannot be read: the list of ConfigMaps in krateo-system does not hold the platform's own ConfigMap, so it did not answer and a missing connection proves nothing. Nothing is changed; the next pass renders again." -}}
{{-   end -}}
{{-   $had := false -}}
{{-   if $records -}}
{{-     $uid := dig "metadata" "uid" "" (lookup "v1" "Namespace" "" $ns) -}}
{{-     if not $uid -}}
{{-       fail "the customer's Git connection cannot be read: there is a record of a connection, but this customer's namespace cannot be read, so it is not known whether the record is theirs. Nothing is changed; the next pass renders again." -}}
{{-     end -}}
{{-     $had = has (printf "git-connection-record-%s-%s" $ns (trunc 8 $uid)) $records -}}
{{-   end -}}
{{-   $_ := set $out "offered" (or (not (empty $offer)) (not (empty $conn)) $had) -}}
{{-   $excepted := has (include "selfservice-krateo.tenantName" .) (include "selfservice-krateo.tenantList" (list . $platform "git-provider-token-after-disconnect") | fromJson).tenants -}}
{{-   if $conn -}}
{{-     $store := $conn.data.store | default "" | toString -}}
{{-     $secret := $conn.data.secret | default "" | toString -}}
{{-     if and (or $store $secret) (not (and (eq $store $base) (eq $secret (printf "%s-token" $base)))) -}}
{{-       fail "the ConfigMap of this customer's Git connection names a store or a Secret that is not the one of this customer: both names must be those the git-connection chart writes for this namespace, or both empty. Nothing is changed until it is corrected." -}}
{{-     end -}}
{{-     if or $store $had -}}{{- $_ := set $out "source" "connection" -}}{{- end -}}
{{-   else if and $had (not $excepted) -}}
{{-     $_ := set $out "source" "none" -}}
{{-   end -}}
{{-   if eq $out.source "connection" -}}
{{-     if not $offer -}}
{{-       fail "this customer has a Git connection, but the ConfigMap git-connection-platform in krateo-system is missing, so the Git server the credential is for is not known. Nothing is changed until it is there again." -}}
{{-     end -}}
{{-     $host := $offer.data.serverHost | default "github.com" | toString -}}
{{-     if not (include "selfservice-krateo.isGitHostList" $host) -}}
{{-       fail "key serverHost of the ConfigMap git-connection-platform must be exact host names separated by commas with no spaces, lower case, a port only when it is not the default, and no wildcard; it is the Git server the credential is for" -}}
{{-     end -}}
{{-     $_ := set $out "serverHost" $host -}}
{{-   end -}}
{{- end -}}
{{- $out | toJson -}}
{{- end -}}

{{/*
What the customer's status says about the platform's Git login, in one of four fixed texts (annotation krateo.io/git-login on the portal
route; docs/child-composition-status.md). Empty when the platform hands out no login and the customer has no connection of their own.
The same answer the ExternalSecret in vcluster.yaml follows: the source first, then the list.
*/}}
{{- define "selfservice-krateo.gitLogin" -}}
{{- $source := (include "selfservice-krateo.gitSource" . | fromJson).source -}}
{{- if eq $source "connection" -}}
own Git connection
{{- else -}}
{{-   with (lookup "v1" "ConfigMap" (include "selfservice-krateo.brokerNamespace" .) "selfservice-platform") -}}
{{-     if include "selfservice-krateo.platformKey" (list $ .data "git-provider-token-store") | trim -}}
{{-       if eq $source "none" -}}
removed after a disconnect
{{-       else if has (include "selfservice-krateo.tenantName" $) (include "selfservice-krateo.tenantList" (list $ .data "git-provider-token-tenants") | fromJson).tenants -}}
handed over
{{-       else -}}
not named in git-provider-token-tenants
{{-       end -}}
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- end -}}
