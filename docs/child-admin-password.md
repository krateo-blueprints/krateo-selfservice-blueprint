---
type: Runbook
title: The child admin's password
description: The child admin's password is generated in the tenant's namespace and synced into the child, never held by a composition; who can read it, how an existing tenant moves over without a lockout, what restarts.
tags: [child, admin, password, external-secrets, vcluster, migration]
timestamp: 2026-12-17T00:00:00Z
---

# The child admin's password

The password of the child portal's built-in `admin` is generated inside the platform and never written into a composition, a values file or a ConfigMap. Anything that can read a `SelfserviceKrateo` can read its spec; a credential there is readable by all of them, and by everything that copies a spec (the `Vcluster` the chart renders also stores its init manifests as the child's last-applied state, and the Helm release keeps every render).

This applies with parent SSO **off**. With parent SSO on nothing changes: the child generates its own break-glass password inside the child ([configuration](./configuration.md#tenants-with-parent-sso)).

## Design

```
tenant host namespace (tenant-<owner>)                  child (vcluster)
  Password        <instance>-admin-password   (generator, length 32, no symbols)
  ExternalSecret  <instance>-admin-password   refreshInterval "0": made once
        |  creationPolicy Owner
        v
  Secret          <instance>-admin-password   type basic-auth, key password
        |  Vcluster spec.sync.fromHost.secrets.mappings.byName
        |  "/<instance>-admin-password": "krateo-system/admin-password"   (one object, one way)
        v
                                                Secret krateo-system/admin-password
                                                  read by authn through the User's passwordRef (secretKeyRef)
```

- The generator is External Secrets' `Password` generator, the pattern the next LLM key of a rotation uses ([llm-key-rotation](./llm-key-rotation.md)). External Secrets 2.14 or later is a prerequisite of a tenant with parent SSO off, as it already is for the other credentials the platform delivers.
- It reaches the child by vcluster `sync.fromHost`, as the LLM key, the registry pull credential and the git credential do. The mapping names one object, so nothing else in the host namespace is exposed. The sync is one way: an edit made inside the child is put back from the host. To change the password, change the host Secret (below), never the child's copy.
- The Vcluster spec holds no value, only the mapping. The composition keeps at most `childAdmin.username` (no credential) and `childAdmin.displayName`.
- Names are derived, never chosen: the host Secret is `<instance>-admin-password` in the composition's namespace.

## Who can read it

Nobody through a composition. The host Secret is a Secret in the tenant's namespace: **tenants are never granted Secrets** ([tenant-access](./tenant-access.md)), so only the platform operators' own RBAC reads it. A cluster-admin of the child can read `admin-password` inside the child.

There is **no tenant-side reveal today**. For a platform with parent SSO on none is needed: the first admin signs in through the parent Keycloak with their own account, and the built-in `admin` is only break-glass. For parent SSO off, the operator who onboards the tenant hands the password over through a channel of their own, reading it with their RBAC at that moment (`kubectl -n tenant-<owner> get secret <instance>-admin-password -o jsonpath='{.data.password}' | base64 -d`), and nothing in a composition or in this chart prints it. A one-time reveal in the portal under the tenant's own RBAC would need a new component (a RESTAction reading the Secret once, behind step-up, and recording the read); this chart does not add one. The platform ships neither today, and no "update password on first login" exists for the child's built-in `admin`; the two are follow-ups outside this repository.

## What is refused, what is kept

| | |
|---|---|
| `childAdmin.password` on a **new** composition | refused by the CRD: `childAdmin.password is no longer accepted: ...` (a CEL rule on `childAdmin`) |
| `childAdmin.password` on an **existing** composition | kept in the object (Kubernetes re-checks a rule only when the field it is on changes), read once by the chart, never rendered again |
| parent SSO on and a password | refused by the render, as before |

## Migration of an existing tenant

An earlier release seeded the password as a Secret inside the `Vcluster` spec's init manifests, so it sat in the composition **and** in the `Vcluster` spec. One render of this release carries it across:

1. The host Secret `<instance>-admin-password` is created with the **same value**, as a Secret rendered by the release (base64 in `data`), labelled `krateo.io/admin-password-source: adopted`. The value is read, in this order, from: the host Secret itself when it is already adopted; the composition's deprecated `childAdmin.password`; the live `Vcluster`'s init manifests (a tenant whose composition no longer carries the field, which therefore needs no edit first).
2. The `Vcluster` spec loses the seeded Secret and gains the sync mapping. vcluster deletes an init-manifest object once it leaves the manifests and creates the synced one from the host; both have the same name and value, so the child's `admin-password` is the same at the end.
3. Every later render finds the adopted host Secret and keeps rendering it, whatever the composition says. `childAdmin.password` can then be removed from the composition at any time; the value that remains readable there is the old one, so **rotate it** after the migration (below).

**Lockout risk.** The password never changes in this step, so the current admin keeps signing in. The one exposure is a short window while vcluster deletes the init-manifest copy and creates the synced one; `hack/kind-child-admin-password.sh` samples the child's Secret every second through the upgrade, asserts that no sample holds a different password, and prints the measured gap. The render fails closed rather than generate a new password when it cannot be sure none exists: an upgrade whose namespace cannot be read (lookups not answering), or live init manifests that name `admin-password` but give no readable value.

**Restart.** Yes, once. The `Vcluster` spec changes (the manifest Secret leaves, the sync mapping arrives), and vcluster hashes its config, so each existing child's control plane restarts once with this release, as with any release that changes the spec. Workloads in the child keep running; a pod already running keeps the value it read.

**The old value.** It stays where it was until someone removes it: in the composition (`childAdmin.password`, until the operator edits the field out), in superseded Helm release history Secrets and in the old `vc-config-<instance>` of the previous revision until they age out. It is a credential that has been readable by composition readers, so it must be treated as exposed: rotate it.

## Rotating the password

Remove `childAdmin.password` from the composition first (a render that still finds it would adopt it again), then delete the host Secret `<instance>-admin-password` and let the next render run. With no Secret, no field and no live seed, the render produces the generator, External Secrets creates a new password, and the sync replaces the child's `admin-password` with it. The admin then signs in with the new password; hand it over as above. A Secret that was generated (not adopted) is rotated the same way, by deleting it: the ExternalSecret recreates it with a new value. Existing sessions are not ended by the change.

## A mapped host Secret that a child pod uses

An observation from vcluster 0.37.9 (read from its source and from CI runs on kind), not a guarantee of any vcluster version.

A `sync.fromHost` mapping copies the host Secret into the child. If a pod in the child also references that Secret (`secretKeyRef`, `envFrom` or a volume), vcluster's own `sync.toHost` secrets syncer treats it as used and keeps a host copy of it too, so the same Secret is synced in two directions at once. Nothing in the vcluster configuration turns the second direction off for one mapped Secret.

An update in place is safe: the host value reaches the child, and an edit made in the child is put back from the host. What was seen is a rare race when the host Secret is deleted and created again under a running pod that references it. The two syncers delete and re-create each other's copy several times a second, and now and then the child ends on the old value, or the Secret goes missing, until something touches it again. Measured on kind with a pod-referenced consumer: about 1 stale child copy in 190 delete-and-re-create cycles, no stale copy in 260 in-place updates. Restarting the vcluster pod just before the re-make made no difference (0 of 20, against 0 of 20 without a restart). The race could not be made to happen on demand, so it cannot be a must-fail test; `hack/kind-child-admin-password.sh` avoids it by stopping the consumer first and waiting until the child copy is gone.

The rule for operators:

- Update a mapped host Secret **in place** (`kubectl patch`, or `kubectl apply` of the same object).
- Do not delete and re-create a host Secret that a child pod uses. If it has to be done, stop the consumer in the child first, wait until its pod is gone, delete the host Secret, wait until the child copy is gone, make the new one, and start the consumer.
- The child admin's own password Secret is not pod-referenced (the child's authn reads it through the API), so rotating it by deletion, as above, does not meet this race. A Secret that something in the child does mount or reference does.

The child's LLM client key (`llm-client-credential`, synced from the host Secret `<instance>-llm-client`) is such a Secret: the voice UI mounts it as a volume, and every kagent Agent pod reads it as the env var `OPENAI_API_KEY` through a `secretKeyRef`. Key rotation (`docs/llm-key-rotation.md`) updates the host Secret in place, which is the safe way. A consumer that reads it as an env var keeps the old value until its pod restarts; the kagent secret hash rolls the agent pods when the data changes, and the voice UI's mounted file follows by itself.

## Checks

- `chart/tests/child_admin_password_*_test.yaml` (helm unittest): the generator and ExternalSecret, the sync mapping, no object but the host Secret carries the password (plain or base64), adoption from the composition and from the live `Vcluster`, an adopted Secret kept, fail closed.
- `hack/check-rendered-credentials.sh` scans every rendered chart for credential-shaped values in objects that are not Secrets (a literal under a credential key, or a known credential shape, also inside the YAML text a `Vcluster` carries), with a self-test that plants one.
- `hack/kind-child-admin-password.sh` (workflow `child-admin-password-kind`): a real vcluster and External Secrets on kind. An existing tenant keeps the same password through the migration; a new tenant gets a generated one, the sync puts it into the child, a consumer reads it by `secretKeyRef` and a mounted file.
