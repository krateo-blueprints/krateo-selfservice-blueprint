---
type: Decision
title: Blueprint rollout (guard the admin record of how far each blueprint is rolled out)
description: How the platform keeps the admin ConfigMap that records each blueprint's rollout stage and tenants honest; the stage only moves forward, only after a passing test of the blueprint's current record, and only by a rollout approver.
tags: [rollout, admission, kyverno, platform, guard]
timestamp: 2026-12-02T00:00:00Z
---

# Blueprint rollout

## What it guards

One admin ConfigMap, `krateo-system/blueprint-rollout` (namespace and name are chart values). It
records, per blueprint `<name>`, how far the blueprint is rolled out. All values are strings in flat
keys:

| key | value |
|---|---|
| `<name>.stage` | `platform`, `selected` or `all` (rank 0, 1, 2) |
| `<name>.tenants` | comma-separated tenant usernames (used at stage `selected`) |
| `<name>.last-test` | `Passed;<runId>;<finishedAt>` or `Failed;...` |
| `<name>.tested-rv` | the `resourceVersion` of the blueprint record the test ran against |

Each blueprint also has a record ConfigMap `krateo-blueprint-records/blueprint-record-<name>` (the
prefix is the `recordPrefix` value, the namespace the `recordNamespace` value). Its
`metadata.resourceVersion` is what a test is pinned to.

The records live in their own namespace, not beside the guarded ConfigMap, because Kubernetes cannot
restrict `create` by name: with the records in `krateo-system`, the admins who write them would need
`create` on every ConfigMap in `krateo-system`. In a namespace of their own, that grant covers only
records. The guarded ConfigMap itself stays in `config.namespace`. The chart creates the record
namespace (see Install).

The `blueprint-rollout` chart (in this repo, published as
`oci://ghcr.io/krateo-blueprints/charts/blueprint-rollout`) is a **platform singleton**, installed
once on the parent. It renders one Kyverno `ValidatingPolicy`, `krateo-blueprint-rollout`
(`policies.kyverno.io/v1`). It matches **CREATE, UPDATE and DELETE** of that one ConfigMap (by
name, and by namespace through a match condition) and nothing else. Any other ConfigMap is never
evaluated.

## The rules

1. **The stage is valid and only moves forward.** Every `<name>.stage` in the new object must be
   `platform`, `selected` or `all`. For every `<name>.stage` in the old object: it must still be
   present, and its rank must not drop. Deleting the ConfigMap while any stage is above `platform`
   counts as removing it. Deleting a ConfigMap whose stages are all `platform` is allowed.
2. **Raising needs a passing test of the current record.** A raise is a new rank above the old one,
   or a new stage key above `platform`. It needs `<name>.last-test` starting with `Passed` and
   `<name>.tested-rv` equal to the current `metadata.resourceVersion` of ConfigMap
   `blueprint-record-<name>` in the record namespace (read with `resource.Get`). A missing record is a refusal, with the same
   message.
3. **Tenants, when the resulting stage is `selected`.** The list (split on `,`, trimmed, empty
   entries dropped) must not be empty; every name **added by this request** must have a Namespace
   labelled `krateo.io/tenant-user=<name>` (`resource.List`); and no name of the old list may be
   missing from the new one. At any other stage the tenants are not checked.

   *Added* means in the new list and not already listed while the stage was `selected`: on a create,
   or when the stage enters `selected`, every name counts as added. A name that was listed at
   `selected` is not looked up again. Each entry was checked when it was added, and a tenant's
   Namespace can go away later (the trial reaper removes the Namespaces of expired trials). Looking
   every listed tenant up on every write would let one removed tenant block every write to the
   ConfigMap, the background controller's test results included. The invariant is that nobody can
   *add* a tenant that does not exist.
4. **`<name>.last-test` and `<name>.tested-rv` are written by the platform only.** Adding or changing
   either needs `request.userInfo.username` to equal Kyverno's background controller blueprint
   account, `system:serviceaccount:<namespace>:<name>` (defaults `kyverno` and
   `kyverno-background-controller`). Nobody else can write a test result, an administrator
   included.
5. **Stage and tenants need an approver.** Adding, changing or removing any `<name>.stage` or
   `<name>.tenants` key needs the requester to be in one of the `approverGroups` (default
   `["admins"]`). The background controller never changes those keys, so it holds no exemption
   from this rule; rule 5 simply does not look at the keys it writes.

## What a requester sees

A refusal carries exactly one message. They are a contract with the portal, which shows them
unchanged. `<name>`, `<old>`, `<new>` and `<names>` are substituted; `<names>` is the offending
tenants in the order the list gives them, joined with `, `.

```text
blueprint-rollout: <name>: unknown stage <new>; use platform, selected or all.
blueprint-rollout: <name>: lowering the stage from <old> to <new> is not allowed. Withdrawing a blueprint is not supported yet.
blueprint-rollout: <name>: removing the stage is not allowed. Withdrawing a blueprint is not supported yet.
blueprint-rollout: <name>: the stage can be raised only after a passing test of the current blueprint record (last-test must be Passed for this version).
blueprint-rollout: <name>: stage selected needs at least one tenant.
blueprint-rollout: <name>: these tenants do not exist: <names>.
blueprint-rollout: <name>: removing tenants from a rollout is not allowed: <names>. Withdrawing a blueprint is not supported yet.
blueprint-rollout: <name>: last-test and tested-rv are written by the platform only.
blueprint-rollout: only rollout approvers can change a blueprint's stage or tenants.
```

Kyverno prefixes them with `Policy krateo-blueprint-rollout failed:`.

## Which message wins

A request that breaks several rules gets one message, chosen deterministically:

1. **The blueprint.** The first violating blueprint in sorted order (`api` before `web`; `web` before
   `web-ui`).
2. **The rule, within that blueprint**, in this order:
   rule 4 (platform keys), rule 5 (approvers), rule 1 (unknown stage, then the stage never goes down or
   away), rule 2
   (a passing test), then rule 3 (no tenants, unknown tenants, dropped tenants, in that order).

Authorisation comes before content. A requester who may not touch a key is never given advice
about it, and never learns which tenants exist (rule 3 lists namespaces). Within the content
rules, the stage rule comes before the test rule and the test rule before the tenant rule, so the
message names the first thing to fix.

## Withdraw is deliberately unsupported

Nothing here lets a stage go down, a stage key go away, a tenant leave a rollout, or the ConfigMap
be deleted once any blueprint is rolled out. That is intentional and the messages say so. Withdrawing
a blueprint will come as a reviewed exception: its own change, with its own rules and message, not a
way around these. Until then there is no override in this chart.

## Failure behaviour

The policy **fails closed** (`failurePolicy: Fail`, `validationActions: [Deny]`), and that is
**deliberate**, as befits an approval guard:

- **Kyverno's admission webhook unavailable:** every write to the guarded ConfigMap is rejected
  rather than allowed through. The blast radius is this one ConfigMap in one namespace; reads, and
  every other object, are unaffected. The remedy is restoring Kyverno, not changing the policy
  (do not relax `failurePolicy`).
- **A record Get or a Namespace list fails** (for example the RBAC below is missing): the write is
  refused with a policy error.

A stage cannot move while Kyverno is down. That is the intended trade-off.

## RBAC is not this chart's job

The chart creates no Role or ClusterRole. For the policy to read what it needs, Kyverno's
**admission controller** must be able to `get` ConfigMaps in the record namespace and `list`
Namespaces. Kyverno's default aggregated roles already grant both; if you restrict them, grant it
where the rest of Kyverno's access is granted. The background controller
needs nothing from this chart: it is only the identity allowed to write the test keys.

## Install

Requires Kyverno 3.9.2 (Kyverno v1.19.2) on the parent; measured on the target platform, the
prerequisite is Kyverno v1.19 or later with its admission controller able to `get` ConfigMaps in the
record namespace and `list` Namespaces. Kyverno's default aggregated roles grant both.

```sh
helm install blueprint-rollout oci://ghcr.io/krateo-blueprints/charts/blueprint-rollout --version <tag>
```

| value | default | meaning |
|---|---|---|
| `config.namespace`, `config.name` | `krateo-system`, `blueprint-rollout` | the guarded ConfigMap |
| `recordPrefix` | `blueprint-record-` | the per-blueprint record ConfigMap is `<prefix><name>` in `recordNamespace` |
| `recordNamespace` | `krateo-blueprint-records` | the namespace the record ConfigMaps live in; the policy reads records there only |
| `createRecordNamespace` | `true` | render the `recordNamespace` Namespace (kept on uninstall); set `false` when the installer pre-creates it |
| `approverGroups` | `["admins"]` | groups allowed to change a stage or tenants |
| `backgroundController.namespace`, `.name` | `kyverno`, `kyverno-background-controller` | the one identity allowed to write `last-test` and `tested-rv` |

The chart renders two objects: the policy and, unless `createRecordNamespace` is `false`, the record
Namespace, annotated `helm.sh/resource-policy: keep`. It holds blueprint records, which are data:
without `keep`, `helm uninstall` would delete the namespace and every record in it. This follows the
platform's pattern: namespaces that hold records carry `keep` (for example the access-requests
namespace); namespaces that hold only rendered objects do not. Helm reads `keep` from the live
object, so it must be present from the first render that creates the namespace; adding it in a later
upgrade does not protect a namespace that was created without it.

The values schema is closed and rejects anything that could break out of a CEL string.

## The consumer: exposed blueprints in a tenant's child catalog

The guard above only records how far a blueprint is rolled out. The `selfservice-krateo` chart
(`chart/templates/_helpers.tpl`, `selfservice-krateo.rolloutComponents`, called from
`chart/templates/vcluster.yaml`) reads that record and appends one entry per exposed blueprint to the
`components` of the child installer, so the blueprint appears in that tenant's child catalog.

**The switch.** `childKrateo.blueprintRollout.enabled`, default `false`. It is platform-owned, like the other
`childKrateo` platform fields: a SelfserviceKrateo that sets `childKrateo.blueprintRollout` is refused at
admission. Off, nothing is read and the component list is exactly the fixed one. `configNamespace`,
`configName`, `recordNamespace` and `recordPrefix` default to the `blueprint-rollout` chart's values
(`krateo-system`, `blueprint-rollout`, `krateo-blueprint-records`, `blueprint-record-`); change them together.

**Who is "this tenant".** `<name>.tenants` lists the values of the label `krateo.io/tenant-user` on tenant
Namespaces (the policy lists Namespaces with that label), that is the tenant owner's username, not a namespace
name. The render reads its own namespace (the one the composition lives in) and compares that label with the
list. A namespace without the label is never selected at stage `selected`; there is no fallback to the
namespace name. Stage `all` needs no label.

**What becomes an entry.** For each `<name>.stage` in the rollout ConfigMap, sorted by name:

| stage | entry |
|---|---|
| `all` | yes |
| `selected` | yes if this tenant is listed |
| `platform`, absent, unknown | no |

and only if the record `<recordPrefix><name>` in `recordNamespace` is approved: `chart.url` is
`oci://<registry path>/<chart>` and all four of `approved.by`, `approved.at`, `approved.version` and
`approved.digest` are present (written by a second admin through the portal's Approve step; the record
guard below enforces what an approval means). The entry renders the **approved** version, not the
registered or validated one: registering or validating a newer version later changes nothing a tenant
already has, and only a new approval moves it. A record without a full approval is skipped, not an error.
A name that clashes with a platform component is refused at registration by the record guard; the consumer
additionally skips the three names the child always renders (`otel-collector-daemonset`, `openstack`,
`krateo-auth-basic`). The entry is the installer's appended-component shape:

```yaml
  - name: <name>
    kind: <Chart name in PascalCase>   # openstack -> Openstack, krateo-auth-basic -> KrateoAuthBasic
    version: "<approved.version>"
    tier: catalog
    registerOnly: true
    repo: oci://<registry path>        # chart.url without its last segment
    chart: <last segment of chart.url>
```

**Fail closed.** With the switch on and a live render (the cluster lists namespaces), a missing rollout
ConfigMap fails the render with a message naming it: an empty list would make the child installer prune the
CompositionDefinition of every blueprint it had exposed, and core-provider would uninstall their instances.
A render with no cluster (`helm template`, the CI render) has every lookup empty: it renders no extra
entries and does not fail. The render also fails if the switch is on and `childKrateo.installer.version` is
below `0.3.751`.

**Withdraw is not supported, and the child must keep the CompositionDefinitions.** The guard refuses lowering
a stage or removing tenants, so an entry never legitimately leaves the list. If one did leave (a record
edited so it no longer validates, the ConfigMap restored from an old copy), the child installer would prune
its CompositionDefinition. The child installer stamps `helm.sh/resource-policy: keep` on the
CompositionDefinition of an appended `registerOnly` entry (installer #1342, first in installer `0.3.751`),
and Helm reads `keep` from the live object, so it must be stamped by a render before any entry could go.
Hence the floor of `0.3.751` for the child installer. The chart's default pin (`childKrateo.installer.version`,
`0.3.738`) is below it: raise it before turning the switch on. A kept CompositionDefinition whose entry is
gone keeps its instances but nothing rebuilds it.

**When a change reaches a child.** Changing the rollout ConfigMap does not change the SelfserviceKrateo, so
nothing triggers a render. The composition dynamic controller re-renders every resync interval (flag
`--resync-interval`, env `COMPOSITION_CONTROLLER_RESYNC_INTERVAL`, default 3 minutes): each observe runs a
Helm upgrade dry run with live lookups and compares the release digest. Expect an exposed blueprint to
reach a child within about one resync interval plus the child installer's own reconcile; no trigger is built
for it. A deployment that sets a longer interval on its controllers sees a proportionally longer lag.

Tests: `chart/tests/child_rollout_*_test.yaml` (helm-unittest with a faked cluster).

## Verified

- `blueprint-rollout/tests/` (helm-unittest, run in CI): the policy renders as above, carries each
  message word for word, follows relocated values (including a custom record namespace), the record
  Namespace renders on and off, and the schema rejects unsafe values.
- `blueprint-rollout/hack/kyverno-test.sh` (the Kyverno CLI v1.19.2, run in CI) renders the chart and
  runs 95 cases, one per outcome of each rule, both ways: the raises, a stale or missing test, the
  lowering and the removal, DELETE with and without a rolled-out blueprint, adding and dropping
  tenants (including a listed tenant whose Namespace is gone), unknown stage values, the background controller writing a test result and an administrator doing the same, a
  record with the right resourceVersion in the guarded ConfigMap's namespace not satisfying rule 2, a
  member changing a stage, the order in which violations are reported, and requests outside the
  guarded ConfigMap. Every denial's message is compared byte for byte, read from the CLI's detailed
  results (the CLI's own check compares only allow or deny).
- The CLI evaluates UPDATE with `oldObject` equal to the object, so a real change cannot be
  expressed. The policy reads the old state through one variable, `previous`; for UPDATE cases the
  script swaps that single expression for a read of a mocked ConfigMap holding the case's old data,
  and fails unless exactly one line differs from the chart's render. CREATE and DELETE cases run the
  render unchanged.
