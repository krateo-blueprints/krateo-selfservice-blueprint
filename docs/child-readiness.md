---
type: Decision
title: Child readiness (hold a SelfserviceKrateo at Creating until the child portal's pods are Ready)
description: How the selfservice-status RESTAction reports whether a tenant's child Krateo frontend, authn and snowplow pods are Ready, the health statusDataTemplate entry (one of the fourteen in the component entry file the platform installer must carry) that projects it into Ready, and what core-provider does with it.
tags: [status, readiness, restaction, statusDataTemplate, health, vcluster]
timestamp: 2026-11-28T00:00:00Z
---

# Child readiness

## Why

A `SelfserviceKrateo` reports `Ready=True` about 3.5 minutes after it is created, and the child portal
serves about 6 minutes later. Its only gating child is the nested `Vcluster` composition, and that is
Ready when the vcluster StatefulSet answers `/readyz`: the virtual control plane. Nothing waits for the
child Krateo that vcluster's init stage then installs inside it. A user who opens the child URL in that
gap gets `503 no healthy backends`.

## What this chart provides

The `selfservice-status` RESTAction (`selfservice-status/templates/restaction.yaml`) keeps its `portal`
stage unchanged and gains two stages, so `.api` now carries three keys.

| Stage | Reads | Produces |
|---|---|---|
| `portal` | the composition's portal HTTPRoute | unchanged: the HTTPRoute list the url, plan, expiresAt and urlLabel mappings read |
| `vcluster` | `vclusters.composition.krateo.io/<vclusterCompositionVersion>` (default `v0-37-9`) in the composition's namespace, label `krateo.io/composition-id=<id>` | `{name}`: the vcluster Helm release name |
| `childPods` | pods in the composition's namespace, label `vcluster.loft.sh/managed-by=<name>` (`dependsOn: vcluster`) | `{ready, components, message}` |

How the vcluster is found: core-provider's post-renderer stamps `krateo.io/composition-id` (the
composition UID) on every object a composition renders, the Vcluster CR included, and the status
RESTAction already receives that id. The name it returns is the CR's `krateo.io/release-name` label,
falling back to `metadata.name`; the chart pins that label to the instance name, and vcluster stamps the
same value on every pod it syncs to the host as `vcluster.loft.sh/managed-by`.

`childPods.ready` is true only when each of `frontend`, `authn` and `snowplow` (label
`app.kubernetes.io/name`) has at least one live pod and every live pod has condition `Ready=True`. A
missing pod is not ready. Pods that are terminating or in phase `Failed`/`Succeeded` are ignored, so a
rollout or an evicted pod does not hold the answer. `components` maps each name to `Ready`, `NotReady` or
`Missing`, and `message` names what is holding it back, for example
`child portal not ready: frontend has no pod yet, snowplow is not Ready`.

Both new stages are `continueOnError`, so a failure in them never costs the portal URL, plan or
deadline.

## The entry the installer carries

The `health` entry is one of fourteen `statusDataTemplate` entries of the component entry the platform installer registers
SelfserviceKrateo with. The whole entry (`apiRef`, `upgradePolicy` and the fourteen entries, expressions and schemas) is one file,
`selfservice-status/component-entry/selfservice-krateo.component-entry.yaml`
(tested by `selfservice-status/tests/component-entry.sh`, attached to every release as `selfservice-krateo.component-entry.yaml`). This
chart does not render the CompositionDefinition and the installer does not write the entry: **the installer must carry the file
as it is**, or the portal shows no address, plan, expiry or health for a tenant. Unlike the scalar entries (url, plan, expiresAt,
assistant, assistantReason, gitLogin), `health` declares a `schema`.

The `schema` is required, and it must be exactly the one in the file. core-provider types a status field from its `schema`
first, then from preserve-unknown (`preserveUnknownFields: true`, or `type: object`/`array`), then from a
scalar `type`, and falls back to `string`. An untyped `statusDataTemplate` entry is typed `string` (since core-provider 2.12.0), so `health` must
declare its schema: without it the composition fails with `health in body must be of type string`. With the exact schema the apiserver also rejects a mistyped
`ready` at write time, which `preserveUnknownFields: true` would let through. `ready` must be a JSON
boolean, not a string, and `{}` (the ready verdict) is valid because no property is required.

The expression between `${ ` and ` }` is `selfservice-status/tests/health-expression.jq`, and
`selfservice-status/tests/component-entry.sh` fails if the entry file and that file differ.

It reports live health: each resync projects the current pod readiness, so a child that was Ready and later
has a pod NotReady moves the composition back to `Ready=False` and returns to the rollup when it recovers.
The reason stays `Creating` (the only reason the schema and core-provider's projected-health document); the
message says which pod is held back.

What it does, in order:

1. **Not ready.** If the child answered and a pod is missing or NotReady, it projects
   `{ready: false, reason: "Creating", message: ...}`, which core-provider turns into
   `Ready=False`/`Creating` with that message.
2. **Ready.** If all three are Ready it projects `{}`, which hands the verdict back to the generic
   rollup. It never projects `{ready: true}`: that is not neutral. core-provider honours it as evidence
   when the rollup has none, so it would declare the composition healthy on the strength of three pods.
3. **No answer.** If `.api` has no usable `childPods` (see below) or the vcluster was not found, it
   produces no output.

## What core-provider does (2.13.135)

Read from `docs/how-to/projected-health.md` and `go/composition-dynamic-controller/internal/composition/support.go`
at core-provider 2.13.135.

- `status.health` with `ready: false` and `reason: Creating` gives `Ready=False`/`Creating` with the
  message. A child the rollup positively saw failed still wins (`Unavailable`).
- `{}` has no `ready` key, so `readProjectedHealth` finds no opinion and the rollup decides. The
  projection writes the mapping's value over `.status.health` as a whole, so `{}` also removes an earlier
  `{ready: false, ...}`.
- An expression with **no output** leaves `.status.health` untouched. That is why step 4 produces none
  rather than `{}`: after an earlier `Creating`, a transient failure keeps the composition at `Creating`
  instead of letting it slip to the rollup.
- When the apiRef cannot be resolved at all (authn unreachable or refusing the token, snowplow failing),
  `setStatus` leaves `.api` out of the projection source and records `ApiResolved=False`. Mappings that
  read `.api` are skipped, including this one, so `status.health` is not written: absent on a new
  composition, unchanged on an existing one. It can never become ready because of it.
- When the resolve succeeds but a `continueOnError` stage fails, `.api` is projected without that stage's
  key, `ApiResolved` is `False`/`ApiPartiallyResolved` naming the stage, and `status.unrefreshedFields`
  lists the fields this pass could not refresh. The expression sees no `childPods` and produces nothing.
- The cost of "no answer" while a composition is new is the old behaviour: the generic rollup decides, so
  `Ready` can come early. This gate only ever makes `Ready` later, never earlier.

## The cause, and the parts that are expected

Since 0.2.169 the stages also say WHY: a fifth stage, `childCause`, reads the ConfigMap the child's `installer-cause` reporter writes, and the
`vcluster` stage reads which parts the child is meant to run (`selfservice.krateo.io/expected-parts`). `health` then names a part that has no
pod as missing whatever the features, appends the cause with a hint, and `childPlatform` counts what is missing as not ready and says
`installing`. All of it is in [child-cause](./child-cause.md).

## Live health, not a latch

The verdict is recomputed on every resync from the child's current pods. The point of the report is that the
parent sees a child that is NotReady now, including after it was once Ready; a latch would hide exactly that.

- A transient `Ready=False` from a probe blip or a rolling update shows as `Ready=False` for as long as it
  lasts, with the message naming the pod.
- A partial resolve that drops `childPods` produces no output, so `status.health` keeps its last value
  rather than flapping.
- Because the entry is written on every pass, a `{ready: false}` left by an earlier pass is replaced by `{}`
  as soon as all three pods are Ready again.

## RBAC

core-provider generates the read grants for the apiRef itself: with `apiRefRBAC.enabled` (the chart
default) it asks snowplow's `GET /rbac` for the RESTAction's read set and binds the rows to the group
`krateo:cdc:<resource>-<apiVersion>` (the per-composition identity of the composition-dynamic-controller;
no tenant holds it). Nothing is added to this chart.

Evidence (checked with the snowplow and core-provider owners):

- snowplow, `InspectReadSet` on main at `afce5e7c`: the three paths give namespaced `list` rows when the
  extras carry `compositionNamespace`, `(.x // "")` behaves like a bare `.x`, and the stage that depends on
  another stays namespaced. See `inspect_1617_namespace_kept_test.go` and `rbac_namespace_kept_1617_test.go`.
- core-provider, `restactionrbac/compose.go` lines 30 to 60: when the CompositionDefinition deploys,
  namespaced and namespace-unknown rows produce no grant. Per composition they become a Role in the
  composition's namespace. Only rows still unresolved with a composition's extras reach
  `status.apiRefRBAC.clusterWide`.
- Caveat: `vclusters` at `composition.krateo.io/<vclusterCompositionVersion>` must be served before this CompositionDefinition
  deploys, or `GET /rbac` answers 422 and no RBAC is generated.

Since core-provider 2.13.138, a read whose namespace comes from the composition's extras
(`compositionNamespace`) becomes a `Role` and `RoleBinding` in that namespace, not a cluster-wide grant.
A tenant must never hold a cluster-scoped grant, so every path of this RESTAction is written to be placed
that way:

- Each path is namespaced, and its namespace segment is `(.compositionNamespace // "")`: from the
  composition's extras, never from a prior stage's output and never a cluster-scoped list.
- The only value `childPods` takes from the `vcluster` stage is the `labelSelector` value in the query
  string. That does not move the namespace, so the row stays a concrete `list pods` in the composition's
  namespace.

The reads, all in the composition's namespace: `get`/`list` `httproutes.gateway.networking.k8s.io`,
`list vclusters.composition.krateo.io`, `list pods`. After an upgrade, the CompositionDefinition's
`status.apiRefRBAC.clusterWide` must be empty and `status.apiRefRBAC.namespaces` must contain the
composition's namespace. `restaction_test.yaml` fails if any path is cluster-scoped or takes its namespace
from a stage.

Enumerability: `GET /rbac` answers 422, and the CompositionDefinition stops with `ApiRefRBACComplete=False`,
if any stage cannot be enumerated. The stages stay enumerable: a static group, version and resource, an
empty default on every interpolated segment, no iterator over upstream data. The `vclusters` row is also
validated against discovery, so the `vcluster` CompositionDefinition (the `composition.krateo.io/v0-37-9`
CRD) must exist before the selfservice-krateo CompositionDefinition is deployed; core-provider retries
until it does.

## The Vcluster version is static, on purpose

The `vcluster` stage's path carries the served version of the Vcluster composition
(`composition.krateo.io/v0-37-9`). Reading it from the composition's `status.managed`, or from another stage, is
not possible: core-provider asks snowplow for the read set (`GET /rbac`) before any composition exists, and a
path whose version is not static is not enumerable, so the answer is 422 and the CompositionDefinition stops with
`ApiRefRBACComplete=False`.

So the version is one declared value, `vclusterCompositionVersion` in `selfservice-status/values.yaml` (schema:
`v<major>-<minor>-<patch>`), and the template holds no literal. `chart/templates/vcluster.yaml` emits the Vcluster
at the same version. The two charts ship from this repository under one tag and the installer must pin them to
that same tag. `hack/check-vcluster-version.sh`, run by the lint workflow, fails when the value and the emitted
apiVersion differ, and when the template regains a literal. When the Vcluster composition is bumped, change both
files in one commit.

## Limits

- Frontend, authn and snowplow Ready is a proxy. Snowplow can still answer 404 for the portal's layout and
  some widgets for a while after its pod is Ready, because the child installer is still installing them.
  Closing that gap needs a signal from inside the child.
- The `vcluster` stage names the Vcluster CRD version `v0-37-9`, the one `chart/templates/vcluster.yaml`
  emits. Changing the substrate's CRD version means changing the path here.
- The child pods are matched by the `app.kubernetes.io/name` label vcluster copies from the child's own
  pods: `frontend`, `authn`, `snowplow`.

## Ships in

`selfservice-status` is released with the blueprint's tag. The component entry (`selfservice-status/component-entry/selfservice-krateo.component-entry.yaml`, with its `schema`) is the release asset
`selfservice-krateo.component-entry.yaml`; the platform installer carries it for `selfservice-krateo`, after that tag is pinned.
