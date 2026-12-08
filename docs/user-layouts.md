---
type: Decision
title: Per-person dashboard layouts (one ConfigMap per human, writable only by that person)
description: The user-layouts platform chart, a Kyverno GeneratingPolicy that gives every human sign-in one dashboard-<hex> ConfigMap with a Role and RoleBinding scoped to that single ConfigMap, never deletes a layout, and never writes the layout data itself.
tags: [dashboard, layout, kyverno, generatingpolicy, authn, platform]
timestamp: 2026-11-30T00:00:00Z
---

# Per-person dashboard layouts

## Why

A person's dashboard layout needs a place to live that only that person can change, that survives
sign-ins and chart upgrades, and that no policy or uninstall can delete.

## How

The `user-layouts` chart (`oci://ghcr.io/krateo-blueprints/charts/user-layouts`) is a **platform
singleton**. The chart has no off switch of its own: it renders the objects below at its defaults, and
`enabled: false` fails the render (the key is kept so existing values stay valid). To turn layouts off, do not
install the chart: disable the feature that installs it. It renders:

- Namespace `krateo-user-layouts` (the `namespace` value), annotated `helm.sh/resource-policy: keep`,
  so `helm uninstall` never deletes anyone's layout. The chart creates it, not the policy.
- GeneratingPolicy `krateo-user-layouts` (`policies.kyverno.io/v1`).
- A namespaced Role and RoleBinding in that namespace for Kyverno's background controller, and two
  read-only Secret-read ClusterRoles aggregated into Kyverno's controllers (see "Kyverno's own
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

### Why `synchronize` is off

In Kyverno 1.19.2 every path in a GeneratingPolicy that deletes downstream objects (the trigger being
deleted, a trigger that stops matching, stale cleanup, deleting the policy) is gated on
`synchronize`. With it off, nothing can delete a layout, so signing out, deleting a session Secret,
or removing the policy never loses one. `orphanDownstreamOnPolicyDelete` is on as well. The cost is
that a changed Role or binding is applied on the next trigger or background scan
(`generateExisting` is on), not instantly.

### Kyverno's own permissions

- The background controller gets create, update, patch, get, list and watch on ConfigMaps, Roles
  and RoleBindings through a **namespaced** Role and RoleBinding in the layouts namespace only (the
  service account is the `kyvernoRbac.backgroundControllerServiceAccount` value). The Role also
  holds `configmaps` get/update/patch there, which RBAC escalation prevention requires before
  Kyverno may create the per-person Roles. No delete verb.
- Two read-only ClusterRoles (Secret get/list/watch) are aggregated into the background and reports
  controllers. They cannot be namespaced: the trigger is read cluster-wide, and Kyverno 1.19.2's
  readiness check asks the reports controller for get, list and watch on the trigger kind with no
  namespace (`pkg/controllers/policystatus/controller.go:558-574` at v1.19.2). Each has a switch
  (`kyvernoRbac.*SecretRead`) for when another chart already grants it.

## Tests

- `helm unittest user-layouts`: the render at defaults, `enabled: false` failing, the namespace keep annotation,
  the Role and RoleBinding shapes, no ClusterRole bound to a person.
- `user-layouts/hack/kyverno-test.sh` runs the Kyverno CLI (v1.19.2) against the rendered policy:
  the five vectors above, and a differential negative suite (a control beside a non-human Secret, a
  Secret with no principal label, a legacy name, a step-up Secret, a Secret outside `krateo-system`
  and a name over 63 characters).

Not provable offline: that a sign-in re-apply leaves saved `data` untouched, and that the policy
reports ready with these grants. Both need a live Kyverno 1.19.2.
