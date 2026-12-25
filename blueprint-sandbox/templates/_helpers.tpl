{{- /* The name of a blueprint: DNS-1123, at most 50 characters (the trigger name run-<name> is a label value). */}}
{{- define "blueprint-sandbox.namePattern" -}}^[a-z0-9]([-a-z0-9]*[a-z0-9])?$
{{- end }}
{{- /* The username the apiserver records for Kyverno's background controller. */}}
{{- define "blueprint-sandbox.bgUser" -}}
{{ printf "system:serviceaccount:%s:%s" .Values.backgroundController.namespace .Values.backgroundController.name }}
{{- end }}
{{- define "blueprint-sandbox.cleanupUser" -}}
{{ printf "system:serviceaccount:%s:%s" .Values.cleanupController.namespace .Values.cleanupController.name }}
{{- end }}
{{- /* The real runner's image: the repository and THIS chart's version, never a hand-written tag. The image is built by the same release, with the release tag as its tag. */}}
{{- define "blueprint-sandbox.runnerImage" -}}
{{- if eq .Values.runner.mode "real" -}}
{{ printf "%s:%s" .Values.runner.imageRepository .Chart.Version }}
{{- else -}}
{{ .Values.runner.image }}
{{- end -}}
{{- end }}
{{- /*
A value as a CEL literal with every node wrapped in dyn(), the form the generating policy's expressions use for objects
whose fields have different types (a map or list with mixed value types does not type-check without it).
*/}}
{{- define "blueprint-sandbox.cel" -}}
{{- if kindIs "map" . -}}
dyn({ {{- $first := true -}}{{- range $k, $v := . -}}{{- if not $first }}, {{ end -}}{{ $k | quote }}: {{ include "blueprint-sandbox.cel" $v }}{{- $first = false -}}{{- end -}} })
{{- else if kindIs "slice" . -}}
dyn([ {{- $first := true -}}{{- range . -}}{{- if not $first }}, {{ end -}}{{ include "blueprint-sandbox.cel" . }}{{- $first = false -}}{{- end -}} ])
{{- else if kindIs "string" . -}}
dyn({{ . | quote }})
{{- else -}}
dyn({{ . }})
{{- end -}}
{{- end }}
{{- /* The pods of the per-run collector the runner installs: the release name is the runner's CollectorRelease. */}}
{{- define "blueprint-sandbox.collectorPodLabels" -}}
app.kubernetes.io/name: opentelemetry-collector
app.kubernetes.io/instance: sandbox-collector
{{- end }}
{{- /* The port of collector.gatewayEndpoint (host:port). */}}
{{- define "blueprint-sandbox.gatewayPort" -}}
{{ regexFind "[0-9]+$" .Values.collector.gatewayEndpoint | int }}
{{- end }}
{{- /* One egress peer per CIDR. */}}
{{- define "blueprint-sandbox.cidrPeers" -}}
{{- range $i, $c := . -}}{{- if $i }}{{ "\n" }}{{ end -}}- ipBlock:{{ "\n" }}    cidr: {{ $c | quote }}{{- end -}}
{{- end }}
{{- /*
The API server egress rule body (the lines of one egress item), shared by the runner and the verdict policies. Called with
(dict "root" . "who" "the runner").
  apiServerEgress address (default)  to apiServerCIDRs, on apiServerPorts; an empty list is refused.
  apiServerEgress cilium  no item in the standard policy: a CiliumNetworkPolicy (helper blueprint-sandbox.apiServerCilium) selects the API server
                        by entity (kube-apiserver) on apiServerPorts and nothing else. apiServerCIDRs must be empty; the cluster must serve
                        cilium.io/v2 CiliumNetworkPolicy. This helper then renders nothing, so callers skip the item (include with the
                        mode first: "blueprint-sandbox.apiServerMode").
  apiServerEgress port   the ports with NO `to`: any destination. For a network where the API server address is on every node (a
                        Cilium cluster such as OVH managed Kubernetes) and a NetworkPolicy ipBlock never selects it. apiServerPorts
                        must then be set to the API server's own port and must not list 443: a port without an address would open
                        that port to every destination, so the chart refuses it (the default apiServerPorts lists 443, so the
                        ports have to be set explicitly).
*/ -}}
{{- define "blueprint-sandbox.apiServerMode" -}}
{{- .Values.networkPolicy.apiServerEgress | default "address" -}}
{{- end }}
{{- /* The CiliumNetworkPolicy of one pod set, for networkPolicy.apiServerEgress cilium. Called with (dict "root" . "name" N "namespace" NS "selector" MATCHLABELS-or-EXPRESSIONS-YAML). */ -}}
{{- define "blueprint-sandbox.apiServerCilium" -}}
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: {{ .name }}
  namespace: {{ .namespace }}
spec:
  endpointSelector:
    {{- .selector | nindent 4 }}
  egress:
    - toEntities: [kube-apiserver]
      toPorts:
        - ports:
            {{- range .root.Values.networkPolicy.apiServerPorts }}
            - {port: {{ . | quote }}, protocol: TCP}
            {{- end }}
{{- end }}
{{- define "blueprint-sandbox.apiServerRule" -}}
{{- $np := .root.Values.networkPolicy -}}
{{- $mode := $np.apiServerEgress | default "address" -}}
{{- if eq $mode "cilium" -}}
{{- if $np.apiServerCIDRs -}}
{{- fail "blueprint-sandbox: networkPolicy.apiServerCIDRs must be empty with networkPolicy.apiServerEgress cilium: the rule selects the API server by entity, not by address. Use apiServerEgress address to name addresses" -}}
{{- end -}}
{{- if not $np.apiServerPorts -}}
{{- fail "blueprint-sandbox: networkPolicy.apiServerEgress is cilium and networkPolicy.apiServerPorts is empty: list the API server's port" -}}
{{- end -}}
{{- if not (.root.Capabilities.APIVersions.Has "cilium.io/v2/CiliumNetworkPolicy") -}}
{{- fail "blueprint-sandbox: networkPolicy.apiServerEgress cilium needs Cilium's CiliumNetworkPolicy CRD (cilium.io/v2), which this cluster does not serve. Use apiServerEgress address (or port), or install Cilium" -}}
{{- end -}}
{{- else if eq $mode "port" -}}
{{- if not $np.apiServerPorts -}}
{{- fail "blueprint-sandbox: networkPolicy.apiServerEgress is port and networkPolicy.apiServerPorts is empty: list the API server's own port, a rule without ports would allow everything" -}}
{{- end -}}
{{- if $np.apiServerCIDRs -}}
{{- fail "blueprint-sandbox: networkPolicy.apiServerEgress is port and networkPolicy.apiServerCIDRs is not empty: name the API server by address (apiServerEgress address) or by port alone, not both" -}}
{{- end -}}
{{- range $np.apiServerPorts -}}
{{- if eq (int .) 443 -}}
{{- fail "blueprint-sandbox: networkPolicy.apiServerPorts lists 443 with networkPolicy.apiServerEgress port: a port without an address would open every HTTPS destination, so it is refused. List the API server's own port" -}}
{{- end -}}
{{- end -}}
{{- else if eq $mode "address" -}}
{{- if not $np.apiServerCIDRs -}}
{{- fail "blueprint-sandbox: runner.mode real needs networkPolicy.apiServerCIDRs (the API server's addresses): the runner and the verdict Job cannot work without them. Where the API server address cannot name it (it is on every node, so a NetworkPolicy ipBlock never selects it), set networkPolicy.apiServerEgress to port and networkPolicy.apiServerPorts to the API server's own port, without 443" -}}
{{- end -}}
{{- else -}}
{{- fail "blueprint-sandbox: networkPolicy.apiServerEgress must be address, port or cilium" -}}
{{- end -}}
{{- if ne $mode "cilium" -}}
{{- if eq $mode "address" -}}
to:
{{- include "blueprint-sandbox.cidrPeers" $np.apiServerCIDRs | nindent 2 }}
{{ end -}}
ports:
{{- range $np.apiServerPorts }}
  - {protocol: TCP, port: {{ . }}}
{{- end }}
{{- end }}
{{- end }}
{{- /* DNS egress rule: the cluster DNS pods, and each CIDR in networkPolicy.dnsCIDRs (a node-local DNS cache answers on the node, not in a pod). */}}
{{- define "blueprint-sandbox.dnsEgress" -}}
to:
  - namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: {{ .Values.networkPolicy.dnsNamespace | quote }}
    podSelector:
      matchLabels: {{ .Values.networkPolicy.dnsPodLabels | toJson }}
{{- if .Values.networkPolicy.dnsCIDRs }}
{{- include "blueprint-sandbox.cidrPeers" .Values.networkPolicy.dnsCIDRs | nindent 2 }}
{{- end }}
ports:
  - {protocol: UDP, port: 53}
  - {protocol: TCP, port: 53}
{{- end }}
{{- /*
The NetworkPolicy specs of a run namespace, on top of default-deny (real runner only). A map of name to spec.
*/}}
{{- define "blueprint-sandbox.runNetworkPolicies" -}}
allow-dns:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - {{ include "blueprint-sandbox.dnsEgress" . | nindent 6 | trim }}
allow-same-namespace:
  podSelector: {}
  policyTypes: [Ingress, Egress]
  ingress:
    - from:
        - podSelector: {}
  egress:
    - to:
        - podSelector: {}
collector-egress-gateway:
  podSelector:
    matchLabels:
      {{- include "blueprint-sandbox.collectorPodLabels" . | nindent 6 }}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: {{ .Values.collector.gatewayNamespace | quote }}
          podSelector:
            matchLabels:
              app.kubernetes.io/component: krateo-otel-gateway
      ports:
        - {protocol: TCP, port: {{ include "blueprint-sandbox.gatewayPort" . }}}
{{- end }}
{{- /* The labels every run namespace carries, as the entries of a CEL map literal (the contract stamp is added beside them for a stamped run). */}}
{{- define "blueprint-sandbox.runNamespaceLabels" -}}
"krateo.io/sandbox-run-id": variables.runId,
"krateo.io/sandbox-blueprint": variables.blueprint,
"cleanup.kyverno.io/ttl": {{ .Values.ttl | quote }},
"pod-security.kubernetes.io/enforce": {{ .Values.podSecurity.enforce | quote }},
"pod-security.kubernetes.io/warn": {{ .Values.podSecurity.warn | quote }}
{{- end }}

{{/*
The verdict Job's own hard deadline, in seconds. It must outlast the runner it waits for and the verdict calls, nothing more:
the longer of the observation window (verdict.startAfterSeconds + observationSeconds + settleSeconds) and the runner's own
budgets (two pulls, the collector, the install), plus every verdict call (attempts x (callTimeoutSeconds + retrySeconds)) and
verdict.jobGraceSeconds. Never more than the runner's hard deadline plus the grace.
*/}}
{{- define "blueprint-sandbox.verdictDeadline" -}}
{{- $window := add .Values.verdict.startAfterSeconds .Values.verdict.observationSeconds .Values.verdict.settleSeconds -}}
{{- $budgets := add (mul 2 .Values.runner.pullTimeoutSeconds) .Values.runner.collectorTimeoutSeconds .Values.runner.installTimeoutSeconds -}}
{{- $calls := mul .Values.verdict.attempts (add .Values.verdict.callTimeoutSeconds .Values.verdict.retrySeconds) -}}
{{- min (add (max $window $budgets) $calls .Values.verdict.jobGraceSeconds) (add .Values.activeDeadlineSeconds .Values.verdict.jobGraceSeconds) -}}
{{- end }}
{{- /* "true" when the runner's TCP 443 rule is owned by the egress policy (real mode and networkPolicy.denyLoadBalancerAddresses), else "". */}}
{{- define "blueprint-sandbox.denyLB" -}}
{{- if and (eq .Values.runner.mode "real") .Values.networkPolicy.denyLoadBalancerAddresses -}}true{{- end -}}
{{- end }}
{{- /*
"true" when a run carries the typed test values: the guard is on, this release's runner reads them, and the runner is the real one (the
stub never reads anything, so a stamp would claim values it never used). The run policy, the write-back and the marker all use it.
*/}}
{{- define "blueprint-sandbox.typedOn" -}}
{{- if and .Values.valuesGuard.enabled .Values.runner.typedValues (eq .Values.runner.mode "real") -}}true{{- end -}}
{{- end }}
{{- /*
"true" when the approvers' create right for the typed test values is rendered: the guard is on AND the guard policy is in the cluster (a lookup at
install or upgrade; on a first install it is not yet there, so the right appears with the next upgrade) AND the values namespace exists (a Role needs
it). valuesGuard.rolloutRules=assumed skips both lookups, for a rendering applied by another tool. Because it needs the guard to be installed, no order of
installing this chart and blueprint-rollout leaves a create right without the guard that limits it.
*/}}
{{- define "blueprint-sandbox.approverCreate" -}}
{{- if .Values.valuesGuard.enabled -}}
{{- if eq .Values.valuesGuard.rolloutRules "assumed" -}}true
{{- else if and (lookup "policies.kyverno.io/v1" "ValidatingPolicy" "" "krateo-sandbox-values") (lookup "v1" "Namespace" "" .Values.valuesNamespace) -}}true
{{- end -}}
{{- end -}}
{{- end }}
