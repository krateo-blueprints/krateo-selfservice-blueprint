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
   - `tenant-onboarding`: `default-llm-plan` and `trial-duration-hours`, platform config, created
     by the trial-reaper chart from `trial.defaultPlan` and `trial.durationHours` (both required; trial-reaper README, "The trial rules");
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

## Access state

tenant-onboarding and user-layouts generate nothing new for a person with no access. Two sources say so:

1. **The trial ledger**, ConfigMap `krateo-system/trial-ledger`, key = the session Secret's name without `-clientconfig` (the key the
   `tenant-trial-relogin` policy reads). The trial-reaper writes it (a merge patch per key, `create` only if the ConfigMap is missing); an
   administrator can remove an entry by hand. A person whose `authn.krateo.io/groups` annotation lists one of `noAccess.ledger.adminGroups` is
   exempt; that list must equal trial-reaper's `adminGroups` (`hack/check-access-state-admin-groups.py` checks the three presets).
2. **The label `identity.krateo.io/access: none`** (exact value) on the person's tenant namespace, written by whoever deactivates the person.

What happens: nothing new is generated (namespace, onboarding binding, layout binding, layout ConfigMap), also when the session Secret is
updated after the namespace was deleted. Removed at the next sweep of the clean-up policy `krateo-user-layouts-gc` (default every 5 minutes): the person's right to their own dashboard layout (the layout Role and RoleBinding; the layout access is created by one policy and removed by the clean-up policy, see user-layouts.md). Stays: the namespace, the onboarding binding (until the writer deletes it once; after that it stays deleted)
and the saved layout ConfigMap. Any other label value, a missing ledger or an entry removed gives access back at the next sign-in or
scan (the namespace-triggered policies in `krateo-capability-roles` react at once). See "End somebody's access" below for who sets the label. Signing in treats a ledger that cannot be read as "allowed", generating treats it as "nothing new"; both are on purpose. A ledger that exists but cannot be read changes nothing
on that run.

What counts as an entry: any non-empty value for the person's key, also one that is not a time. An entry with an empty value, a ledger without data and a missing ledger count as no entry, so new things are generated for the person; to remove an entry, delete the key. While the ledger cannot be read, a new administrator gets nothing new either, until the read works again.

Concurrent writers: patching a key is a merge patch and safe in parallel; replacing the whole ConfigMap drops other entries and with them
access restrictions, so write single keys only.

### End somebody's access

- **With identity-lifecycle installed:** deactivate the person on their page. It sets the label on the person's namespaces and keeps it there. Don't set the
  label by hand: for a person in state Active it is taken off again at the next pass.
- **Without it:** an administrator does two things, in this order, and blocks the person's sign-in:
  1. Set the label on the person's tenant namespace: `kubectl label namespace tenant-acme identity.krateo.io/access=none`.
  2. Delete the onboarding binding once: `kubectl -n tenant-acme delete rolebinding.rbac.authorization.k8s.io tenant-composition-rolebinding`. It isn't made again while the label is there.

  The policies that start from the namespace react at once, and the right to the person's dashboard layout goes at the next sweep, as described above.

The trial ledger is not for this. It belongs to the trial clean-up and says only that a trial is over: the person can't sign in again, and nothing new is generated. The
right to the person's own dashboard layout goes at the next sweep; everything else that exists, role bindings included, goes when the clean-up deletes the namespace.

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
clientconfig, metadata only, and
skips it when authn's `authn.krateo.io/strategy` annotation is in `NON_PERSON_STRATEGIES`
(default `serviceaccount,self`). With `peopleNamespace` set it reads the user's Person object too, and
either one is enough. A record is the namespace's when its uid is the namespace's Kyverno `trigger-uid`
or when it names exactly the user of the annotation `krateo.io/tenant-username`. A ledger entry for a
machine is reported and ignored. When a record cannot be read for any reason but NotFound, the
namespace is skipped for that pass rather than judged blind.

**Only a proven person is torn down.** A namespace whose user no record proves to be a person and not
an administrator stays, whatever the deadline or the ledger says, and every pass reports it (`NOT torn
down, an administrator decides`): see the trial-reaper README, "Platform admins are never trials".

```
helm install trial-reaper oci://ghcr.io/krateo-blueprints/charts/trial-reaper \
  --version <x.y.z> -n krateo-system \
  --set trial.defaultPlan=trial --set trial.durationHours=168   # dryRun: true by default
```

`trial.defaultPlan` and `trial.durationHours` have no default and write the ConfigMap `tenant-onboarding` (trial-reaper
README, "The trial rules"). It starts in **practice mode**: it logs `EXPIRED … DRY_RUN (would tear down)` and deletes nothing, and blocks nobody. Blocking customers over their
USD allowance and tearing down expired trials are two switches (`blockOverLimit`, `tearDownExpired`; with both unset `dryRun` decides both, see
[llm-credits](./llm-credits.md#two-switches-blocking-and-tearing-down)). While tearing down is in practice mode an expired trial stays a normal
customer: nothing is deleted, no key is revoked, nothing is written to the ledger, sign-in works, and the portal shows the end date it reads from `tenant-trial-info` (`expiresAt`).
`tenant-trial-info` also carries `tearDown` (below), so the portal words the card by it: `"false"` means the environment keeps working past the end date (the card says when the trial ends), `"true"` means the end is real. Read a practice pass, or preview another length with `TRIAL_PREVIEW_HOURS` (README), then turn tearing down on
(`tearDownExpired: true`, or `dryRun: false` with the switches unset). A render that would start to end tenants needs `trial.acceptEndingAtHours`
equal to `trial.durationHours`.

### What the tenant sees

The blueprint writes the same deadline into the child as ConfigMap `krateo-system/tenant-trial-info` (`expiresAt` in UTC, `plan`, `tearDown`): a host ConfigMap `<cluster>-trial-info` in the tenant's namespace, rendered only while the tenant has a deadline, which a static `sync.fromHost.configMaps` mapping copies into the child (older charts wrote `tenant-trial` through the vcluster init manifests; see "The vcluster config" below). The child portal's dashboard turns it into a countdown card (portal `list.dashboard-trial`, which computes the time left on every view). `tearDown` is `"true"` or `"false"`: whether an expired trial is really torn down. It is copied from the trial-reaper's own ConfigMap `trial-reaper-state` (key `tearDown`, which follows the reaper's tearing-down switch); when that ConfigMap does not exist (a render without the reaper, a CI render) it is `"false"`, so the card never promises a deletion that nobody announced. While it is `"false"` an expired trial is still a usable customer, and the portal says when the trial ends, not that its data is deleted. A tenant that is not on a trial gets no ConfigMap and no card. The ConfigMap is display-only: the reaper never reads it, so editing it inside the child changes nothing.

It never carries the LLM credit state (`llm-credit-state`, rewritten by the reaper; the child gets that as `tenant-credit`). Nothing that an admin or the platform can change during a tenant's life may be part of the vcluster init manifests: the vcluster chart hashes them into `vClusterConfigHash`, so a changing value there restarts the child's control plane. The trial length and plan are such values, so they travel as the synced `tenant-trial-info`. The vcluster config is a pure function of the composition's spec, the ChildPlatformProfile and stable platform settings, which `hack/vcluster-config-determinism.sh` enforces in CI. The credit state reaches the parent gateway key (`selfservice-krateo.creditSuspension`, a parent Secret, not in the vcluster config) and is served to the child by showback `/v1/credit`.

## Teardown: credential-first, verified by label

`trial-reaper/files/trial-teardown.sh`, per expired trial namespace, in order:

1. **Revoke every child's LLM client key** (`<cluster>-llm-client-key` in the gateway
   namespace) first. A copied key outlives the child; once the Secret is gone the gateway
   answers 401 to it.
2. **Delete every `SelfserviceKrateo` CR** in the namespace. A composition owns its
   `Vcluster` and parent-side key; deleting only the `Vcluster` would be undone by that
   composition. Then wait until the CRs are gone **and** 0 synced pods remain (by label).
3. **Revoke the keys again**, in case a composition reconciled one back meanwhile.
4. **Record the tenant's user in `krateo-system/trial-ledger`, then take that user's login away:
   strip the session Secret, delete the step-up Secret.** The user is read from the namespace, never derived from its name (it is
   `tenant-<user>` on some clusters, `<user>` on others, and hashed for long or dotted users):
   annotation `krateo.io/tenant-username` first (tenant-onboarding), then label
   `krateo.io/tenant-user` (the legacy policies). A namespace with neither is recorded under its
   own name and no Secret is touched.
   The candidates are `<user>-clientconfig`, the pre-authn#140 rewrite of it, and
   `<user>-clientconfig-stepup`. One is touched only with proof that it is this tenant's: its UID
   is the namespace's `generate.kyverno.io/trigger-uid`, or its `authn.krateo.io/username`
   annotation equals a user that came from the tenant-onboarding annotation. A name match alone
   is never enough (`john.doe`'s legacy `johndoe-clientconfig` is user `johndoe`'s exact name).
   The step-up Secret is deleted. The session Secret is **stripped, not deleted**: its certificate and key
   are removed and `authn.krateo.io/credential-stripped-at` is set (what authn itself writes when a
   credential expires), and the person's name claim, username, groups and labels stay. Bindings that
   name the person outlive the tenant, and authn refuses a sign-in whose name has such a binding and no
   claim, so the claim must outlive the trial: an administrator who approves the person again removes
   the ledger entry and the same identity signs in. See the trial-reaper README, "What the reaper may
   delete and change".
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

## Credit state in the child: pushed as data, not baked into the vcluster config

A tenant's child must show why its LLM calls get a 402 and until when (`trial_exhausted`, `monthly_limit`). The child cannot read
`krateo-system` on the parent, so the parent pushes the tenant's own entry and vcluster copies it in. Nothing about the credit state is in
the vcluster config: that config is hashed by vcluster, so a value that moves with the credit re-rolls the child's control plane on every change.

```
<creditNamespace>/llm-credit-state            (trial-reaper; one JSON entry per tenant namespace)
  -> GeneratingPolicy trial-reaper-credit-sync  (trial-reaper chart, creditSync.enabled, with credits.enabled; needs Kyverno)
  -> host ConfigMap  tenant-<name>/tenant-credit     (only that tenant's entry)
  -> vcluster sync.fromHost.configMaps, a STATIC mapping in the selfservice chart
  -> child ConfigMap krateo-system/tenant-credit
```

**The contract the child portal reads.** ConfigMap `tenant-credit` in the child's namespace `krateo-system`; every key is always present and a
string (an empty string means not applicable):

| Key | Value |
|---|---|
| `metered` | `"true"` when `llm-credit-state` has an entry for the tenant, `"false"` when it has none |
| `state` | `active` or `suspended` |
| `reason` | `trial_exhausted` or `monthly_limit`, only while suspended, else `""` |
| `allowanceUsd` | the allowance as text (`7.5`, `40`, `0`), `""` when none |
| `windowEnd` | RFC 3339 UTC end of the standard window, `""` for a trial |
| `suspendedUntil` | RFC 3339 UTC, only while suspended with `monthly_limit`, else `""` |
| `usedUsd` | the amount spent in the window as text with two decimals (`"3.20"`), `""` when there is no entry. For display; `state` is the only truth for "used up" (a spend of 7.499 of 7.5 shows `7.50` and is still active) |
| `usedAt` | RFC 3339 UTC, when that amount was last published; `""` when there is no entry. It moves when the amount or the state changes, or once an hour, so the ConfigMap is not rewritten on every pass |
| `notice` | `"100"` when the 100 % notice of the window was sent, `"80"` when only the 80 % one was, else `""`. For a banner: `"80"` nearly used up, `"100"` used up. It changes at most twice per window |

The unrounded amount is deliberately not copied: it changes on every reaper pass.

**Absent entry.** A tenant without an entry in `llm-credit-state` (an unmetered plan, a namespace without an owner, or an entry the reaper removed)
gets `metered: "false"`, `state: "active"` and empty strings, never its previous values. A missing ConfigMap in the child (credit sync off, or the
namespace appeared after the last write of `llm-credit-state` and is unmetered) means the same thing, so a reader treats it as active. The
consumer rule of [llm-credit-state-contract](./llm-credit-state-contract.md) holds on the copy: an entry whose state is anything but `active`, or that is
not a JSON object, is copied as `suspended`.

**A tenant never sees another tenant's entry.** The policy computes a namespace's ConfigMap from `data[<that namespace's name>]` only and writes
it only into that namespace; the copy in `tenant-acme` is a function of the `tenant-acme` key alone. Tenants hold no ConfigMap verbs in their host
namespace. The policy applies server-side in place, never synchronizes and has no delete verb: a removed key rewrites the ConfigMap, a removed
policy leaves the copies (`orphanDownstreamOnPolicyDelete`). Its single trigger is `llm-credit-state` itself (a generated object is bound to the
trigger that first generated it), so every write of that ConfigMap refreshes every tenant; the reaper writes it within one `intervalSeconds` of any
change. A malformed JSON value fails the evaluation (CEL has no try), so nothing is written on that write and the previous copies stay until the next valid write.

**The sync is one way and read-only.** The mapping is `sync.fromHost.configMaps.mappings.byName: {"/tenant-credit": "krateo-system/tenant-credit"}`
(the `/` prefix is the vcluster's own host namespace, which needs no extra RBAC on the host). vcluster's `fromHost` direction copies a host object into the
virtual cluster; the syncer never writes it back to the host, and a change made in the child to the synced object is overwritten from the host. The
child therefore cannot change what the parent holds, and the tenant who is cluster-admin in their own child can edit the copy only for themselves.
This is vcluster's documented `fromHost` behaviour (the registry-pull Secret already relies on it, see docs/configuration.md); it is not exercised by the kind
test, which has no vcluster.

**RBAC in the child.** The child portal's RESTAction reads `/api/v1/namespaces/krateo-system/configmaps/<name>` as the caller. The new objects sit in the same namespace and are read the same way, by the same verb (`get` on `configmaps`). The portal's page-reader Role names the ConfigMaps a tenant may read (`resourceNames`), so the portal must add `tenant-trial-info` there together with the RESTAction reading it; `tenant-credit` already needs the same access.

**The vcluster config does not change with the credit state.** The mapping names the object and never its content, so it is identical for a suspended, an active
and an unmetered tenant (helm-unittest `chart/tests/credit_sync_mapping_test.yaml`). The live job `trial-reaper-credit-sync` renders the selfservice chart's `sync` section against a real cluster before
and after changes of `llm-credit-state` and requires the same hash. It covers the `sync` section only: the rest of the Vcluster spec (the init manifests) still carries the older credit view
(`selfservice-krateo.creditView`: `creditState`, `creditReason`, `creditWindowEnd` in the child's `tenant-trial`) until it is removed, which is a separate change
that waits for the portal to read `tenant-credit`; until then a credit change still moves the full config hash.
Shipping the mapping changes the vcluster config once (a new `sync` key), so each existing child's control plane restarts once with the release that carries it.

Tests: `trial-reaper/tests/credit_sync_policy_test.yaml` (render), `trial-reaper/hack/kyverno-credit-sync-test.sh` (the policy against the kyverno CLI: two tenants,
a removed entry, a suspended state, a non-object entry, and a planted cross-tenant read that must fail), `trial-reaper/tests/kind/credit-sync.sh` (a real Kyverno).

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

## The vcluster config and what changes during a tenant's life

The Vcluster spec is hashed by vcluster (`vClusterConfigHash` on the StatefulSet's pod template), so a change of anything in it rolls the child's control plane (about two extra CPUs while it rolls). The reference shape is `tenant-credit`: a STATIC mapping that names a host object, and the data in the object. `tenant-trial-info` follows it: host ConfigMap `<cluster>-trial-info` (keys `expiresAt`, `plan`) -> child `krateo-system/tenant-trial-info`. The child-side name differs from the old `tenant-trial` because vcluster deletes an init-manifest object when it leaves the manifests, and would race a synced object of the same name.

**Upgrade and release order.** The first upgrade of an existing child changes its config once (the `tenant-trial` init manifest leaves, the mapping key arrives), so the control plane rolls once, with the same release as the other changes that do that. The child's portal must read `tenant-trial-info` (the dashboard-page RESTAction and the Role that names the ConfigMap, in the portal repository); a child gets that portal through its child installer, which the same release raises, so both arrive in one roll. For the minutes between vcluster deleting `tenant-trial` and the portal's upgrade the trial strip may be missing in the child. The deadline the gateway and the reaper enforce is on the host and does not depend on it.

**Audit of the values the vcluster config is built from** (read from `chart/templates/vcluster.yaml` and the helpers; "rolls" means a change of the value changes the config hash):

| Value | Changed by | Rolls? | Should it? |
| --- | --- | --- | --- |
| trial length (`tenant-trial-durations`, namespace annotation, `tenant-onboarding` default) | admin | no (this change: host ConfigMap `<cluster>-trial-info`) | no |
| plan (`tenant-plans`, namespace annotation `llm.krateo.io/plan`, onboarding default) | admin | no: only the host key Secret and the host ConfigMap carry it | no |
| LLM credit state / suspension (`llm-credit-state`) | trial-reaper | no: host key Secret metadata and the `tenant-credit` mapping | no |
| owner (`krateo.io/tenant-user` label) | onboarding | no: host key Secret metadata only | no |
| budgets (`llm-budget` alert, caps) | admin | no: host objects only (`llm-budget-alert.yaml`) | no |
| registry pull and git provider tokens | rotation | no: host Secrets synced by name; no token in the spec | no |
| LLM client key | generated once | no since the key left the spec (host Secret synced by name) | no |
| child access token generation (`showback-reader-token-<n>`) | rotation, due by age or epoch | yes, by design: the old token must be invalidated | yes |
| `krateo.io/tenant-username` annotation (step-up user) | onboarding, once | yes | yes: it is an identity the child is configured with |
| platform settings (`selfservice-platform` keys: domain, issuer, gateway URL, SSO, telemetry, isolation, pod security level) | platform admin | yes, every child | yes: they are config of the child's installer; rare and deliberate |
| ChildPlatformProfile (installer pin, component values) | platform admin | yes, every child | yes: same reason |
| trusted-tenant designation (`tenant-trust`, pool node, policies) | platform admin | yes, for that tenant | yes: it lowers the pod security floor |
| blueprint rollout (`blueprint-rollout` stage and approved records, `selfservice-krateo.rolloutComponents`) | admin, per blueprint | yes, for every tenant to which a visible, approved entry is added, removed or re-versioned (stage `all`, or `selected` and listed; stage `platform` reaches no one) | **no, but not fixed here**: the entries are values of the child installer release, in `experimental.deploy.vcluster.helm[0].values`, which vcluster hashes (docs/child-platform-status.md); solving it needs an installer that reads the entries from a synced object instead of its values |
| datastore (existing StatefulSet) | never | no | no |

`hack/vcluster-config-determinism.sh` pins the first three rows, the credit state, unrelated objects and a planted random value; the blueprint rollout row is covered by the `child_rollout_*` suites, which assert the entries in the installer values.
