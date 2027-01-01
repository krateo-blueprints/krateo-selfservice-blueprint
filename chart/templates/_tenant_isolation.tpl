{{/*
The two halves of the tenant-isolation policy, and the assistants' targets (docs/child-assistants-network.md).

Both halves are used by networkpolicy.yaml. With the assistants on, the single every-pod policy there is split
so that the targets below can be left out of its INGRESS half only: NetworkPolicies add up, so a pod
the every-pod ingress rule selects can never be narrowed by another policy. The rules are the same text
as before, in one place, so the two uses cannot drift. Called with a dict: ctx (the root), ti, full, edge,
inExcept, outExcept.
*/}}
{{- define "selfservice-krateo.isolationIngress" -}}
{{- $ctx := .ctx }}{{- $ti := .ti }}{{- $full := .full }}{{- $edge := .edge }}{{- $inExcept := .inExcept -}}
# This child's own pods (control plane <-> synced workloads, in-namespace edge).
- from:
    - podSelector: {}
# Parent control-plane / platform namespaces.
{{- with $ti.allowedNamespaces }}
- from:
    {{- range . }}
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: {{ . | quote }}
    {{- end }}
{{- end }}
{{- if and $full (not $edge) }}
# Non-pod sources: internet clients, LoadBalancer traffic, health checks. Without a tenant edge only: with one,
# visitors are admitted by the <instance>-edge-ingress policy below, because an ipBlock never selects a node and
# load balancer traffic can arrive with a node's address (a Cilium cluster), so this rule would not admit it.
- from:
    - ipBlock:
        cidr: 0.0.0.0/0
        except:
          {{- include "selfservice-krateo.yaml" $inExcept | nindent 10 }}
{{- end }}
{{- end -}}

{{- define "selfservice-krateo.isolationEgress" -}}
{{- $ctx := .ctx }}{{- $ti := .ti }}{{- $full := .full }}{{- $outExcept := .outExcept -}}
- to:
    - podSelector: {}
# Cluster DNS: the kube-dns pods, plus the DNS addresses themselves. With NodeLocal
# DNSCache (GKE, or any cluster that runs it) the kube-dns IP is answered by a host-network cache on the node,
# without DNAT, so the pod selector alone never matches and every lookup times out.
# nodeResolverCIDRs is the upstream of each child's CoreDNS.
- to:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: kube-system
    {{- range (concat ($ti.dnsCIDRs | default list) ($ti.nodeResolverCIDRs | default list)) }}
    - ipBlock:
        cidr: {{ . | quote }}
    {{- end }}
  ports:
    - protocol: UDP
      port: 53
    - protocol: TCP
      port: 53
# The parent gateway: the LLM broker and the parent's public hostnames.
{{- with $ti.parentGateway }}
- to:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: {{ .namespace | quote }}
      podSelector:
        matchExpressions:
          - key: gateway.networking.k8s.io/gateway-name
            operator: In
            values:
              {{- range .name }}
              - {{ . | quote }}
              {{- end }}
{{- end }}
{{- if and $ctx.Values.childKrateo.ingress.domain $ti.edgeControlPlane }}
# The tenant's own edge Gateway (ingress.domain set) runs its proxy in this namespace; it
# takes its configuration over xDS from the agentgateway controller in the parent. Only
# those controller pods, only on the xDS port.
{{- with $ti.edgeControlPlane }}
- to:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: {{ .namespace | quote }}
      podSelector:
        matchLabels:
          {{- include "selfservice-krateo.yaml" .podLabels | nindent 10 }}
  ports:
    - protocol: TCP
      port: {{ .port }}
{{- end }}
{{- end }}
# The internet, never other tenants, parent internals or node ports, and only on the listed
# TCP ports: HTTPS by default, so a public trial can't send mail, scan other ports or reach
# most mining pools from the platform's addresses. An empty list allows every port.
- to:
    - ipBlock:
        cidr: 0.0.0.0/0
        except:
          {{- include "selfservice-krateo.yaml" $outExcept | nindent 10 }}
  {{- with $ti.internetEgressTCPPorts }}
  ports:
    {{- range . }}
    - protocol: TCP
      port: {{ . }}
    {{- end }}
  {{- end }}
{{- end -}}

{{/*
The assistants' tool servers and their database: the pods that only the agent gateway and the kagent controller may
reach. Their labels and ports are those of the charts the child installer pins, recorded in chart/ci/assistants-tool-servers.yaml
(hack/gen-assistants-tool-servers.py); hack/check-assistants-tool-servers.sh fails when one is not in this list. ONE list
drives the carve-out of the every-pod policy AND the policy of each target, so a target cannot be left out of the first
without having the second. tests/assistants_network_test.yaml pins the list.
  policy     the policy's name (<cluster>-<policy>-ingress)
  podLabels  the target's pod labels. app.kubernetes.io/name is required; a second label, app.kubernetes.io/component,
             narrows it to one component of that chart (the database of kagent).
  port       the one port its callers use
  from       gateway: the agent gateway's proxy pods; controller: the kagent controller. Both are pods of this child that
             the syncer created, so each is also matched on vcluster.loft.sh/managed-by and vcluster.loft.sh/namespace
             (the syncer writes both; a tenant cannot set them).
A pod that has ANY label name below is selected by its target policy, whichever namespace of the child it is in: the
carve-out and the policy select the same pods, so no pod is ever left selected by no ingress policy (that is open).
Port 8085 (the tool server's metrics) is deliberately not listed: nothing needs it, and whoever does adds a named source.
*/}}
{{- define "selfservice-krateo.assistantTargets" -}}
targets:
  - policy: kagent-tools
    podLabels:
      app.kubernetes.io/name: kagent-tools
    port: 8084
    from: [gateway, controller]
  - policy: clickhouse-mcp-server
    podLabels:
      app.kubernetes.io/name: clickhouse-mcp-server
    port: 8000
    from: [gateway, controller]
  - policy: repo-mcp-server
    podLabels:
      app.kubernetes.io/name: repo-mcp-server
    port: 8080
    from: [gateway, controller]
  - policy: config-refs-mcp-server
    podLabels:
      app.kubernetes.io/name: config-refs-mcp-server
    port: 8080
    from: [gateway, controller]
  - policy: agentiko-portal
    podLabels:
      app.kubernetes.io/name: agentiko-portal
    port: 8080
    from: [gateway, controller]
  - policy: core-provider-chart-gate-mcp-server
    podLabels:
      app.kubernetes.io/name: core-provider-chart-gate-mcp-server
    port: 8080
    from: [gateway, controller]
  - policy: structure-graph-mcp-server
    podLabels:
      app.kubernetes.io/name: structure-graph-mcp-server
    port: 8080
    from: [gateway, controller]
  - policy: web-search-mcp-server
    podLabels:
      app.kubernetes.io/name: web-search-mcp-server
    port: 8080
    from: [gateway, controller]
  - policy: kagent-database
    podLabels:
      app.kubernetes.io/name: kagentapp
      app.kubernetes.io/component: database
    port: 5432
    from: [controller]
  - policy: kagent-controller
    podLabels:
      app.kubernetes.io/name: kagentapp
      app.kubernetes.io/component: controller
    port: 8083
    from: [gateway, agents]
  - policy: kagent-ui
    podLabels:
      app.kubernetes.io/name: kagentapp
      app.kubernetes.io/component: ui
    from: []
  - policy: kagent-agents
    podLabels:
      app.kubernetes.io/part-of: kagent
      app.kubernetes.io/managed-by: kagent
    port: 8080
    from: [controller, gateway]
{{- end -}}

{{/* The names the every-pod ingress policies leave out, as JSON: names (a target that is a whole chart's pods), groups (name -> the components
     of that chart that have a rule), and the two labels that mark the pods kagent creates for the assistants (agent). */}}
{{- define "selfservice-krateo.assistantClasses" -}}
{{- $names := list -}}
{{- $groups := dict -}}
{{- $agent := dict -}}
{{- range (include "selfservice-krateo.assistantTargets" . | include "selfservice-krateo.parsed" | fromYaml).targets -}}
{{-   $l := .podLabels -}}
{{-   if hasKey $l "app.kubernetes.io/part-of" -}}
{{-     if $agent -}}{{- fail "assistantTargets: more than one entry selects by app.kubernetes.io/part-of" -}}{{- end -}}
{{-     $agent = dict "partOf" (index $l "app.kubernetes.io/part-of") "managedBy" (index $l "app.kubernetes.io/managed-by") -}}
{{-   else if hasKey $l "app.kubernetes.io/component" -}}
{{-     $n := index $l "app.kubernetes.io/name" -}}
{{-     $_ := set $groups $n (append (get $groups $n | default list) (index $l "app.kubernetes.io/component")) -}}
{{-   else -}}
{{-     $names = append $names (index $l "app.kubernetes.io/name") -}}
{{-   end -}}
{{- end -}}
{{- if not $agent -}}{{- fail "assistantTargets: no entry for the assistants' own pods (app.kubernetes.io/part-of)" -}}{{- end -}}
{{- dict "names" ($names | uniq) "groups" $groups "agent" $agent | toJson -}}
{{- end -}}

{{/* The pod labels of the two permitted callers (see assistantTargets). */}}
{{- define "selfservice-krateo.assistantCallers" -}}
gateway:
  gateway.networking.k8s.io/gateway-name: krateo-agent-gateway
controller:
  app.kubernetes.io/name: kagentapp
  app.kubernetes.io/component: controller
agents:
  app.kubernetes.io/part-of: kagent
  app.kubernetes.io/managed-by: kagent
{{- end -}}

{{/*
The namespaces incident-provider uses inside a customer platform, in ONE place: the platform creates the checks namespace (vcluster.yaml) and the
tenancy rules count both as the platform's own. They are the values incident-provider names checks.namespace and apply.recordsNamespace;
hack/check-incident-namespaces.sh fails when the chart the installer pins says otherwise.
*/}}
{{- define "selfservice-krateo.incidentNamespaces" -}}
checks: krateo-incident-checks
records: krateo-incident-records
{{- end -}}

{{/*
Tenancy rules of the host namespace, as JSON (docs/tenant-network-isolation.md). "on": the callers render the rules between the tenants.
It is true when the platform key child-tenancy-tenants names this instance (it also turns on the tenants' identity) AND isolation is full (podCIDRs set).
It stays true when that is no longer so (the key doesn't name the instance, isolation isn't complete, the parent sign-in is off), as long as the tenants' rule <instance>-tenant-isolation-tenants exists in the release
namespace, until the key doesn't name the instance and the platform key child-tenancy-ended names the rule: <owner>.<instance>/<uid of that rule>. The uid is new each time the rule is made, so an
entry ends one separation and never a later one. An entry that can't be used ends nothing and stops nothing; the rule's annotations say so ("notes",
read by selfservice-status). A platform that never had tenants has no such rule, and nothing changes for it.
The rule is read from the cluster, as a list and on every render, whatever the key says: chart-inspector derives this controller's rights from the calls a
render makes (see vcluster.yaml), so a read made only without the key would not be granted. An answer that is refused stops the render. On an upgrade "no
such rule" counts only when the release namespace itself can be read.
  kept      the rules stand without the switch.   internet  the tenants' rule has its internet part (full isolation only).
  syncOff   vcluster.yaml writes sync.toHost.networkPolicies.enabled false: with the key it is refused, without the key the setting has no effect.
  platNs    the platform's own namespaces: the values' list, the two incident-provider namespaces and the service desk's namespace when it is on,
            and the customer's own namespaces that the platform key child-tenancy-own-namespaces names (they keep the traffic of a platform without tenants;
            the tenants' rule doesn't open towards them, nor they towards a tenant).
  exprs     matchExpressions of a platform pod (label In platNs) and of an unlabelled pod (the control plane: label absent).
  tenant    matchExpressions of a tenant pod: label present and NOT in platNs. Fails closed. No managed-by in the selector, on purpose.
*/}}
{{- define "selfservice-krateo.tenantPolicy" -}}
{{- $ti := .Values.tenantIsolation -}}
{{- $tp := $ti.tenantPolicy | default dict -}}
{{- $full := not (empty $ti.podCIDRs) -}}
{{- $sso := include "selfservice-krateo.parentSSO" . | include "selfservice-krateo.parsed" | fromYaml -}}
{{- $on := false -}}
{{- if and $ti.enabled $full (eq ($sso.tenancy | default "" | toString) "true") -}}{{- $on = true -}}{{- end -}}
{{- $sync := ((.Values.vcluster | default dict).sync | default dict) -}}
{{- $syncNp := (($sync.toHost | default dict).networkPolicies | default dict).enabled | default false -}}
{{- if and $on $syncNp -}}
{{-   fail "vcluster.sync.toHost.networkPolicies.enabled can't be on together with the platform key child-tenancy-tenants. Turn it off." -}}
{{- end -}}
{{- $tn := include "selfservice-krateo.tenantName" . -}}
{{- $uid := "" -}}
{{- $kept := false -}}
{{- $ruleName := printf "%s-tenant-isolation-tenants" (include "selfservice-krateo.clusterName" .) -}}
{{- $rules := (lookup "networking.k8s.io/v1" "NetworkPolicy" .Release.Namespace "").items | default list -}}
{{- if not $on -}}
{{-   range $rules -}}
{{-     if eq .metadata.name $ruleName -}}
{{-       $kept = true -}}
{{-       $uid = dig "metadata" "uid" "" . | toString -}}
{{-     end -}}
{{-   end -}}
{{-   if $kept -}}
{{-   else if and .Release.IsUpgrade (not (lookup "v1" "Namespace" "" .Release.Namespace)) -}}
{{-     fail "the namespace of this release cannot be read, so its network rules cannot be read either. The next resync renders again." -}}
{{-   end -}}
{{- end -}}
{{- $notes := dict -}}
{{- $ownNs := list -}}
{{- $named := $on -}}
{{- $internet := and $ti.enabled $full -}}
{{- if or $on $kept -}}
{{-   $p := dict -}}
{{-   with (lookup "v1" "ConfigMap" "krateo-system" "selfservice-platform") -}}{{- $p = .data | default dict -}}{{- end -}}
{{-   /* The key itself, not the switch: the rules can also stand because isolation isn't complete or the parent sign-in is off. The key wins over an entry. */ -}}
{{-   if $kept -}}{{- $named = has $tn (include "selfservice-krateo.tenantList" (list $ $p "child-tenancy-tenants") | fromJson).tenants -}}{{- end -}}
{{-   $ignored := list -}}
{{-   $unreadable := 0 -}}
{{-   range $e := splitList "," (include "selfservice-krateo.platformKey" (list $ $p "child-tenancy-ended") | trim) -}}
{{-     $e = trim $e -}}
{{-     if not $e -}}
{{-     else if and $kept (not $named) $uid (eq $e (printf "%s/%s" $tn $uid)) -}}
{{-       $kept = false -}}
{{-     else if or (eq $e $tn) (hasPrefix (printf "%s/" $tn) $e) -}}
{{-       $ignored = append $ignored (trunc 200 $e) -}}
{{-     else if not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$" $e) -}}
{{-       $unreadable = add1 $unreadable -}}
{{-     end -}}
{{-   end -}}
{{-   if $ignored -}}{{- $_ := set $notes "krateo.io/separation-ignored-entries" (first $ignored) -}}{{- end -}}
{{-   if $unreadable -}}{{- $_ := set $notes "krateo.io/separation-unreadable-entries" ($unreadable | toString) -}}{{- end -}}
{{-   /* child-tenancy-own-namespaces: namespaces of the customer's own that stay with the platform. By exact name; a tenant's area never (its prefix). */ -}}
{{-   $notOwn := list -}}
{{-   $notRead := 0 -}}
{{-   range $e := splitList "," (include "selfservice-krateo.platformKey" (list $ $p "child-tenancy-own-namespaces") | trim) -}}
{{-     $e = trim $e -}}
{{-     if not $e -}}
{{-     else if hasPrefix (printf "%s/" $tn) $e -}}
{{-       $n := trimPrefix (printf "%s/" $tn) $e -}}
{{-       if and (le (len $n) 63) (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $n) (not (hasPrefix "tenant-" $n)) (not (hasPrefix "team-" $n)) -}}
{{-         $ownNs = append $ownNs $n -}}
{{-       else -}}
{{-         $notOwn = append $notOwn (trunc 200 $e) -}}
{{-       end -}}
{{-     else if not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?/[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $e) -}}
{{-       $notRead = add1 $notRead -}}
{{-     end -}}
{{-   end -}}
{{-   if $notOwn -}}{{- $_ := set $notes "krateo.io/separation-ignored-namespaces" (trunc 600 (join ", " $notOwn)) -}}{{- end -}}
{{-   if $notRead -}}{{- $_ := set $notes "krateo.io/separation-unreadable-namespaces" ($notRead | toString) -}}{{- end -}}
{{- end -}}
{{- if $kept -}}
{{-   $_ := set $notes "krateo.io/separation" "kept" -}}
{{-   if $named -}}{{- $_ := set $notes "krateo.io/separation-key" "set" -}}{{- else -}}{{- $_ := set $notes "krateo.io/separation-end-entry" (printf "%s/%s" $tn $uid) -}}{{- end -}}
{{-   if not $internet -}}{{- $_ := set $notes "krateo.io/separation-internet" "off" -}}{{- end -}}
{{-   if $syncNp -}}{{- $_ := set $notes "krateo.io/separation-setting-off" "vcluster.sync.toHost.networkPolicies.enabled" -}}{{- end -}}
{{- end -}}
{{- $nsLabel := "vcluster.loft.sh/namespace" -}}
{{- $platNs := concat ($tp.platformNamespaces | default list) (values (include "selfservice-krateo.incidentNamespaces" . | include "selfservice-krateo.parsed" | fromYaml) | sortAlpha) -}}
{{- $sdc := (.Values.childKrateo.serviceDesk | default dict) -}}
{{- if $sdc.enabled -}}{{- $platNs = append $platNs (printf "%s%s" (($sdc.platform | default dict).namespacePrefix | default "zendesk-") .Values.instanceName) -}}{{- end -}}
{{- $platNs = concat $platNs $ownNs | uniq | sortAlpha -}}
{{- $in := dict "key" $nsLabel "operator" "In" "values" $platNs -}}
{{- $absent := dict "key" $nsLabel "operator" "DoesNotExist" -}}
{{- $tenant := list (dict "key" $nsLabel "operator" "Exists") (dict "key" $nsLabel "operator" "NotIn" "values" $platNs) -}}
{{- dict "on" (or $on $kept) "kept" $kept "internet" $internet "syncOff" (and $kept $syncNp) "notes" $notes "platNs" $platNs "platform" (list $in) "unlabelled" (list $absent) "tenant" $tenant | toJson -}}
{{- end -}}

{{/*
The tenants' allow list as one rule (see networkpolicy.yaml, which says what it opens and why). Called with a dict: ctx (the root), tpj
(selfservice-krateo.tenantPolicy), edge, outExcept.
*/}}
{{- define "selfservice-krateo.tenantsRule" -}}
{{- $ctx := .ctx }}{{- $ti := .ctx.Values.tenantIsolation }}{{- $tpj := .tpj }}{{- $edge := .edge }}{{- $outExcept := .outExcept }}
{{- $tp := $ti.tenantPolicy | default dict }}
{{- $nsLabel := "vcluster.loft.sh/namespace" }}
{{- $miLabel := "vcluster.loft.sh/managed-by" }}
{{- $name := include "selfservice-krateo.clusterName" $ctx }}
{{- /* How the status recognises a tenant: the syncer copies the labels of a virtual namespace onto its host pods under a key of its own,
       SafeConcatName("vcluster.loft.sh/ns-label", <vcluster name>, "x", first 10 hex of sha256(<label key>)): the parts are joined with "-", and a
       result longer than 63 characters is cut to 52, then "-" and the first 10 hex of sha256 of the whole long string, with ".-" made "-"
       (vcluster v0.37.9, pkg/util/translate/types.go + single_namespace.go convertLabelKeyWithPrefix + translate.go SafeConcatName).
       Computed HERE, because a RESTAction cannot hash; written as an annotation on this rule, which the status reads anyway. It serves display
       only: never write this key by hand and never select by it. No annotation: nothing shows as a tenant, everything shows as unknown. */}}
{{- $nl := $tp.tenantNamespaceLabel | default dict }}
{{- $nlKey := required "tenantIsolation.tenantPolicy.tenantNamespaceLabel.key is required" $nl.key }}
{{- $hostKey := printf "vcluster.loft.sh/ns-label-%s-x-%s" $name (substr 0 10 (sha256sum $nlKey)) }}
{{- if gt (len $hostKey) 63 }}{{ $hostKey = replace ".-" "-" (printf "%s-%s" (substr 0 52 $hostKey) (substr 0 10 (sha256sum $hostKey))) }}{{ end }}
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: {{ $name }}-tenant-isolation-tenants
  namespace: {{ $ctx.Release.Namespace }}
  annotations:
    krateo.io/mark-label-key: {{ $hostKey | quote }}
    krateo.io/mark-label-value: {{ $nl.value | default "true" | quote }}
    {{- range $k, $v := $tpj.notes }}
    {{ $k }}: {{ $v | quote }}
    {{- end }}
  labels:
    {{- include "selfservice-krateo.labels" $ctx | nindent 4 }}
spec:
  podSelector:
    matchExpressions:
      {{- include "selfservice-krateo.yaml" $tpj.tenant | nindent 6 }}
  policyTypes:
    - Ingress
    - Egress
  ingress:
    {{- if $edge }}
    # The tenant's own edge Gateway: its proxy pods run in this host namespace (the gateway controller makes them, so they do
    # NOT carry vcluster.loft.sh/managed-by). Same selector as the <instance>-edge-ingress policy: a tenant pod that gives
    # itself the gateway-name label still carries the syncer's marker and is not admitted.
    - from:
        - podSelector:
            matchLabels:
              gateway.networking.k8s.io/gateway-name: {{ include "selfservice-krateo.edgeGateway" $ctx | quote }}
            matchExpressions:
              - key: {{ $miLabel }}
                operator: DoesNotExist
    {{- end }}
    {{- with $ti.parentGateway }}
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: {{ .namespace | quote }}
          podSelector:
            matchExpressions:
              - key: gateway.networking.k8s.io/gateway-name
                operator: In
                values:
                  {{- range .name }}
                  - {{ . | quote }}
                  {{- end }}
    {{- end }}
  egress:
    # DNS: the tenant asks its OWN platform's CoreDNS (a pod of this host namespace, vcluster.loft.sh/namespace=kube-system,
    # k8s-app=vcluster-kube-dns, same managed-by; the Service's port 53 is the pod's 1053: vcluster 0.37.9 pkg/coredns/template.go).
    # Not the main cluster's kube-system and not the nodes' resolvers: there the answers would not be limited to this platform's own names.
    - to:
        - podSelector:
            matchLabels:
              k8s-app: vcluster-kube-dns
              {{ $nsLabel }}: kube-system
              {{ $miLabel }}: {{ $name | quote }}
      ports:
        - protocol: UDP
          port: 1053
        - protocol: TCP
          port: 1053
    {{- with $tp.telemetryCollector }}
    - to:
        - podSelector:
            matchLabels:
              {{- include "selfservice-krateo.yaml" .podLabels | nindent 14 }}
              {{ $nsLabel }}: {{ .namespace | default "krateo-system" | quote }}
              {{ $miLabel }}: {{ $name | quote }}
      ports:
        {{- range .ports }}
        - protocol: TCP
          port: {{ . }}
        {{- end }}
    {{- end }}
    {{- range $tp.allowedCIDRs }}
    - to:
        - ipBlock:
            cidr: {{ .cidr | quote }}
      ports:
        {{- range .ports }}
        - protocol: TCP
          port: {{ . }}
        {{- end }}
    {{- end }}
    {{- if $tpj.internet }}
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
            except:
              {{- include "selfservice-krateo.yaml" (concat $outExcept ($tp.privateCIDRs | default list) | uniq) | nindent 14 }}
      {{- with $ti.internetEgressTCPPorts }}
      ports:
        {{- range . }}
        - protocol: TCP
          port: {{ . }}
        {{- end }}
      {{- end }}
    {{- end }}
{{- end -}}
