---
type: Decision
title: Per-person dashboard layouts (one ConfigMap per human, writable only by that person)
description: The user-layouts platform chart, two Kyverno GeneratingPolicies that give every human sign-in one dashboard-<hex> ConfigMap with a Role and RoleBinding scoped to that single ConfigMap, never write the layout data themselves, and remove a person's objects when the person is removed.
tags: [dashboard, layout, kyverno, generatingpolicy, authn, platform]
timestamp: 2026-11-30T00:00:00Z
---

# Per-person dashboard layouts

## Why

A person's dashboard layout needs a place to live that only that person can change, that survives
sign-ins and chart upgrades, and that goes away only when the person is removed (never on an uninstall).

## How

The `user-layouts` chart (`oci://ghcr.io/krateo-blueprints/charts/user-layouts`) is a **platform
singleton**. The chart has no off switch of its own: it renders the objects below at its defaults, and
`enabled: false` fails the render (the key is kept so existing values stay valid). To turn layouts off, do not
install the chart: disable the feature that installs it. It renders:

- Namespace `krateo-user-layouts` (the `namespace` value), annotated `helm.sh/resource-policy: keep`,
  so `helm uninstall` never deletes anyone's layout. The chart creates it, not the policy.
- Two GeneratingPolicies (`policies.kyverno.io/v1`) on the same trigger: `krateo-user-layouts` generates the
  ConfigMap (synchronize **off**), `krateo-user-layouts-access` generates the Role and RoleBinding
  (synchronize **on**).
- DeletingPolicy `krateo-user-layouts-gc` and its RBAC (see "Lifecycle"). Switch: `gc.enabled` (default
  true); sweep interval: `gc.schedule` (default every 5 minutes).
- A namespaced Role and RoleBinding in that namespace for Kyverno's background controller, and
  read-only ClusterRoles (Secret read, Role and RoleBinding read) aggregated into Kyverno's controllers (see "Kyverno's own
  permissions"). Nothing here is bound to a person.

### Who gets a layout

The trigger is the one `tenant-onboarding` uses: a Secret in `krateo-system`, on CREATE and UPDATE,
labelled `authn.krateo.io/principal: human`, whose name is the annotation
`authn.krateo.io/username` plus `-clientconfig` (the canonical session Secret) and fits a label
(at most 63 characters). Only **people** get layouts: a Secret whose principal is not `human`, a
legacy-named Secret, a `-clientconfig-stepup` Secret and a Secret outside `krateo-system` never match.
There is no tenant-group condition: admins get a layout too.

This needs authn to stamp the `authn.krateo.io/principal` label and the
`authn.krateo.io/username` annotation, and to name the Secret after the exact username (authn's
"exact usernames" mode). The `authn.krateo.io/username-label` is not needed: the name comes from a
hash.

### The naming contract

Let `u` be the annotation `authn.krateo.io/username`, exactly, with no normalisation (case, dots and
non-ASCII characters all count). Let `hex` be the first 16 characters of the lowercase hex SHA-256
of the UTF-8 bytes of `u` (NFC form). In Kyverno CEL: `hash.sha256(u).substring(0, 16)`.

Everything below is in namespace `krateo-user-layouts` and named `dashboard-<hex>`:

| Kind | Content |
|---|---|
| ConfigMap | label `krateo.io/layout-owner: <hex>`, annotation `krateo.io/layout-username: <u>`, **no `data` key** |
| Role | one rule: `configmaps`, `resourceNames: [dashboard-<hex>]`, verbs `get`, `update`, `patch` |
| RoleBinding | to that Role, subject `kind: User`, `apiGroup: rbac.authorization.k8s.io`, `name: <u>` |

No create, delete or list verb, and never a ClusterRole or ClusterRoleBinding for a person.

### Hash vectors

For a consumer that computes the same name. Verified against Python
`hashlib.sha256(u.encode("utf-8")).hexdigest()[:16]` and against the Kyverno CLI v1.19.2 output.
The non-ASCII value is `Zo` + U+00EB + `.M` + U+00FC + `ller` (NFC).

| Username `u` | `hex` | ConfigMap name |
|---|---|---|
| `alice` | `2bd806c97f0e00af` | `dashboard-2bd806c97f0e00af` |
| `john.doe` | `30f69670bba25e88` | `dashboard-30f69670bba25e88` |
| `Alice.Smith` | `2ece82500f534e45` | `dashboard-2ece82500f534e45` |
| `Zoë.Müller` | `a3de12a9387a4b55` | `dashboard-a3de12a9387a4b55` |
| `admin` | `8c6976e5b5410415` | `dashboard-8c6976e5b5410415` |

Note that a Kubernetes Secret name must be lowercase ASCII, so a trigger Secret for the uppercase and
non-ASCII usernames cannot exist in a real cluster as `<u>-clientconfig`; the policy's behaviour for
them is exercised by the offline suite, and the vectors pin the hash for a consumer.

### Why there is no `data` key

The policy applies with server-side apply. Turning `synchronize` off does not stop that: every
trigger UPDATE (a sign-in rewrites the session Secret) re-applies the object and updates, in place,
the fields the policy owns. If the policy generated any `data`, the next sign-in would overwrite the
person's saved layout. The generated ConfigMap therefore has no `data` key at all: the policy owns
no data field, and what the person writes (as another field manager) survives every re-apply. The
person's own Role lets them `update` and `patch` it.

### Why two policies

The ConfigMap and the Role/RoleBinding need opposite `synchronize` settings.

- **The ConfigMap cannot synchronize.** With `synchronize` on, Kyverno 1.19.2 watches every downstream
  object it generated and, whenever one differs from the copy it generated, writes the generated copy back
  (`pkg/background/gpol/dynamic_watcher.go`, `handleUpdate` and `revertDownstream`). The comparison includes
  `data`, so the portal's write of a saved layout is reverted within a second. Measured on kind with Kyverno
  v1.19.2: a layout written by another field manager was back to empty two watch events later
  (resourceVersions 2974 then 2976).
- **The Role and RoleBinding should synchronize.** They hold no user data, so the revert is harmless, and
  synchronize is the only mechanism that deletes them the moment the trigger Secret is deleted (measured:
  gone in about half a second) and that undoes a hand edit.
- **A single DeletingPolicy for everything** was the first design. It works, but Kyverno 1.19.2 may stop
  sweeping after a failed sweep (see "Lifecycle"), and that would delay removing a person's Role and
  RoleBinding, which is what makes the sign-in service refuse that username. So the Role and RoleBinding
  do not depend on it.

`orphanDownstreamOnPolicyDelete` is on for both, so deleting a policy never deletes anyone's objects. The
cost of the sync-off ConfigMap policy is that a changed ConfigMap label is applied on the next trigger or
background scan (`generateExisting` is on), not instantly.

### Lifecycle

- **Created** when the person's `<username>-clientconfig` Secret is created or updated (every sign-in).
  Re-triggers re-apply the Role, RoleBinding and the ConfigMap's metadata only; the layout `data` the
  portal wrote is never part of what the layout policy applies, so it survives every re-trigger,
  background scan, policy update and chart upgrade.
- **Removed** when the person is removed. authn creates `<username>-clientconfig` on first sign-in and only
  updates it afterwards, so "the Secret is gone" means the person was removed (a trial teardown, an
  offboarding). Whoever deletes the Secret (a teardown, or a later expiry policy), the objects follow:
  - the **Role and RoleBinding** are deleted by Kyverno itself, within about a second (synchronize);
  - the **ConfigMap**, with the saved layout, is deleted by the DeletingPolicy `krateo-user-layouts-gc` at its
    next sweep (`gc.schedule`, default 5 minutes).
  `-clientconfig-stepup` Secrets are not triggers and are ignored.
- **Recreated** when the Secret is created again: the three objects are generated fresh (an empty layout).
- **Edited by hand**: a Role or RoleBinding edit is reverted by synchronize.

**The DeletingPolicy is also the backstop for the Role and RoleBinding.** It selects the three kinds in the
layouts namespace that carry `generate.kyverno.io/policy-name` of either policy and deletes one only when all
three hold: its `generate.kyverno.io/trigger-*` labels say Secret / `krateo-system` / a name ending
`-clientconfig`; the `krateo-system` Namespace exists; and `resource.Get` of that Secret returns null. It
covers what synchronize cannot, each measured on kind:

- objects generated **before** the access policy existed (the previous chart). Kyverno's synchronize does
  not adopt an object another policy generated (`isManagedByPolicy`, `pkg/cel/libs/context.go`: the existing
  object must carry this policy's name label), so after an upgrade a live person's Role and RoleBinding stay
  under the old policy's label and are removed by the DeletingPolicy, at the next sweep, not instantly.
  Orphans left by people removed before the upgrade are removed by it as well. To move a live person to the
  synchronized path, delete that person's Role and RoleBinding (labelled
  `generate.kyverno.io/policy-name=krateo-user-layouts`) and touch the Secret (any sign-in does): they are
  regenerated under the access policy and the ConfigMap is untouched. This is optional;
- a Secret deleted while the background controller was restarting: synchronize finds the downstream objects
  in an in-memory cache (`DeleteDownstreams` walks `metadataCache`) that is filled only when a trigger is
  processed. Observed once on kind (a Secret deleted right after a restart left its Role and RoleBinding); the
  e2e run did not reproduce it, so it is a race, not a rule;
- a missed delete event.

**It only deletes on a NotFound.** `resource.Get` returns null only for a NotFound (kyverno/sdk
`extensions/cel/libs/resource/impl.go`); Forbidden, Unauthorized, a timeout and every other error are CEL
errors. Kyverno's DeletingPolicy engine returns an error for the object when a condition errors and the
sweep `continue`s past it without deleting (`pkg/controllers/deleting/controller.go`, `Handle` error branch),
so a failed lookup deletes nothing. The three checks are separate conditions, never joined with `||`
(`error || true` is true in CEL).

**Kyverno 1.19.2 may stop sweeping after a failed sweep.** After a sweep that returns an error, the cleanup
controller retries it about ten times within seconds and then drops the key; the schedule is re-queued only
after a successful sweep (`pkg/controllers/deleting/controller.go` `reconcile`, `pkg/utils/controller/run.go`
`handleErr`). Nothing is deleted meanwhile, which is safe but silent. This only delays removing orphan layout
data (and legacy or backstop Roles and RoleBindings); it never blocks a sign-in, because the access policy
removes the Role and RoleBinding by itself. Measured on kind: in one run, after the Secret read was denied
and then restored with the policy spec unchanged, no sweep ran for more than 6 periods and a cleanup
controller restart deleted the removed person's objects within 21 seconds; in another run the sweeps
resumed within 130 seconds of the grant coming back, so the behaviour is not deterministic. Detect a stopped
schedule: `kubectl get deletingpolicy krateo-user-layouts-gc -o jsonpath='{.status.lastExecutionTime}'` older
than a few `gc.schedule` intervals. Recover: `kubectl -n kyverno rollout restart
deploy/kyverno-cleanup-controller` (it sweeps at once).

**Grant to the cleanup controller** (`kyvernoRbac.cleanupControllerServiceAccount`, default
`kyverno/kyverno-cleanup-controller`), all namespaced Roles, never a ClusterRole:

| Where | What |
|---|---|
| `krateo-system` | `get` on `secrets`. Never `list`, never `watch`, nothing outside this namespace. |
| layouts namespace | `list`, `delete` on `configmaps`, `roles`, `rolebindings`. |

`protectManagedResources` must stay at Kyverno's default (off): the generated objects carry
`app.kubernetes.io/managed-by: kyverno`, which the DeletingPolicy skips when it is on.

### Kyverno's own permissions

- The background controller gets create, update, patch, get, list and watch on ConfigMaps, Roles
  and RoleBindings through a **namespaced** Role and RoleBinding in the layouts namespace only (the
  service account is the `kyvernoRbac.backgroundControllerServiceAccount` value), plus `delete` on Roles and
  RoleBindings only (synchronize deletes them; never ConfigMaps). The Role also holds `configmaps`
  get/update/patch there, which RBAC escalation prevention requires before Kyverno may create the
  per-person Roles.
- A read-only ClusterRole (`get`, `list`, `watch` on `roles` and `rolebindings`, cluster-wide) is aggregated
  into the background controller (`kyvernoRbac.backgroundControllerRbacRead`). Synchronize needs it:
  Kyverno's watch manager starts one cluster-wide watch per generated kind
  (`pkg/background/gpol/dynamic_watcher.go`, `startWatcherWithCache`), and on every event for an object it
  does not track it lists that kind cluster-wide by label (`handleUpdate`). Nothing narrower works: a
  namespaced grant leaves the watch failing with a forbidden error and the revert dormant (measured). The
  cost is that every Role or RoleBinding update anywhere in the cluster makes the background controller log
  an event and issue one labelled list.
- Two read-only ClusterRoles (Secret get/list/watch) are aggregated into the background and reports
  controllers. They cannot be namespaced: the trigger is read cluster-wide, and Kyverno 1.19.2's
  readiness check asks the reports controller for get, list and watch on the trigger kind with no
  namespace (`pkg/controllers/policystatus/controller.go:558-574` at v1.19.2). Each has a switch
  (`kyvernoRbac.*SecretRead`) for when another chart already grants it.

## Tests

- `helm unittest user-layouts`: the render at defaults, `enabled: false` failing, the namespace keep annotation,
  the Role and RoleBinding shapes, no ClusterRole bound to a person, and the DeletingPolicy and its grants.
- `user-layouts/hack/kyverno-test.sh` runs the Kyverno CLI (v1.19.2) against the rendered policy:
  the five vectors above, and a differential negative suite (a control beside a non-human Secret, a
  Secret with no principal label, a legacy name, a step-up Secret, a Secret outside `krateo-system`
  and a name over 63 characters).

- `user-layouts/tests/kind/lifecycle.sh` (workflow `user-layouts-lifecycle`): a kind cluster with Kyverno
  v1.19.2. It first installs the previous chart and upgrades (orphans from before are removed, live layouts
  untouched, a legacy user removed later loses everything, a legacy user migrates to the synchronized path).
  Then: Role and RoleBinding gone within seconds of the Secret deletion (latency measured) and the ConfigMap
  at the sweep; layout data written by another field manager byte-identical, with zero writes to the
  ConfigMap, Role and RoleBinding over re-triggers, policy re-applies, a chart re-apply and a 3 minute idle;
  a hand edit of the RoleBinding reverted; the RoleBinding subject is the exact username; a recreated
  Secret regenerates all three; with the cleanup controller's Secret read removed the ConfigMap is kept (two
  denied sweeps) and deleted once the read is back; a Secret deleted right after a background controller
  restart is still cleaned (backstop); the grants; a planted control (synchronize off, no DeletingPolicy)
  where the RoleBinding survives the trigger deletion; a live user untouched throughout.
