{{/*
The two halves of the tenant-isolation policy, and the assistants' targets (docs/child-assistants-network.md).

Both halves are used by networkpolicy.yaml. With the assistants on, the single every-pod policy there is split
so that the three targets below can be left out of its INGRESS half only: NetworkPolicies add up, so a pod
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
          {{- toYaml $inExcept | nindent 10 }}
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
          {{- toYaml .podLabels | nindent 10 }}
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
          {{- toYaml $outExcept | nindent 10 }}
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
reach (chart sources of the pinned versions: kagent 0.1.32 with kagent 0.10.7, clickhouse-mcp-server 0.1.18). ONE list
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
  - policy: kagent-database
    podLabels:
      app.kubernetes.io/name: kagentapp
      app.kubernetes.io/component: database
    port: 5432
    from: [controller]
{{- end -}}

{{/* The app.kubernetes.io/name values the every-pod ingress policy leaves out: one per chart, however many targets it has. */}}
{{- define "selfservice-krateo.assistantNames" -}}
{{- $n := list -}}
{{- range (include "selfservice-krateo.assistantTargets" . | fromYaml).targets -}}
{{- $n = append $n (index .podLabels "app.kubernetes.io/name") -}}
{{- end -}}
{{- $n | uniq | toJson -}}
{{- end -}}

{{/* The pod labels of the two permitted callers (see assistantTargets). */}}
{{- define "selfservice-krateo.assistantCallers" -}}
gateway:
  gateway.networking.k8s.io/gateway-name: krateo-agent-gateway
controller:
  app.kubernetes.io/name: kagentapp
  app.kubernetes.io/component: controller
{{- end -}}
