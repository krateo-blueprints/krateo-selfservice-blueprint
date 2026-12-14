---
type: Runbook
title: Trial lifecycle
description: How a trial child expires and is torn down credential-first by the platform trial-reaper, verified by synced-pod label rather than tenant name.
tags: [trial, lifecycle, teardown, t3]
timestamp: 2026-10-20T00:00:00Z
---

# Trial lifecycle

A trial child is **hostile-capable**: a stranger holds cluster-admin inside their own
vcluster, so anything placed there is theirs to copy and keep after expiry. Lifecycle is
therefore about two things: a fixed expiry, and a teardown that removes *everything*, in an
order that assumes a copied credential outlives the child.

## Marking a trial: never on anything the tenant can edit

Tenants hold `create/update/patch/delete` on `composition.krateo.io/*` in their own namespace
(the onboarding role), so anything on a `SelfserviceKrateo` CR is theirs to change: they could
strip a trial marker and never expire, or set `childKrateo.agents.plan: standard` for a bigger
credit. The plan and the trial length therefore come from, in order:

1. the namespace's annotations `llm.krateo.io/plan` and `trial.krateo.io/duration-hours`, for a
   namespace an admin creates by hand (tenants cannot edit their namespace);
2. ConfigMaps in `krateo-system`, which tenants cannot read or edit:
   - `tenant-plans`: `<tenant namespace>: trial | standard`, per-tenant overrides written by an
     admin;
   - `tenant-trial-durations`: `<tenant namespace>: <hours>` (decimal allowed, e.g. `"0.5"`),
     an optional admin-written override of ONE tenant's trial length, trial plan only; an invalid
     entry (not a decimal in (0, 87600]) is logged and ignored. Precedence: namespace annotation,
     then this, then `tenant-onboarding`;
   - `tenant-onboarding`: `default-llm-plan` and `trial-duration-hours`, deploy-time config
     (shipped by the krateo-saas installer, empty by default);
3. otherwise the plan is `trial` with no length, which never expires.

A tenant on the `trial` plan with a length is a trial. The blueprint reads the same sources for
the plan it writes into the LLM client key. On a platform, i.e. when `krateo-system` holds
`tenant-onboarding` or `selfservice-platform`, it ignores the CR's `childKrateo.agents.plan`
outright, because tenants can edit their CR. Only a standalone install honours that value. An admin
moves a tenant to another plan with `tenant-plans`, e.g.
`kubectl -n krateo-system patch configmap tenant-plans --type merge -p '{"data":{"tenant-acme":"standard"}}'`
(create the ConfigMap first if it does not exist).

**Why not annotations stamped by onboarding.** Onboarding (Kyverno policy
`tenant-namespace-on-login`) generates the namespace with `synchronize: true`, which rewrites
the namespace's metadata on every sync: an annotation another policy adds is stripped (verified
on Kyverno 1.13). Its generate rules are also immutable once created, and deleting that policy
deletes every tenant namespace it generated, so it must not be edited or recreated to carry them.

## Expiry: derived, reconciled

`expiresAt = namespace creationTimestamp + duration-hours` (the trial length above). The apiserver sets
`creationTimestamp` once and never changes it, so every pass computes the same deadline:
no stamp-once race, no per-trial job to drift or double-fire.

The **`trial-reaper`** chart (in this repo, published as
`oci://ghcr.io/krateo-blueprints/charts/trial-reaper`) runs one continuous reconcile loop on
the parent, **once for the whole platform**, not per tenant. Each pass lists namespaces,
skips non-trials, refuses an annotated namespace that is not a tenant namespace (it must
carry `krateo.io/tenant=true`, set by onboarding, or start with `tenant-`), reports live
trials with their deadline, and tears down expired ones together with every child in them.

**A trial is a person's.** A tenant namespace whose identity is a machine is never a trial,
whatever the plan, the length or the ledger says. Onboarding generates a namespace for every
`<user>-clientconfig`, machines included (core-provider, each CDC identity, snowplow-seed, authn),
and none of them is listed in `tenant-plans`, so with a `tenant-onboarding` default they used to
fall to the trial plan and expire 168 h after their namespace appeared. On demo, 2026-11-15, the
reaper tore down `tenant-installer-core-provider` and recorded it in the ledger; onboarding
regenerated it and the next pass removed it again. The reaper now reads the namespace's
clientconfig (the Secret whose uid is the namespace's Kyverno `trigger-uid`), metadata only, and
skips it when authn's `authn.krateo.io/strategy` annotation is in `NON_PERSON_STRATEGIES`
(default `serviceaccount,self`). A ledger entry for a machine is reported and ignored. When that
Secret cannot be read for any reason but NotFound, the namespace is skipped for that pass rather
than judged blind.

```
helm install trial-reaper oci://ghcr.io/krateo-blueprints/charts/trial-reaper \
  --version <x.y.z> -n krateo-system            # dryRun: true by default
```

It starts in **dry run**: it logs `EXPIRED … DRY_RUN (would tear down)` and deletes nothing.
Read a dry pass, then set `dryRun: false`.

### What the tenant sees

The blueprint writes the same deadline into the child as ConfigMap `krateo-system/tenant-trial` (`expiresAt` in UTC, `plan`). The child portal's dashboard turns it into a countdown card (portal `list.dashboard-trial`, which computes the time left on every view). A tenant that is not on a trial gets no ConfigMap and no card. The ConfigMap is display-only: the reaper never reads it, so editing it inside the child changes nothing.

It carries only facts that never change after creation. It never carries the LLM credit state (`llm-credit-state`, rewritten by the reaper): the ConfigMap is part of the vcluster init manifests that the vcluster chart hashes into `vClusterConfigHash`, so a changing value there restarts the child's control plane. The vcluster config is a pure function of the composition's spec, the ChildPlatformProfile and stable platform settings, which `hack/vcluster-config-determinism.sh` enforces in CI. The credit state reaches the parent gateway key (`selfservice-krateo.creditSuspension`, a parent Secret, not in the vcluster config) and is served to the child by showback `/v1/credit`.

## Teardown: credential-first, verified by label

`trial-reaper/files/trial-teardown.sh`, per expired trial namespace, in order:

1. **Revoke every child's LLM client key** (`<cluster>-llm-client-key` in the gateway
   namespace) first. A copied key outlives the child; once the Secret is gone the gateway
   answers 401 to it.
2. **Delete every `SelfserviceKrateo` CR** in the namespace. A composition owns its
   `Vcluster` and parent-side key; deleting only the `Vcluster` would be undone by that
   composition. Then wait until the CRs are gone **and** 0 synced pods remain (by label).
3. **Revoke the keys again**, in case a composition reconciled one back meanwhile.
4. **Record the tenant's user in `krateo-system/trial-ledger`, then delete that user's session
   Secrets.** The user is read from the namespace, never derived from its name (it is
   `tenant-<user>` on some clusters, `<user>` on others, and hashed for long or dotted users):
   annotation `krateo.io/tenant-username` first (tenant-onboarding), then label
   `krateo.io/tenant-user` (the legacy policies). A namespace with neither is recorded under its
   own name and no Secret is touched.
   The candidates are `<user>-clientconfig`, the pre-authn#140 rewrite of it, and
   `<user>-clientconfig-stepup`. One is deleted only with proof that it is this tenant's: its UID
   is the namespace's `generate.kyverno.io/trigger-uid`, or its `authn.krateo.io/username`
   annotation equals a user that came from the tenant-onboarding annotation. A name match alone
   is never enough (`john.doe`'s legacy `johndoe-clientconfig` is user `johndoe`'s exact name).
   authn recreates the Secret on the next login, which could start a fresh trial: a user in the
   ledger is refused that login (the `tenant-trial-relogin` ValidatingPolicy shipped by this
   chart, `reloginPolicy.enabled`, keyed by the user), and the
   reaper tears down any tenant namespace whose user (or, for older entries, namespace) is in
   the ledger on its next pass, whatever its deadline. The first expiry time is kept.
   **The refusal ships with the reaper.** `templates/relogin-policy.yaml` is a Kyverno
   `ValidatingPolicy` (`policies.kyverno.io/v1`, validated on chart 3.9.2 = v1.19.2), rendered by
   default (`reloginPolicy.enabled: true`) so the component that writes the ledger also enforces
   it. It matches only CREATE of Secrets named `*-clientconfig` in `creditNamespace`, reads
   `trial-ledger` with `resource.Get`, and denies with `The trial of <user> has expired.` when the
   user's entry is non-empty. `resource.Get` returns `null` (not an error) when the ledger does
   not exist (it appears at the first expiry), which reads as no entry; any other read error is
   a CEL runtime error and `failurePolicy: Ignore` turns it into an allow, so a missing,
   unreadable or empty ledger never blocks a login. No grant is shipped: Kyverno's own `kyverno:admission-controller:core` ClusterRole
   already allows its admission controller to get ConfigMaps (checked on chart 3.9.2); if an
   install narrows that role, grant `get` on `configmaps/trial-ledger` in `creditNamespace`.
5. **Retained PVCs, DNS, then the namespace.** DNS deletion is external-dns with
   `policy: sync` (ingress-blueprint ≥0.10.0), which removes the trial's records once its
   HTTPRoutes go in step 2; there is no fallback sweep yet, so the step logs a warning.

Final verify: keys absent, 0 synced pods by label.

### The verification trap (proven live)

Every "is it gone?" check is **by the vcluster label, never by tenant name**:

```
kubectl get pods -A -l vcluster.loft.sh/managed-by=<cluster> --no-headers | wc -l   # must be 0
```

Measured on a live child named `example-user`: a name grep found **40** pods, the label
**103**. vcluster truncates synced pod names past 63 characters and replaces the tail
(including the tenant name) with a hash, so a name grep reports a clean teardown while 63
pods are still running.

## Status

- ✅ Control-plane PVC reclaimed on delete (`selfservice-krateo` 0.2.27).
- ✅ Label-based verification (proven live).
- ✅ **Reaper end-to-end, validated live (trial-reaper 0.2.37, GKE demo, 2026-10-20).** A
  disposable trial annotated `duration-hours: "0.25"` with its own LLM key: before expiry the
  key returned **200** at the gateway and the reaper reported it alive with the right
  deadline. At expiry the dry-run reaper reported `would tear down` and deleted nothing. With
  `dryRun: false` it ran the teardown unattended: key revoked first, CR deleted, **67 → 0**
  synced pods by label, PVCs and namespace removed. Afterwards the same key returned **401**,
  and an unannotated tenant on the same cluster kept all its pods, CR and key.
  This replaces the earlier per-tenant reaper, which could not run (nonexistent image,
  `KUBECONFIG=""` aborting both scripts, `dryRun: true` read as "not dry", deleting the
  `Vcluster` instead of the `SelfserviceKrateo`, key never passed to the teardown).
- ✅ **Trial and plan from krateo-system ConfigMaps, with the re-login loophole closed**
  (trial-reaper 0.2.40 + krateo-saas installer `tenant-onboarding` / `tenant-trial-relogin`),
  validated on kind with Kyverno 1.13.4 and the installer's own rendered policies: a user
  onboarded by `tenant-namespace-on-login` expired at its configured length and was torn down
  and recorded in `trial-ledger`; a `standard` override was spared; logging in again was refused
  ("The trial of rex has expired."), and the namespace onboarding still regenerated was torn
  down on the next pass, keeping the first expiry time.
- 🔒 DNS fallback sweep: needs Cloud DNS zone access.
