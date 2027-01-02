---
type: Decision
title: Per-tenant log shipper (a child's pod logs into its own ClickHouse)
description: How the platform ships each child Krateo's pod logs from the host nodes into that child's own ClickHouse, with one stock otel-collector DaemonSet per child in a shared namespace, created from a composition, and what this blueprint adds around it. Off by default.
tags: [observability, logs, tenant, clickhouse, external-secrets, platform]
timestamp: 2026-11-29T00:00:00Z
---

# Per-tenant log shipper

A child's pods run on the host's nodes, so their logs are host files: `/var/log/pods/tenant-<owner>_*/*/*.log`.
The child's own Krateo observability cannot read them from inside the virtual cluster. The platform
therefore runs, for each child, one **shipper**: the stock `otel-collector-daemonset` chart with its
`tenantShipper` preset, instantiated as a composition (kind `OtelCollectorDaemonset`,
`composition.krateo.io`) in the shared namespace `krateo-tenant-logs`. Its DaemonSet's glob names only
this tenant's host namespace, and it inserts into **that child's** ClickHouse as the user `chlog-writer`
(INSERT on `default.otel_logs` only, created in the child by krateo-observability 0.1.63 or later).

Created the way this blueprint creates the child's `Vcluster`: the template derives the composition's spec
from the release, so **the tenant's resource carries no input for it and cannot choose any**.

Off by default. With the switch off, every object this blueprint renders is byte-identical to a chart
without the feature (`chart/tests/log_shipper_off_*_test.yaml`, snapshots recorded before the change).

## What the platform provides

| Thing | Owner |
|---|---|
| Namespace `krateo-tenant-logs`: PodSecurity `privileged` (the shipper mounts `/var/log/pods` and keeps a checkpoint directory on the node), a ResourceQuota and a LimitRange | the platform installer |
| The `OtelCollectorDaemonset` CompositionDefinition (from the observability chart), at the version in `logShipper.compositionVersion` | the platform installer |
| External Secrets Operator (`external-secrets.io/v1`) | the platform installer |
| Permission for this blueprint's composition controller to create the kinds below, in `krateo-tenant-logs` and `tenant-<owner>` | the platform installer |
| The ConfigMap key `tenant-log-shipper` in `krateo-system/selfservice-platform` | the platform admin |
| `global.compositionId` in the shipper composition's values | core-provider, which injects it |
| In the child: user `chlog-writer` and Secret `chlog-writer` in the child's `krateo-system` | krateo-observability 0.1.63 or later, installed in the child |

## What this blueprint renders, per child

For child `<c>` (the `instanceName`) in host namespace `tenant-<o>`, and `<n>` the composition's name
derived below:

| Kind | Name | Namespace | Purpose |
|---|---|---|---|
| OtelCollectorDaemonset | `<n>` | `krateo-tenant-logs` | the shipper: its chart creates the DaemonSet, ServiceAccount and ConfigMap, named from `<n>` |
| Role, RoleBinding | `<c>-log-shipper` | `tenant-<o>` | pods `get`, `list`, `watch` for the shipper's ServiceAccount `<n>-log-shipper`; nothing else |
| RoleBinding | `<c>-log-shipper` | `tenant-<o>` | binds that Role to ServiceAccount `<n>-log-shipper` in `krateo-tenant-logs`, rendered in the same pass as everything else |
| Service | `<c>-log-clickhouse` | `tenant-<o>` | alias to the child's ClickHouse server pods, port 9000 to targetPort 9000 |
| NetworkPolicy | `<c>-log-shipper-ingress` | `tenant-<o>` | admits the shipper's pods to the ClickHouse pods on TCP 9000 only |
| Role, RoleBinding | `<c>-log-secret-reader` | `tenant-<o>` | `get` on exactly one Secret, by `resourceNames`: the host copy of `chlog-writer` |
| ServiceAccount, SecretStore | `<n>-chlog-reader` | `krateo-tenant-logs` | a dedicated reader and the namespaced store that uses it (Kubernetes provider, `remoteNamespace: tenant-<o>`) |
| Role, RoleBinding | `<n>-chlog-reader-token` | `krateo-tenant-logs` | External Secrets' controller may ask for a token of the reader account, and of no other. The controller's account is the profile's `externalSecretsController` |
| ExternalSecret, Secret | `<n>-chlog-writer` | `krateo-tenant-logs` | copies key `password` into the Secret the shipper mounts |

The composition's spec, all derived: `hostAgent.enabled: false`,
`tenantShipper.{enabled: true, name: <n>, tenantNamespace: tenant-<o>, childName: <c>, endpoint:
<c>-log-clickhouse.tenant-<o>.svc:9000, secretName: <n>-chlog-writer}`.

All RBAC is namespaced: no ClusterRole is rendered. No `hostPath` appears in `tenant-<o>`: the
tenant-admission policy refuses it there, and the shipper's host paths live in `krateo-tenant-logs`.

**The composition is addressed by an explicit version**: `apiVersion: composition.krateo.io/<v>`, with `<v>`
the single value `logShipper.compositionVersion` in `values.yaml` (for example `v0-1-43`). It is bumped
there, in one place, when the shipper chart's version moves. It is platform-wide: part of the `ChildPlatformProfile`.

**The Service selects on two labels:** `clickhouse.com/role=clickhouse-server` and
`vcluster.loft.sh/managed-by=<c>`. The child's version-probe Job pod carries only the second, so selecting
on it alone would send inserts to a pod that is not ClickHouse. The NetworkPolicy uses the same selector,
so its rule covers the ClickHouse pods and no others.

**The NetworkPolicy rule is one `from` entry** holding both a `namespaceSelector` (`krateo-tenant-logs`)
and a `podSelector` (`app.kubernetes.io/name=otel-collector-tenant-shipper`,
`app.kubernetes.io/instance=<n>`): this child's shipper pods in that namespace, never every pod in it, and never
another child's shipper. It does not use `tenantIsolation.allowedNamespaces`, which would admit a whole
namespace to every pod in the child's. It is a second policy, so it adds to the isolation policy and does
not change it. It renders only where the isolation policy does.

### Names

`<n>` is the first 28 characters of `<o>-<c>` (a trailing `-` trimmed), `-`, and the first 10 hex digits of
the SHA-256 of `<o>/<c>`: at most 39 characters. The hash is always present and `/` can occur in neither
part, so two different owner and child pairs never share a name (owner `a-b` with child `c`, and owner `a`
with child `b-c`, give different names). The reader, SecretStore, ExternalSecret and target Secret in
`krateo-tenant-logs` are named from `<n>` and inherit its uniqueness.

**Why 39.** core-provider refuses a composition name over 44 characters (its admission policy
`core-provider-compositions-max-name-length-policy`), and it names the composition's Helm release
`<n>-<8 random characters>`, which the shipper chart refuses over 48. The shipper chart (0.1.43 and later)
names nothing from the release: the chart passes `<n>` as the required input `tenantShipper.name` (a DNS
label of at most 48 characters), and the ServiceAccount, ConfigMap and DaemonSet are `<n>-log-shipper`, with
`app.kubernetes.io/name=otel-collector-tenant-shipper` and `app.kubernetes.io/instance=<n>` on the pods and
the selector. `chart/tests/log_shipper_hostname_test.yaml` renders every object for the longest possible
pair and checks each name against its limit.

**The names in the child's host namespace** use `<c>`, the child's name, which is bounded to 40 characters
(`instanceName` is cut at 40 by the chart's `clusterName`): the longest, `<c>-log-shipper-ingress`, is 61.
They need no hash because the namespace already isolates tenants.

### The shipper's identity

Because `<n>` is fixed by this chart, the other objects name the shipper in the same render as the
composition:

- the **NetworkPolicy** selects the shipper's pods by `app.kubernetes.io/name=otel-collector-tenant-shipper`
  and `app.kubernetes.io/instance=<n>`, plus the namespace, in one `from` entry. No other pod carries them:
  tenants hold no rights in `krateo-tenant-logs` and its admission policy admits only shipper pods;
- the **RoleBinding** `<c>-log-shipper` names ServiceAccount `<n>-log-shipper` in `krateo-tenant-logs`.

### The credential

The child's Secret `chlog-writer` is synced by vcluster to the host as
`chlog-writer-x-krateo-system-x-<c>`. vcluster applies the same 63-character rule to a host name; the
chart computes that name (`selfservice-krateo.hostName`). The formula is checked against real host names
(`krateo-clickstack-clickhouse-clickhouse-0-0-0-x-krateo-system-x-acme` becomes
`krateo-clickstack-clickhouse-clickhouse-0-0-0-x-krat-9ab9647bb6`) in `test/charts/host-name-test`, and the
boundary either side of 63 in `chart/tests/log_shipper_hostname_test.yaml`. A child name of up to 32
characters keeps the name plain; longer ones are hashed.

The reader may `get` that one Secret and nothing else in the tenant namespace. The chart never renders the
password.

## Turning it on

| Platform key `tenant-log-shipper` | Result |
|---|---|
| absent or `"false"` | nothing rendered; identical to a chart without the feature |
| `"true"`, `krateo-tenant-logs` exists | every child's render includes all objects above |
| `"true"`, no `krateo-tenant-logs` | the render fails, naming the namespace |

The key alone enrols every child; nothing in a tenant's resource is involved. Any other value fails the
render.

## Known limits

- **Written against otel-collector-daemonset 0.1.43**, checked in that version's schema and templates and
  live: `namespaceOverride` is not needed on the composition path, and its objects are named
  `<n>-log-shipper` in the release namespace from the required input `tenantShipper.name`, so the release
  name (the composition's name plus core-provider's random suffix) names none of them.
- **Controller permissions.** The composition controller of this blueprint must be allowed to create
  `OtelCollectorDaemonset`, `SecretStore`, `ExternalSecret` and `ServiceAccount` in `krateo-tenant-logs`,
  and the Roles, RoleBindings, Service and NetworkPolicy in `tenant-<o>`. The `Role` that grants `get` on a
  Secret is created in the tenant namespace and bound to a ServiceAccount of another namespace.
