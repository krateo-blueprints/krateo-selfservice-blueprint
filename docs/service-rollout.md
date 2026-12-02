---
type: Decision
title: Service rollout (guard the admin record of how far each service is rolled out)
description: How the platform keeps the admin ConfigMap that records each service's rollout stage and tenants honest; the stage only moves forward, only after a passing test of the service's current record, and only by a rollout approver.
tags: [rollout, admission, kyverno, platform, guard]
timestamp: 2026-12-02T00:00:00Z
---

# Service rollout

## What it guards

One admin ConfigMap, `krateo-system/service-rollout` (namespace and name are chart values). It
records, per service `<svc>`, how far the service is rolled out. All values are strings in flat
keys:

| key | value |
|---|---|
| `<svc>.stage` | `platform`, `selected` or `all` (rank 0, 1, 2) |
| `<svc>.tenants` | comma-separated tenant usernames (used at stage `selected`) |
| `<svc>.last-test` | `Passed;<runId>;<finishedAt>` or `Failed;...` |
| `<svc>.tested-rv` | the `resourceVersion` of the service record the test ran against |

Each service also has a record ConfigMap `krateo-system/cmp-service-<svc>` (the prefix is the
`recordPrefix` value). Its `metadata.resourceVersion` is what a test is pinned to.

The `service-rollout` chart (in this repo, published as
`oci://ghcr.io/krateo-blueprints/charts/service-rollout`) is a **platform singleton**, installed
once on the parent. It renders one Kyverno `ValidatingPolicy`, `krateo-service-rollout`
(`policies.kyverno.io/v1`). It matches **CREATE, UPDATE and DELETE** of that one ConfigMap (by
name, and by namespace through a match condition) and nothing else. Any other ConfigMap is never
evaluated.

## The rules

1. **The stage only moves forward.** For every `<svc>.stage` in the old object: it must still be
   present, and its rank must not drop. Deleting the ConfigMap while any stage is above `platform`
   counts as removing it. Deleting a ConfigMap whose stages are all `platform` is allowed.
2. **Raising needs a passing test of the current record.** A raise is a new rank above the old one,
   or a new stage key above `platform`. It needs `<svc>.last-test` starting with `Passed` and
   `<svc>.tested-rv` equal to the current `metadata.resourceVersion` of ConfigMap
   `cmp-service-<svc>` (read with `resource.Get`). A missing record is a refusal, with the same
   message.
3. **Tenants, when the resulting stage is `selected`.** The list (split on `,`, trimmed, empty
   entries dropped) must not be empty; every name must have a Namespace labelled
   `krateo.io/tenant-user=<name>` (`resource.List`); and no name of the old list may be missing from
   the new one. At any other stage the tenants are not checked.
4. **`<svc>.last-test` and `<svc>.tested-rv` are written by the platform only.** Adding or changing
   either needs `request.userInfo.username` to equal Kyverno's background controller service
   account, `system:serviceaccount:<namespace>:<name>` (defaults `kyverno` and
   `kyverno-background-controller`). Nobody else can write a test result, an administrator
   included.
5. **Stage and tenants need an approver.** Adding, changing or removing any `<svc>.stage` or
   `<svc>.tenants` key needs the requester to be in one of the `approverGroups` (default
   `["admins"]`). The background controller never changes those keys, so it holds no exemption
   from this rule; rule 5 simply does not look at the keys it writes.

## What a requester sees

A refusal carries exactly one message. They are a contract with the portal, which shows them
unchanged. `<svc>`, `<old>`, `<new>` and `<names>` are substituted; `<names>` is the offending
tenants in the order the list gives them, joined with `, `.

```text
service-rollout: <svc>: lowering the stage from <old> to <new> is not allowed. Withdrawing a service is not supported yet.
service-rollout: <svc>: removing the stage is not allowed. Withdrawing a service is not supported yet.
service-rollout: <svc>: the stage can be raised only after a passing test of the current service record (last-test must be Passed for this version).
service-rollout: <svc>: stage selected needs at least one tenant.
service-rollout: <svc>: these tenants do not exist: <names>.
service-rollout: <svc>: removing tenants from a rollout is not allowed: <names>. Withdrawing a service is not supported yet.
service-rollout: <svc>: last-test and tested-rv are written by the platform only.
service-rollout: only rollout approvers can change a service's stage or tenants.
```

Kyverno prefixes them with `Policy krateo-service-rollout failed:`.

## Which message wins

A request that breaks several rules gets one message, chosen deterministically:

1. **The service.** The first violating service in sorted order (`api` before `web`; `web` before
   `web-ui`).
2. **The rule, within that service**, in this order:
   rule 4 (platform keys), rule 5 (approvers), rule 1 (stage never goes down or away), rule 2
   (a passing test), then rule 3 (no tenants, unknown tenants, dropped tenants, in that order).

Authorisation comes before content. A requester who may not touch a key is never given advice
about it, and never learns which tenants exist (rule 3 lists namespaces). Within the content
rules, the stage rule comes before the test rule and the test rule before the tenant rule, so the
message names the first thing to fix.

Every request re-checks every service at stage `selected` that the object names, not only the ones
it changed. A tenant Namespace that has since disappeared therefore blocks any write to a service
that lists it, until an approver fixes the list. Tenant namespaces are never deleted by the
platform, so this is a signal, not a routine.

## Withdraw is deliberately unsupported

Nothing here lets a stage go down, a stage key go away, a tenant leave a rollout, or the ConfigMap
be deleted once any service is rolled out. That is intentional and the messages say so. Withdrawing
a service will come as a reviewed exception: its own change, with its own rules and message, not a
way around these. Until then there is no override in this chart.

## Failure behaviour

The policy **fails closed** (`failurePolicy: Fail`, `validationActions: [Deny]`):

- **Kyverno down or unreachable:** the API server refuses every write to the ConfigMap. Reads, and
  every other ConfigMap, are unaffected.
- **A record Get or a Namespace list fails** (for example the RBAC below is missing): the write is
  refused with a policy error.

A stage cannot move while Kyverno is down. That is the intended trade-off.

## RBAC is not this chart's job

The chart creates no Role or ClusterRole. For the policy to read what it needs, Kyverno's
**admission controller** must be able to `get` ConfigMaps in the guarded namespace and `list`
Namespaces. Grant that where the rest of Kyverno's access is granted. The background controller
needs nothing from this chart: it is only the identity allowed to write the test keys.

## Install

Requires Kyverno 3.9.2 (Kyverno v1.19.2) on the parent.

```sh
helm install service-rollout oci://ghcr.io/krateo-blueprints/charts/service-rollout --version <tag>
```

| value | default | meaning |
|---|---|---|
| `config.namespace`, `config.name` | `krateo-system`, `service-rollout` | the guarded ConfigMap |
| `recordPrefix` | `cmp-service-` | the per-service record ConfigMap is `<prefix><svc>` in `config.namespace` |
| `approverGroups` | `["admins"]` | groups allowed to change a stage or tenants |
| `backgroundController.namespace`, `.name` | `kyverno`, `kyverno-background-controller` | the one identity allowed to write `last-test` and `tested-rv` |

The values schema is closed and rejects anything that could break out of a CEL string.

Stage values outside `platform`, `selected` and `all` are not a state this policy defines. It ranks
them below `platform`, so one can never be lowered into, but only an approver can write it. Keep
the writers (the portal) to the three values.

## Verified

- `service-rollout/tests/` (helm-unittest, run in CI): the policy renders as above, carries each
  message word for word, follows relocated values, and the schema rejects unsafe values.
- `service-rollout/hack/kyverno-test.sh` (the Kyverno CLI v1.19.2, run in CI) renders the chart and
  runs 77 cases, one per outcome of each rule, both ways: the raises, a stale or missing test, the
  lowering and the removal, DELETE with and without a rolled-out service, adding and dropping
  tenants, the background controller writing a test result and an administrator doing the same, a
  member changing a stage, the order in which violations are reported, and requests outside the
  guarded ConfigMap. Every denial's message is compared byte for byte, read from the CLI's detailed
  results (the CLI's own check compares only allow or deny).
- The CLI evaluates UPDATE with `oldObject` equal to the object, so a real change cannot be
  expressed. The policy reads the old state through one variable, `previous`; for UPDATE cases the
  script swaps that single expression for a read of a mocked ConfigMap holding the case's old data,
  and fails unless exactly one line differs from the chart's render. CREATE and DELETE cases run the
  render unchanged.
