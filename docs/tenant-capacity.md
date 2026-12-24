---
type: Decision
title: Tenant capacity (refuse a new child Krateo when the platform is full)
description: How the platform refuses a new SelfserviceKrateo once it runs the admin-configured maximum number of child Krateo instances, so the next tenant gets a clear refusal instead of a child that never finishes.
tags: [capacity, admission, kyverno, tenant, platform]
timestamp: 2026-11-04T00:00:00Z
---

# Tenant capacity

## Why

Each child Krateo requests a large, fixed amount of CPU. When the cluster cannot fit one
more, the new child's pods stay `Pending` (`Insufficient cpu`) and the child never
finishes. The tenant gets no error: the composition simply never becomes ready.

Raising the node ceiling moves the limit but does not remove it. So the platform also
caps the number of children. Tenant N+1 is refused at creation, with a message that says
why.

## How

The `tenant-capacity` chart (in this repo, published as
`oci://ghcr.io/krateo-blueprints/charts/tenant-capacity`) is a **platform singleton**,
installed once on the parent. It renders two objects:

- **ValidatingPolicy `krateo-tenant-capacity`** (Kyverno, `policies.kyverno.io/v1`). It
  matches **CREATE** of `selfservicekrateoes.composition.krateo.io`, in every version.
  - It reads the limit from the admin-owned ConfigMap `krateo-system/selfservice-platform`,
    key `max-children`.
  - It counts the `SelfserviceKrateo` objects in all namespaces, skipping any that are being
    deleted (they have a `deletionTimestamp`).
  - It refuses the create when the count is greater than or equal to the limit.
  - UPDATE and DELETE are not matched, so they are never refused.
- **ClusterRole `krateo-tenant-capacity:kyverno-admission`**. The kyverno chart aggregates
  it into its admission controller's role (label
  `rbac.kyverno.io/aggregate-to-admission-controller: "true"`). It grants `get` and `list`
  on `selfservicekrateoes`, and `get` on the one platform ConfigMap, and nothing else.

A native ValidatingAdmissionPolicy cannot do this. It can read one parameter object, but
it cannot list objects, and the count is a cluster-wide list. The policy uses Kyverno's
CEL resource library (`resource.Get`, `resource.List`).

## The `max-children` key

```yaml
# krateo-system/selfservice-platform (admin-owned; tenants cannot write here)
data:
  max-children: "5"   # EXAMPLE ONLY: the real limit is deploy-time configuration
```

| `max-children` | effect |
|---|---|
| ConfigMap absent, or key absent | no cap. Standalone installs are unaffected. |
| a positive integer (`"1"` … `"999999999"`) | at most that many instances; the next create is refused |
| anything else (`"0"`, `""`, `"abc"`, `"-1"`, `"05"`, `" 5"`) | **every** new instance is refused as invalid configuration |

A broken admin value never silently removes the cap: it fails closed. `0` is not valid.
To stop all new instances on purpose, set the limit to the current count.

The ConfigMap is read at admission time, so a change applies to the next create. Neither
Kyverno nor the chart needs a restart.

## What a tenant sees

At capacity:

```text
the platform has reached the number of Krateo instances it allows, so no new one can be created now. Ask a platform admin to raise the limit (key max-children of krateo-system/selfservice-platform, see docs/tenant-capacity.md), or delete one of yours.
```

With an invalid `max-children`:

```text
the platform configuration is invalid: krateo-system/selfservice-platform key max-children is not a positive integer, so no new Krateo instance can be created. Ask a platform admin to fix it.
```

Kyverno prefixes both with `Policy krateo-tenant-capacity failed:`.

## Failure behaviour

The policy **fails closed** (`failurePolicy: Fail`, `validationActions: [Deny]`):

- **Kyverno down or unreachable:** the API server refuses every new `SelfserviceKrateo`.
  Existing instances, updates and deletes are unaffected.
- **List or ConfigMap read fails** (for example the RBAC above is missing): Kyverno
  refuses the create with a policy error.

The trade-off is deliberate. The cap must never silently disappear. While Kyverno is down,
tenant onboarding stops instead of overcommitting the cluster.

## Concurrency

Admission is not serialized. Requests that are evaluated at the same moment all see the
same count, so N simultaneous creates can all pass. The platform can then overshoot the
limit by up to N-1 instances. Kyverno offers no lock or reservation, and this chart does
not work around that. Size the node ceiling with headroom for this. A child that
overshoots is the same as before the cap: its pods wait for capacity.

## Install

Requires Kyverno 3.9.2 (Kyverno v1.19.2) on the parent. Kyverno must be installed with
its admission controller's role aggregation enabled (the chart default).

```sh
helm install tenant-capacity oci://ghcr.io/krateo-blueprints/charts/tenant-capacity --version <tag>
```

To relocate the ConfigMap, set `platformConfig.{namespace,name}`. The values schema rejects unknown fields.

### Platform contract

`tenant-capacity/files/platform-keys.yaml` lists every key this chart reads from the platform ConfigMap
(today only `max-children`, type `number`: a decimal integer string of 1 to 9 digits, read at admission by the
policy). It is packaged with the chart, so a platform installer can read it at the chart version it pins. The chart
cannot fall behind it: `platformConfig.key` must be declared there, or the render fails with
`selfservice-platform key "<key>" is read by the chart but not declared in files/platform-keys.yaml`. Renaming the
key therefore means declaring the new name in that file first.

## Verified

- `tests/` (helm-unittest, run in CI): the policy and the RBAC render exactly as above,
  and the schema rejects unknown or unsafe values.
- The CEL compiles and evaluates under the Kyverno v1.19.2 CLI. It was run against a
  matrix of ConfigMap and object states, including mutants of the policy.
- `tenant-capacity/hack/capacity-proof.sh --kubeconfig <kind kubeconfig>` is the live
  proof on a disposable kind cluster. It refuses any context that is not `kind-*`. It checks
  no cap, the refusal at capacity, updates at capacity, that deleting frees a slot, and that
  invalid values fail closed. It also runs a mutation check: an inverted or audit-only
  policy must let the refused create through.

## Unique instance names

`spec.instanceName` is the platform-wide identity of an instance, but nothing made it unique: the CRD only
constrains its shape, and a `SelfserviceKrateo` is namespaced, so the same name in two namespaces is accepted.
The parent LLM gateway key Secret `<instanceName>-llm-client-key` and the budget alert `llm-budget-<instanceName>`
(Secret in `krateo-system`, alert in the tenant's namespace), the hostname `<instanceName>.<domain>` and the `tenant` the gateway attributes LLM spend
to are all named from it, so a duplicate overwrites the first instance's key (it gets 401) and merges the two
tenants' spend.

The chart also renders **ValidatingPolicy `krateo-instance-name-unique`** (`instanceNameUnique.enabled`, default on):

- **CREATE** is refused when any `SelfserviceKrateo` in any namespace, at the request's version, already has the same
  `spec.instanceName`. An object being deleted still counts (its key and hostname exist until it is gone). The
  message names the instanceName the caller sent and never the other instance's namespace or name.
- **UPDATE** is refused when `spec.instanceName` changes or is removed. Setting it on an object that had none is
  allowed. An update that leaves it alone is never refused, so an already existing duplicate is not frozen.
- The selfservice CRD schema carries the same immutability as a CEL transition rule, so the API server refuses a
  rename even without Kyverno.

It fails closed like the capacity policy: if Kyverno is down or the list errors, the create is refused.

**Concurrency.** Admission is not serialized. Two creates of the same new name evaluated at the same instant both see
none and both pass. This is documented, not worked around; the proof is that a later create is refused, and a duplicate
that slipped through shows in the check below.

**Before enabling, check for existing duplicates (read-only).** It lists each name used more than once, with how many:

```
kubectl get selfservicekrateoes.composition.krateo.io -A -o json \
  | jq -r '[.items[].spec.instanceName // empty] | group_by(.) | map(select(length > 1)) | .[] | "\(.[0]) x\(length)"'
```

An empty output means none. To find where a name is used, `kubectl get selfservicekrateoes.composition.krateo.io -A
-o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,INSTANCE:.spec.instanceName`. Resolve a duplicate by
creating a new instance under a new name and deleting the old one; renaming in place is refused.

Proof: `tenant-capacity/hack/instance-name-proof.sh` (CI: `.github/workflows/instance-name-unique.yaml`) runs the red
and green paths against real Kyverno on kind, and a mutant with the check inverted.

