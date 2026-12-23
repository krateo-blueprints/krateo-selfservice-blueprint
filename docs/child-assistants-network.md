---
type: Decision
title: Network rules for the assistants, their tool servers, controller, dashboard and database
description: With the assistants on, each of them admits only the callers it needs. Why the rules live on the host, how the every-pod policy gives way, and how an upgrade stays safe. Why the rules live on the host, how the every-pod policy gives way, and how an upgrade stays safe.
tags: [agents, network-policy, tenant-isolation, child]
timestamp: 2026-12-23T00:00:00Z
---

# Network rules for the assistants, their tool servers, controller, dashboard and database

## Purpose

The assistants, their tool servers, their controller, their dashboard and their database run in the customer's namespace on the host.
Each accepts connections only from the callers it needs: the tool servers from the agent gateway's proxy pods and the kagent controller,
the database from the controller alone, the controller from the gateway and the assistants, the assistants from the controller and the
gateway, and the dashboard from no pod.

## What is rendered

Only when the assistants are on (`childKrateo.agents.enabled`). One policy per target, in the child's host namespace
(`networkpolicy-assistants.yaml`):

| Target | Pod labels (`app.kubernetes.io/name`) | Port | May connect |
|---|---|---|---|
| Kubernetes tool server | `kagent-tools` | 8084 | the agent gateway's proxy pods, the kagent controller |
| ClickHouse tool server | `clickhouse-mcp-server` | 8000 | the same |
| repository tool server | `repo-mcp-server` | 8080 | the same |
| configuration references tool server | `config-refs-mcp-server` | 8080 | the same |
| portal tool server | `agentiko-portal` | 8080 | the same |
| chart-gate tool server of the core-provider agent | `core-provider-chart-gate-mcp-server` | 8080 | the same |
| structure-graph tool server | `structure-graph-mcp-server` | 8080 | the same |
| web-search tool server | `web-search-mcp-server` | 8080 | the same |
| the assistants' database | `kagentapp` with `app.kubernetes.io/component=database` | 5432 | the kagent controller |
| the kagent controller | `kagentapp` with `app.kubernetes.io/component=controller` | 8083 | the agent gateway's proxy pods, the assistants' pods |
| the assistants' own pods | `app.kubernetes.io/part-of=kagent` and `app.kubernetes.io/managed-by=kagent` | 8080 | the kagent controller, the agent gateway's proxy pods |
| the kagent dashboard | `kagentapp` with `app.kubernetes.io/component=ui` | none | no pod (the policy selects it and has no ingress rule) |

The labels and ports are those of the charts the child installer pins (the assistants' own pods are created by the controller, so no chart renders them; the pair of labels is the one the agent gateway's policies select them by); `chart/ci/assistants-tool-servers.yaml` records them. The controller discovers the tools by dialling each server directly, and the agents reach them through the gateway,
which is why both are sources. Sources are selected by their labels together with `vcluster.loft.sh/managed-by` and
`vcluster.loft.sh/namespace`, which the syncer writes on every pod it creates, so a tenant cannot set them.

Everything else is refused on these pods (for the dashboard, every pod): other pods of the customer, the namespaces in `tenantIsolation.allowedNamespaces`, and
the non-pod rule of the every-pod policy. Every other port of a target is closed too. In particular the tool server's metrics
port (8085) is closed: nothing reads it. Whoever needs it adds a named source.

## Why on the host

The rule is written on the host, because that is where the pods run: they are synced to the customer's host namespace with their
labels, next to the tenant isolation policy. (A NetworkPolicy created inside the child is not synced to the host: vcluster's
`sync.toHost.networkPolicies` is off by default and this chart does not turn it on.)

## How the every-pod policy gives way

NetworkPolicies add up, so the pods that `<cluster>-tenant-isolation` selects cannot be narrowed by another policy; the targets are
ruled by their own policies. With the assistants on it therefore stops selecting them:

- It keeps its name and its ingress rules and selects every pod whose `app.kubernetes.io/name` is none of the nine names (the eight
  tool servers' and `kagentapp`) and that does not carry `app.kubernetes.io/part-of=kagent`.
- A selector cannot say "not (A and B)", so the rest is split by single labels, in policies that never select the same pod and
  all have exactly the same ingress rules as the every-pod policy: `<cluster>-tenant-isolation-part-of` (pods that carry the part-of
  label but not the managed-by label of the assistants' pods), `<cluster>-tenant-isolation-kagentapp` (the `kagentapp` pods that are none of the
  database, the controller and the dashboard, and carry no part-of label) and `<cluster>-tenant-isolation-kagentapp-part-of` (the same
  with the part-of label and without the managed-by label). The render differs for these pods only in which policy carries the rules.
- With full isolation (`tenantIsolation.podCIDRs` set) the egress half is moved unchanged to `<cluster>-tenant-isolation-egress`, which
  selects every pod, so the targets keep their egress rules. With legacy isolation egress is open and there is no such policy.
- The target policies select by the name label alone (the kagent ones also by their component, the assistants by their two labels), in any namespace of the child, exactly
  the pods the carve-out leaves out. A pod that is selected by no ingress policy is open, so the two must never differ:
  one list in `templates/_tenant_isolation.tpl` produces both, and `tests/assistants_network_*_test.yaml` pins it.

With the assistants off nothing changes: the render is byte-identical to before.

## Upgrade

Kubernetes applies the policies one at a time. The new policies are in a template that sorts before `networkpolicy.yaml`, and
helm applies documents in that order, so: the egress copy, the policies for the rest, and the targets are created first, and the
every-pod policy is updated last. Until that update the new policies only add to what the every-pod policy already admits. At no moment
does a target admit more than before, and at no moment is a pod selected by no ingress policy.

## Limits

- A pod with a target's name label is locked down whatever namespace of the child it is in, also a tenant's own pod that happens
  to carry it.
- Needs a cluster that enforces NetworkPolicy (the same as the tenant isolation policy).
- The database rule follows its labels. When the database moves to its own cluster operator, its pods carry other labels and the rule
  is written again for them; that is a follow-up and not done here.
- The search engine behind the web-search tool server is not ruled by these policies: it stays reachable for the customer's own pods, as before.
- The API server egress rule (`tenantIsolation.apiServerEgress`, existing and not changed here) was measured with Cilium 1.20 on kind, API server on a node of the cluster: every `ipBlock` form (the Service address, the endpoint address, ranges, also `policyCIDRMatchMode=nodes`) stays blocked, the port alone (`port` mode) gets through but opens that port on every other pod too, and a CiliumNetworkPolicy `toEntities: kube-apiserver` gets through and opened nothing else that was probed. This holds where the API server runs on a node of the cluster; where its endpoint is an outside address, as on a managed cluster, it has not been measured.
- The kagent settle job reaches the Kubernetes API only (it reads the assistants and restarts the controller), so the controller's rule needs nothing for it.
- Some tool servers are only present with their own feature (ClickHouse with the specialist assistants, structure-graph, web-search); the rule selects nothing where they are absent.
- A tool server that a component adds later is open until it is in the list. `hack/check-assistants-tool-servers.sh` (CI) fails when the installer's pins bring one the inventory does not know, and when a server of the inventory has no rule.

## Tests

`tests/assistants_network_full_test.yaml`, `..._legacy_test.yaml` and `..._off_test.yaml` render every document.

`hack/check-assistants-tool-servers.sh` (CI, no credential) holds three things together. The inventory `chart/ci/assistants-tool-servers.yaml`
lists every tool server, the database, the controller, the dashboard and the assistants' own pods with their pod labels and port; the component charts are private, so a script run locally
with authenticated git writes it from the charts the child installer pins (`hack/gen-assistants-tool-servers.py`). The check fails when the
installer's pins (the installer chart is public) carry an MCP backend or a version the inventory does not, when a pod of the inventory, or
one of a set of planted pods (no labels, another name, the part-of label alone, the managed-by label alone, a `kagentapp` pod of another component, with and without the
part-of label, a pod of another name with the component of the controller, the dashboard or the database) is selected by no ingress
policy or by two of them, or by a policy that lets in anything but what it should (the evaluator applies the selectors the way Kubernetes does), and when a rule or an exclusion names something that is not in
the inventory. The generator stops, and writes nothing, when a server's Service is in another chart than the one it reads or when a component is not an MCP backend in the pins. Planted controls (a rule removed, an exclusion removed or added, a port changed, a caller added, a server or a pin that
moved) must each make it fail.

A live check (`hack/check-assistants-network.sh`) runs on a kind cluster with Cilium: the controller-labelled and gateway-labelled pods
connect, a foreign pod of the same customer, a pod of another customer, the dashboard (towards the controller) and a pod of the portal's web server asking the dashboard for `/agentiko/` are refused, the assistants' stand-in and the gateway reach the controller, the controller and the gateway reach the assistants' stand-in, a control without the rules connects, a
target keeps its egress, and the upgrade is applied document by document while a probe watches.
