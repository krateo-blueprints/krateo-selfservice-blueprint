---
type: Decision
title: Network rules for the assistants' tool servers and their database
description: With the assistants on, only the agent gateway and the kagent controller may connect to the tool servers, and only the controller to the assistants' database. Why the rules live on the host, how the every-pod policy gives way, and how an upgrade stays safe.
tags: [agents, network-policy, tenant-isolation, child]
timestamp: 2026-12-23T00:00:00Z
---

# Network rules for the assistants' tool servers and their database

## Purpose

The assistants' tool servers (the Kubernetes tools and the ClickHouse tools) and the assistants' own database run in the customer's
namespace on the host. They accept connections only from the components that need them: the agent gateway's proxy pods and the
kagent controller, and for the database the controller alone.

## What is rendered

Only when the assistants are on (`childKrateo.agents.enabled`). One policy per target, in the child's host namespace
(`networkpolicy-assistants.yaml`):

| Target | Pod labels | Port | May connect |
|---|---|---|---|
| Kubernetes tool server | `app.kubernetes.io/name=kagent-tools` | 8084 | the agent gateway's proxy pods, the kagent controller |
| ClickHouse tool server | `app.kubernetes.io/name=clickhouse-mcp-server` | 8000 | the agent gateway's proxy pods, the kagent controller |
| the assistants' database | `app.kubernetes.io/name=kagentapp`, `app.kubernetes.io/component=database` | 5432 | the kagent controller |

The labels are those of the charts the child installer pins (kagent 0.1.32 over upstream kagent 0.10.7; clickhouse-mcp-server
0.1.18). The controller discovers the tools by dialling each server directly, and the agents reach them through the gateway,
which is why both are sources. Sources are selected by their labels together with `vcluster.loft.sh/managed-by` and
`vcluster.loft.sh/namespace`, which the syncer writes on every pod it creates, so a tenant cannot set them.

Everything else is refused on these pods: other pods of the customer, the namespaces in `tenantIsolation.allowedNamespaces`, and
the non-pod rule of the every-pod policy. Every other port of a target is closed too. In particular the tool server's metrics
port (8085) is closed: nothing reads it. Whoever needs it adds a named source.

## Why on the host

The rule is written on the host, because that is where the pods run: they are synced to the customer's host namespace with their
labels, next to the tenant isolation policy. (A NetworkPolicy created inside the child is not synced to the host: vcluster's
`sync.toHost.networkPolicies` is off by default and this chart does not turn it on.)

## How the every-pod policy gives way

NetworkPolicies add up, so the pods that `<cluster>-tenant-isolation` selects cannot be narrowed by another policy; the targets are
ruled by their own policies. With the assistants on it therefore stops selecting them:

- It keeps its name and its ingress rules and selects every pod whose `app.kubernetes.io/name` is none of `kagent-tools`,
  `clickhouse-mcp-server`, `kagentapp`.
- `<cluster>-tenant-isolation-kagentapp` selects the other `kagentapp` pods (the controller and the UI) and has exactly the same
  ingress rules. The render differs for them only in which policy carries the rules.
- With full isolation (`tenantIsolation.podCIDRs` set) the egress half is moved unchanged to `<cluster>-tenant-isolation-egress`, which
  selects every pod, so the targets keep their egress rules. With legacy isolation egress is open and there is no such policy.
- The target policies select by the name label alone (the database also by its component), in any namespace of the child, exactly
  the pods the carve-out leaves out. A pod that is selected by no ingress policy is open, so the two must never differ:
  one list in `templates/_tenant_isolation.tpl` produces both, and `tests/assistants_network_*_test.yaml` pins it.

With the assistants off nothing changes: the render is byte-identical to before.

## Upgrade

Kubernetes applies the policies one at a time. The new policies are in a template that sorts before `networkpolicy.yaml`, and
helm applies documents in that order, so: the egress copy, the rest of kagent and the targets are created first, and the
every-pod policy is updated last. Until that update the new policies only add to what the every-pod policy already admits. At no moment
does a target admit more than before, and at no moment is a pod selected by no ingress policy.

## Limits

- A pod with a target's name label is locked down whatever namespace of the child it is in, also a tenant's own pod that happens
  to carry it.
- Needs a cluster that enforces NetworkPolicy (the same as the tenant isolation policy).
- The database rule follows its labels. When the database moves to its own cluster operator, its pods carry other labels and the rule
  is written again for them; that is a follow-up and not done here.
- The ClickHouse tool server is only present where the specialist assistants are on; the rule selects nothing otherwise.

## Tests

`tests/assistants_network_full_test.yaml`, `..._legacy_test.yaml` and `..._off_test.yaml` render every document. A live check
(`hack/check-assistants-network.sh`) runs on a kind cluster with Cilium: the controller-labelled and gateway-labelled pods
connect, a foreign pod of the same customer and a pod of another customer are refused, a control without the rules connects, a
target keeps its egress, and the upgrade is applied document by document while a probe watches.
