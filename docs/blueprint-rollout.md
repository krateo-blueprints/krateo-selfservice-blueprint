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
| `<name>.tested-digest` | the chart digest the sandbox test ran against (platform only) |
| `<name>.tested-contract` | `v2` when a sandbox run that was stamped for the [blueprint contract](./blueprint-contract.md) passed, the empty string when such a run failed (reason in `last-test`, written by the same run); absent when the latest run was not contract-stamped, or the blueprint was never tested (platform only; a run that is not stamped removes the key) |

Each blueprint also has a record ConfigMap `krateo-blueprint-records/blueprint-record-<name>` (the
prefix is the `recordPrefix` value, the namespace the `recordNamespace` value). A test is pinned to the
chart **digest** (`tested-digest`), not to the record's `resourceVersion`: every record write bumps the
resourceVersion, and approving is itself a record write, so a resourceVersion pin would void the test it
depends on. The record and its own guard are described in [The record](#the-record-and-its-guard).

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

The scope is also enforced by the API server. Kyverno copies the policy's `namespaceSelector` and
`matchConditions` into the webhook configuration it generates (a webhook rule cannot carry `resourceNames`,
so the name is a match condition). A write to any other ConfigMap, or to a ConfigMap of the same name in
another namespace, is never sent to Kyverno, so `failurePolicy: Fail` applies to the guarded ConfigMap
only: while Kyverno is down, every other ConfigMap write still succeeds.

The chart also creates the guarded ConfigMap, empty (`createConfig`, kept on uninstall). The guard admits
that create, because an object with no blueprint key has nothing to check. Helm leaves keys it did not render
alone, so an upgrade keeps the stages that approvers and the platform wrote.

## The rules

1. **The stage is valid and only moves forward.** Every `<name>.stage` in the new object must be
   `platform`, `selected` or `all`. For every `<name>.stage` in the old object: it must still be
   present, and its rank must not drop. Deleting the ConfigMap while any stage is above `platform`
   counts as removing it. Deleting a ConfigMap whose stages are all `platform` is allowed.
2. **Raising needs an approved version that passed the sandbox test.** A raise is a new rank above the
   old one, or a new stage key above `platform`. It needs `<name>.last-test` starting with `Passed` and
   `<name>.tested-digest` equal to `approved.digest` of ConfigMap `blueprint-record-<name>` in the record
   namespace (read with `resource.Get`). Tenants receive the approved version, so that is the version that
   must have been tested. A missing record, a record with no approval, or a test of another digest (for
   example a newer chart version registered after the approval) is a refusal, with the same message; the
   newer version must be tested again and approved again before the stage can be raised.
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
4. **`<name>.last-test`, `<name>.tested-digest` and `<name>.tested-contract` are written by the platform only.** Adding or changing
   any of them needs `request.userInfo.username` to equal Kyverno's background controller blueprint
   account, `system:serviceaccount:<namespace>:<name>` (defaults `kyverno` and
   `kyverno-background-controller`). Nobody else can write a test result, an administrator
   included. The key counts as naming a blueprint, like the other two, so a
   `tested-contract` cannot be forged or changed by anyone but the platform either.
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
blueprint-rollout: <name>: the stage can be raised only after a second admin approved a version that passed the sandbox test (last-test Passed and tested-digest equal to the approved digest).
blueprint-rollout: <name>: stage selected needs at least one tenant.
blueprint-rollout: <name>: these tenants do not exist: <names>.
blueprint-rollout: <name>: removing tenants from a rollout is not allowed: <names>. Withdrawing a blueprint is not supported yet.
blueprint-rollout: <name>: last-test, tested-digest and tested-contract are written by the platform only.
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

## The record and its guard

Each blueprint has one record ConfigMap, `<recordPrefix><name>` in `recordNamespace`, written by the portal in
three steps: Register, Validate, Approve. A second ValidatingPolicy, `krateo-blueprint-record`, guards it on
CREATE and UPDATE (DELETE is not matched). The rollout guard and the child catalog trust `approved.*`, so
the policy makes an approval a four-eyes decision that cannot be forged or skipped. The policy only decides whether a write is allowed; what an approver may reach is the approver RBAC below.

All values are strings.

| key | written by | when | changeable afterwards |
|---|---|---|---|
| `chart.url` | the registrar (Register) | CREATE | no |
| `chart.version`, `chart.digest` | whoever submits a version (Register) | CREATE, and later when a new version is registered | yes |
| `chart.metering` | the same writer, at the same moment as `chart.url`, `chart.version` and `chart.digest` (the registrar writes it from the chart's `Chart.yaml` annotation `krateo.io/metering`): `adapter` or `host`; absent means `host`. Records registered before the registrar writes this field have no `chart.metering` and are therefore `host`: an adapter blueprint approved that way bills as `host` until it is resubmitted with `chart.metering: adapter` and approved again | CREATE, and later with a new version | yes, as `chart.version` and `chart.digest`: a change is a new submission (rules 8 to 10) |
| `chart.usage` | the same writer, at the same moment as `chart.metering` (the registrar writes it from the chart's default values, `blueprintContract.usage.metrics[]` of contract v2; during the v1 migration window, `serviceContract.usage.metrics[]` is read for a chart whose only contract key is `serviceContract`, and a chart with both keys is refused; projected to `{name, unit, kind}`, sorted by `name` and serialised compactly, which is rule 22): a compact JSON array of `{"name","unit","kind"}` objects, keys in that order, sorted by name, 1 to 200 entries, which the blueprint sandbox stamps on the test request as the metrics the run must find; absent means none declared | CREATE, and later with a new version | yes, as `chart.metering`: a change, or its removal, is a new submission (rules 8 to 10) |
| `chart.by`, `chart.at` | the submitter of the current `chart.version`, `chart.digest`, `chart.metering` and `chart.usage`, written with them and never alone; `chart.by` is the requester (on CREATE it equals `registered.by`) | CREATE, and each time `chart.version` or `chart.digest` changes | only together with `chart.version` or `chart.digest` |
| `registered.by` | the registrar, equal to the requester | CREATE | no |
| `registered.at` | the registrar | CREATE | no |
| `validated.version`, `validated.digest`, `validated.by`, `validated.at` | the validator (Validate), all four together, `validated.by` equal to the requester | after Register, again for each new version | yes, always all four together |
| `approved.by`, `approved.at`, `approved.version`, `approved.digest` | an approver other than `chart.by` (Approve), all four together, `approved.by` equal to the requester | UPDATE only, after a validated version passed the sandbox test | yes, only by a new approval; never removed, never partially |
| `approved.metering` | the approver, with `approved.*`, equal to the `chart.metering` of the version approved (absent means `host` on both sides) | UPDATE, at approval | only by a new approval (rules 20, 21). It is the mode billing follows |
| `approved.usage` | the approver, with `approved.*`, equal to the `chart.usage` of the version approved (absent means none, and absent on both sides is equal) | UPDATE, at approval | only by a new approval (rules 24, 25). It is the declaration the sandbox verdict was judged against |
| `contract.version` | the portal at Register (record create), optionally; an approver may change it later with a record PATCH | CREATE, or any later UPDATE | yes: set to `v2`, or remove the key. It is the blueprint's opt-in to the blueprint contract check (see `docs/blueprint-contract.md`): absent means not opted in. Rule 26 |

The rules, in the order a violation is reported (the first wins):

1. CREATE: the name must not be in `reservedNames`, and must not be `imageIndex.platformName` (default `platform`): that name is the platform image index entry (see "The platform entry"), which has no record, so nobody can register a blueprint of that name and have its images indexed there. Same message as for a reserved name.
2. CREATE: `registered.by` is the requester.
3. CREATE: `registered.at` is present.
4. CREATE: `chart.by` equals `registered.by`.
5. CREATE: `chart.at` is present.
6. CREATE: no `approved.*` (a record cannot be created already approved).
7. UPDATE: `registered.by`, `registered.at` and `chart.url` do not change and are not removed.
8. UPDATE: when `chart.version`, `chart.digest`, `chart.metering` or `chart.usage` changes (an absent `chart.metering` is `host`), `chart.by` is the requester.
9. UPDATE: when `chart.version`, `chart.digest`, `chart.metering` or `chart.usage` changes, `chart.at` is set to a new value.
10. UPDATE: `chart.by` and `chart.at` change only together with `chart.version`, `chart.digest`, `chart.metering` or `chart.usage`.
11. `validated.*` is written together: all four present, or none changed.
12. `validated.by` is the requester.
13. `approved.*` is written together and never removed.
14. The requester is in one of the `approverGroups`.
15. `approved.by` is the requester.
16. `approved.by` is not `chart.by`: the approver did not submit the version approved (a record with no `chart.by` cannot be approved). This is compared with the submitter of the *current* version, not with `registered.by`: otherwise the approver of version 1 could submit, validate and approve version 2 alone.
17. `approved.version` equals `validated.version`, and `approved.digest` equals `validated.digest`, which equals `chart.digest`.
18. The sandbox test passed for this digest: in the rollout ConfigMap, `<name>.last-test` starts with `Passed` and `<name>.tested-digest` equals `approved.digest`. **For a blueprint that opted in to the blueprint contract** (the record being written has `contract.version: "v2"`), the same approval also needs `<name>.tested-contract` equal to `v2`: the sandbox run that passed was stamped for the contract and the contract's policy denied nothing in it. The two checks are separate and report separate messages: a test that did not pass gets the first message below whatever the record says, and a pass without `tested-contract` v2, for an opted-in blueprint, gets the second. A blueprint without `contract.version` is checked exactly as before. `contract.version` is read from the record as it will be after the write, so setting it to `v2` in the same write as an approval needs the proof, and removing it in the same write is an approver's right under rule 26 and skips this check; opting in after the approval is not an approval, so nothing is checked then: the proof is collected by testing the same approved digest again (no re-approval is needed, the bytes are the same) or at the next version. Rule 18 applies only when an approval is being written.
19. `chart.metering` and `approved.metering`, when present, are `adapter` or `host`. `chart.metering` has no other rule: it is treated exactly as `chart.version` and `chart.digest` (same writer, same immutability and re-approval model: after an approval, a change to it only moves the record to a new unapproved submission and leaves the approval as it was).
20. `approved.metering` changes only together with an approval (it cannot be edited, or removed, on its own).
21. An approval carries the submission's metering: `approved.metering` equals `chart.metering`, an absent value counting as `host` on both sides, as `approved.digest` equals `chart.digest` (rule 17). Billing follows what was approved, never a pending submission: a registrant who submits a new version with another `chart.metering` changes nothing that is billed until a second admin approves it.
22. `chart.usage`, when present, is a compact JSON array (no spaces) of 1 to 200 objects `{"name":...,"unit":...,"kind":...}` with exactly those keys in that order: `name` matches `[a-z0-9._-]{1,128}`, `unit` matches `[A-Za-z0-9._/%{}-]{1,32}`, `kind` is `gauge`, `capacity` or `counter`. The entries are sorted by `name` ascending in byte order and no `name` appears twice (consecutive names are compared after the split), so a declaration has exactly one valid string. The writer's contract: the registrar reads `blueprintContract.usage.metrics[]` (contract v2) from the chart's default values, which are the one source, except that during the blueprint-contract v1 migration window a chart whose only contract key is the v1 `serviceContract` is read from `serviceContract.usage.metrics[]` instead (the item schema is identical in v1 and v2: `name`, `unit`, `kind`, with the same `name` pattern and `kind` values), and a chart carrying both keys is refused at registration; the window ends when no v1 chart is registered any more. The registrar projects each metric to `{name, unit, kind}`, sorts the list by `name`, and serialises it compactly (no spaces, keys in that order). These are the sandbox verdict client's own limits, so a record that passes here is a declaration the verdict Job accepts. Its approval counterpart is `approved.usage` (rules 23 to 25).
23. `approved.usage`, when present, has the shape of rule 22.
24. `approved.usage` changes only together with an approval (it cannot be edited, or removed, on its own).
25. An approval carries the submission's usage: `approved.usage` equals `chart.usage` (both absent is equal), as `approved.metering` equals `chart.metering` (rule 21). A later change to `chart.usage` is a new submission (rules 8 to 10) that leaves `approved.usage` as it was until a new approval, exactly as for metering.

26. `contract.version`, when present, is the string `v2`; there are exactly two legal states, absent (not opted in) and `v2`. Any other value, including an empty one, is refused. The check runs on CREATE and when the value changes, so a record is never blocked for an unrelated edit, and removing the key is always allowed. The key takes no part in any other rule: it is not part of a submission (rules 8 to 10), it is not one of the `approved.*` keys, and rule 14 (approvers) is not consulted for it, so changing it neither counts as an approval nor invalidates one: on an approved record an approver may set it to `v2` or remove it, `approved.*` stays as it was and no re-approval is needed. No rule refuses a post-approval change to an unrelated key, so no carve-out was needed. Who may change it is the approver RBAC (`patch` on records), not the policy.

Approving does not touch the rollout ConfigMap, and the test is pinned to the digest, so the test stays valid
after the approval write. Submitting a newer chart version later changes `chart.version`, `chart.digest`, `chart.by` and `chart.at`
only: the approval, and the child catalog entries built from it, stay as they were until the new version is
tested again and approved again. Re-approval follows the same rules.

Refusals (Kyverno prefixes them with `Policy krateo-blueprint-record failed:`):

```text
blueprint-rollout: <name>: the name is used by a platform component and cannot be registered as a blueprint; register it under another name.
blueprint-rollout: <name>: registered.by must be the username of the person registering.
blueprint-rollout: <name>: registered.at is required when a blueprint is registered.
blueprint-rollout: <name>: a blueprint cannot be created already approved; approve a validated record.
blueprint-rollout: <name>: chart.by must be the username of the person registering, as registered.by is.
blueprint-rollout: <name>: chart.at is required when a blueprint is registered.
blueprint-rollout: <name>: registered.by, registered.at and chart.url cannot be changed after registration.
blueprint-rollout: <name>: chart.by must be the username of the person submitting this version.
blueprint-rollout: <name>: chart.at must be set to the time this version is submitted.
blueprint-rollout: <name>: chart.by and chart.at change only together with chart.version, chart.digest, chart.metering or chart.usage.
blueprint-rollout: <name>: validated.version, validated.digest, validated.by and validated.at are written together.
blueprint-rollout: <name>: validated.by must be the username of the person validating.
blueprint-rollout: <name>: approved.by, approved.at, approved.version and approved.digest are written together and cannot be removed.
blueprint-rollout: <name>: only rollout approvers can approve a blueprint version.
blueprint-rollout: <name>: approved.by must be the username of the person approving.
blueprint-rollout: <name>: a version must be approved by a second admin, not the one who submitted it.
blueprint-rollout: <name>: the approved version and digest must be the validated ones, and the validated digest must be the record's chart digest.
blueprint-rollout: <name>: the sandbox test has not passed for this digest (last-test Passed and tested-digest equal to the approved digest are required).
blueprint-rollout: <name>: this blueprint has opted in to the blueprint contract (contract.version v2) and the sandbox test did not prove it for this digest (tested-contract v2 is required).
blueprint-rollout: <name>: contract.version must be v2, or absent for a blueprint that has not opted in.
blueprint-rollout: <name>: chart.metering must be adapter or host.
blueprint-rollout: <name>: chart.usage must be a compact JSON array of 1 to 200 {"name","unit","kind"} objects (kind gauge, capacity or counter), sorted by name with no name twice.
blueprint-rollout: <name>: approved.usage must be a compact JSON array of 1 to 200 {"name","unit","kind"} objects (kind gauge, capacity or counter), sorted by name with no name twice.
blueprint-rollout: <name>: approved.usage changes only together with an approval.
blueprint-rollout: <name>: approved.usage must be the chart.usage of the version approved (absent means none).
blueprint-rollout: <name>: approved.metering must be adapter or host.
blueprint-rollout: <name>: approved.metering changes only together with an approval.
blueprint-rollout: <name>: approved.metering must be the chart.metering of the version approved (absent means host).
```

`reservedNames` is supplied by the platform installer from its platform component names (catalog entries are
blueprints themselves and are not reserved); the chart default is empty and is never maintained by hand. The
list grows with each installer release, so a name that is free today may be reserved later. The guard
refuses CREATE only: an existing record with a name that becomes reserved is unaffected.

The policy keeps `failurePolicy: Fail` for the same reason as the rollout guard, scoped by a namespace selector
to the record namespace: with Kyverno down, writes to records are refused rather than let through, and
nothing else is affected. Kyverno's admission controller needs `get` on ConfigMaps in the guarded
ConfigMap's namespace (rule 13), in addition to what the rollout guard needs.

## The image index and its guard

Billing attributes the pods of a host-metered blueprint to that blueprint by image digest. It reads one
**image index** ConfigMap per blueprint, `blueprint-images-<name>` in the record namespace, that maps each
approved chart digest to the image digests the chart carries. One platform service account writes them (the
usage collector); a third `ValidatingPolicy`, `krateo-blueprint-image-index` (`policies.kyverno.io/v1`), makes
that the only way an attribution can appear, move or disappear.

**Data shape (the contract with the writer and the readers).** All keys are ConfigMap data keys, which cannot
contain `:`, so a digest key writes `-` where the digest has `:`.

| key | value |
|---|---|
| `metering` | `adapter` or `host`: how this blueprint's usage is metered. Absent means `host`. It must equal the record's `approved.metering` (absent on either side means `host`): the mode the approvers approved, which the chart declared in its `Chart.yaml` annotation `krateo.io/metering`. The record is the single source of truth and the index cannot claim another mode, nor follow a pending submission's `chart.metering`. The writer sets it (see rule 10). |
| `sha256-<64 hex>` | the chart digest `sha256:<64 hex>` (the record's `approved.digest`) with `:` written as `-`. The value is the set of image digests of that chart: `sha256:<64 hex>` entries separated by `,`, no spaces. An empty value is an empty set (an adapter blueprint has no host pods). |

Nothing else is allowed: another key, or any `binaryData`, is refused. Example:

```yaml
apiVersion: v1
kind: ConfigMap
metadata: {name: blueprint-images-web, namespace: krateo-blueprint-records}
data:
  metering: host
  sha256-<64 hex of the chart digest>: sha256:<64 hex of image 1>,sha256:<64 hex of image 2>
```

The writer's RBAC cannot be limited by name, so it can write every ConfigMap in the record namespace; the policy therefore matches every ConfigMap there. Rule 0 refuses the writer anything that is not an image index, above all the approval records.

The rules, in the order a violation is reported (the first wins; refusals are prefixed by Kyverno with
`Policy krateo-blueprint-image-index failed:`):

0. A writer identity may not create, update or delete any ConfigMap in the record namespace whose name does not start with `imageIndex.prefix`: not a `blueprint-record-<name>` record, not anything else. (The record guard alone would not stop it: it checks who the requester is, not that the requester is the portal.) Other users are not affected by this guard on those ConfigMaps.
1. Only a username in `imageIndex.writers` may CREATE, UPDATE or DELETE an index. Everyone else is refused, cluster-admin humans and the approver group included. No identity is exempt, as in the record guard.
2. DELETE is refused for everyone, the writer included, except while the record namespace itself is being deleted (it has a `deletionTimestamp`): the namespace controller must be able to empty it, and a namespace delete is the only way the API server deletes these objects. The chart never deletes them. Like the record Namespace (`helm.sh/resource-policy: keep`), the data outlives the chart: `helm uninstall` removes this policy and leaves every index in place.
3. Every key is `metering` or `sha256-<64 hex>`, and there is no `binaryData`.
4. `metering`, when present, is `adapter` or `host` (absent means `host`).
5. Every image digest matches `sha256:[a-f0-9]{64}`.
6. UPDATE: no digest key is removed.
7. UPDATE: no image digest is removed from a key's set (append-only: add keys, add images, never remove or change).
8. A digest key added by this request equals the blueprint record's `approved.digest` (`resource.Get` of `blueprint-record-<name>`, as the record guard reads the rollout ConfigMap). The record keeps no history, so only the current `approved.digest` qualifies; keys already in the index stay valid when the record is approved again with another digest, and their sets can still grow. A record with no approval admits no new key.
9. CREATE: the record `blueprint-record-<name>` exists (an index is created only for a registered blueprint).
10. On every CREATE and UPDATE, `metering` (absent means `host`) equals the record's `approved.metering` (absent means `host`), never `chart.metering`: billing follows what was approved, so a registrant cannot flip a live blueprint's billing mode by submitting a new version before anyone approves it. When a re-approval moves `approved.metering`, the writer must bring `metering` along in its next write to that index.
11. The record has an approval (`approved.digest`): an index follows an approved version, so a record that is only registered or validated has none (together with rule 9, and rule 8 for any digest key).

Messages (`<name>` is the blueprint):

```text
blueprint-images: the image index writer can change image indexes only, and <ConfigMap name> is not one.
blueprint-images: <name>: only the blueprint image index writer can change an image index.
blueprint-images: <name>: an image index cannot be deleted.
blueprint-images: <name>: the only keys are metering and sha256-<64 hex digits> (a chart digest with - for :), and there is no binaryData.
blueprint-images: <name>: metering must be adapter or host.
blueprint-images: <name>: the image digests of a chart are sha256:<64 hex digits> entries separated by commas, with no spaces.
blueprint-images: <name>: a chart digest cannot be removed from an image index: <keys>.
blueprint-images: <name>: image digests cannot be removed from an image index: <keys>.
blueprint-images: <name>: a chart digest can be added only when it is the approved digest of the blueprint record: <keys>.
blueprint-images: <name>: metering must equal the blueprint record's approved.metering (<mode>), absent meaning host.
blueprint-images: <name>: the blueprint record has no approval yet; an image index follows an approved version.
blueprint-images: <name>: there is no blueprint record for this index; an index can be created only for a registered blueprint.
```

Same failure behaviour as the record guard: `failurePolicy: Fail`, scoped by namespace selector to the record
namespace. Kyverno's admission controller needs `get` on ConfigMaps in the record namespace and on Namespaces;
its default aggregated roles grant both (the platform anchor read is separate, see "The platform entry"). The writer also needs RBAC (create, update, get on ConfigMaps in the
record namespace); the guard grants nothing. `imageIndex.writers` defaults to the usage collector's service
account `system:serviceaccount:krateo-system:cmp-usage-collector-index-writer`; the installer sets the real one.

### The tenant index

Each tenant has one more ConfigMap in the record namespace, `blueprint-tenant-images-<tenant>` (`imageIndex.tenantPrefix`;
`<tenant>` is the `krateo.io/tenant-user` label of the tenant's namespace, never a name the tenant's own cluster supplied).
It holds the images that tenant's compositions reported running, as a claim read by that tenant's billing only and only
after the global indexes above have said nothing about an image. Nothing from it is ever added to a blueprint's own index.
The same single writer identity writes it, and rule 0 still refuses that identity anything that is neither kind of index.

| key | value |
|---|---|
| `<blueprint>` | a registered blueprint's name (a DNS label). The value is the set of image digests: `sha256:<64 hex>` entries separated by `,`, no spaces; empty means none. |

Nothing else is allowed: another key, or any `binaryData`, is refused. The rules, in the order a violation is reported:

1. Only a username in `imageIndex.writers` may CREATE, UPDATE or DELETE it.
2. DELETE is refused, writer included, while a Namespace that is not being deleted carries `krateo.io/tenant-user=<tenant>`; and always allowed while the record namespace itself is being deleted. So a tenant created again under the same name starts empty, and the index goes with its tenant.
3. Every key is a blueprint name, and there is no `binaryData`.
5. Every image digest matches `sha256:[a-f0-9]{64}`.
6. UPDATE: no key is removed.
7. UPDATE: no image digest is removed from a key's set (append-only while the tenant exists).
9. A key added by this request names a registered blueprint: the record `blueprint-record-<key>` exists.

The numbers are the ids of the rules the messages carry, so they sort in the order above. The guard needs `list` on Namespaces
(rule 2) and on ConfigMaps in the record namespace (rule 9); Kyverno's default aggregated roles grant both.

```text
blueprint-images: <ConfigMap name>: only the blueprint image index writer can change an image index.
blueprint-images: <ConfigMap name>: a tenant image index cannot be deleted while its tenant exists.
blueprint-images: <ConfigMap name>: the only keys are blueprint names, and there is no binaryData.
blueprint-images: <ConfigMap name>: the image digests of a blueprint are sha256:<64 hex digits> entries separated by commas, with no spaces.
blueprint-images: <ConfigMap name>: a blueprint cannot be removed from a tenant image index: <keys>.
blueprint-images: <ConfigMap name>: image digests cannot be removed from a tenant image index: <keys>.
blueprint-images: <ConfigMap name>: a tenant image index can name only a registered blueprint: <keys>.
```

### The platform entry

The index named `imageIndex.platformName` (default `platform`, so `blueprint-images-platform`) holds the images the
platform itself runs. It has **no blueprint record and must not have one**: the record guard refuses to register a
blueprint of that name (rule 1 of the record guard). For that entry alone, rules 8, 9, 10 and 11 are replaced by:

12. Every CREATE and UPDATE needs the **anchor** to exist and to report the platform's images: the object named by
    `imageIndex.platformAnchor` (`group`, `version`, `resource`, `namespace`, `name`; for the platform, its `installers`
    composition) with `status.platformImages.digests` a non-empty list of `sha256:<64 hex>` strings (the field a RESTAction
    projects onto it from the platform's running pods). Otherwise the write is refused, whoever writes and whatever it adds
    (fail closed). The anchor is read with `resource.List` and picked by name, not with `resource.Get`, so that a missing
    anchor is a refusal with a message and not an evaluation error. The path `status.platformImages.digests` is fixed in
    the policy and is not a value: templating a path into the CEL would be an injection point.
8. (platform) Every image digest the request **adds** is one of the anchor's current digests: the digests of a key added
   by the request, and the digests appended to an existing key (its new set minus its old set, per key). Digests already
   present are never re-checked. The key itself is not compared with anything: the writer computes it from the set (a digest
   of the sorted digests), CEL cannot recompute sha256, so rule 3 only requires it to be `sha256-<64 hex>`. In CEL, the added
   digests are collected into one list and each must be `in` the anchor's list. A key already in the index stays valid when
   the anchor moves on (children may still run an older platform version), and rules 6 and 7 keep it append-only.
10. (platform) `metering` is `host` (absent means `host`); `adapter` is refused. There is no record to follow.

Everything else applies to the platform entry exactly as to any index: only the writer (rule 1), no delete (2), key and
value shape (3 to 5), append-only (6 and 7). Entries of every other name are unchanged and still need their record.

```
blueprint-images: <name>: the platform anchor <resource>[.<group>] <namespace>/<name> is missing or reports no status.platformImages.digests, so the platform image index cannot be written.
blueprint-images: <name>: an image digest can be added only when <resource>[.<group>] <namespace>/<name> reports it in status.platformImages.digests: <image digests>.
blueprint-images: <name>: the platform image index is host-metered: metering must be host.
```

RBAC: Kyverno's admission controller needs `get` and `list` on the anchor's resource (`group`, `resource`) in the anchor's namespace
(`list` because of the lookup above). Its default roles do not grant it, so the chart renders a Role and a RoleBinding
(`templates/image-index-anchor-rbac.yaml`, never a ClusterRole) in the anchor's namespace for the service account
`imageIndex.platformAnchorRbac.kyvernoServiceAccount` (default `kyverno/kyverno-admission-controller`). Set
`imageIndex.platformAnchorRbac.enabled` to `false` when the platform grants this itself. The anchor's version changes with every release of the
platform that serves it, so `imageIndex.platformAnchor.version`, `.namespace` and `.name` have **no default** and are
required (the schema and the templates refuse to render without them): whoever installs the chart sets them.

This applies to everyone who renders the chart, not only to installers: `helm template` at defaults in a consumer's own
CI, an image-lock builder, a release gate. Each must supply those three keys, or the render fails the schema at
`/imageIndex/platformAnchor/name`. `version` is the version the platform serves the anchor at, so it changes with every
platform release and no value written here could stay right. The chart's own `ci/default-values.yaml` (kept out of the
package) shows the shape, with neutral values:

```yaml
imageIndex:
  platformAnchor:
    version: v1
    namespace: krateo-system
    name: installer
```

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

## Approver RBAC

Unless `approverRbac.enabled` is `false`, the chart renders, for each group in `approverGroups`, a RoleBinding (subject kind `Group`) to each of these Roles. There is never a ClusterRole or ClusterRoleBinding: a tenant must never hold one.

| namespace | resource | verbs |
|---|---|---|
| `recordNamespace` | `configmaps`, any name | `get`, `patch` |
| `config.namespace` | `configmaps` named `config.name` (and `settingsName` when `settingsNamespace` is the same namespace) | `get` |
| `settingsNamespace`, when it is not `config.namespace` | `configmaps` named `settingsName` | `get` |

The chart grants RBAC only in namespaces it creates (the record namespace) or the platform guarantees (`krateo-system`). The
page's widget and RESTAction reads are not granted here: the page chart that owns the page namespace grants them. A test
asserts that the chart renders no object outside the record, settings and rollout namespaces.

The record rule is unnamed because record names vary and RBAC has no prefix match. It means an approver can `patch`
every ConfigMap in `recordNamespace`, so that namespace must hold only records and image indexes, each with its
own guard; this is why the settings (which list the approver groups) render in `settingsNamespace`, where an
approver can only read them, and why the chart fails to render with `settingsNamespace` equal to `recordNamespace`.
A test asserts that no ConfigMap of the chart lands in `recordNamespace`, and the kind test patches as a user of an
approver group to show the guard still evaluates the write.

## Other RBAC is not this chart's job

Apart from the approver RBAC and the platform anchor read (a Role and RoleBinding), the chart creates no other Role, and never a ClusterRole. For the policy to read what it needs, Kyverno's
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
| `createConfig` | `true` | render the guarded ConfigMap itself, empty and kept on uninstall (the portal reads it by name); set `false` when a hand-made ConfigMap of that name already exists (Helm refuses to adopt it; or have its owner delete it first), or the installer creates it |
| `createRecordNamespace` | `true` | render the `recordNamespace` Namespace (kept on uninstall); set `false` when the installer pre-creates it |
| `settingsName` | `blueprint-rollout-settings` | name of the read-only ConfigMap the portal reads: key `approverGroups`, a JSON array rendered from `approverGroups`, so the policies and the portal share one source |
| `settingsNamespace` | `krateo-system` | the namespace the settings ConfigMap renders in. Never `recordNamespace`: approvers can patch every ConfigMap there, so the chart refuses to render the settings in it |
| `approverRbac.enabled` | `true` | render the approver Roles and RoleBindings (see "Approver RBAC"); set `false` when the platform grants them itself |
| `approverGroups` | `["admins"]` | groups allowed to change a stage or tenants, and to approve a blueprint version |
| `reservedNames` | `[]` | blueprint names a record may not take (see the record guard); supplied by the platform installer |
| `imageIndex.prefix` | `blueprint-images-` | the per-blueprint image index ConfigMap is `<prefix><name>` in `recordNamespace` |
| `imageIndex.writers` | `[system:serviceaccount:krateo-system:cmp-usage-collector-index-writer]` | the only usernames that may write an image index |
| `imageIndex.platformName` | `platform` | the platform image index entry (no record; its image digests are checked against the anchor); also a name no blueprint record may take |
| `imageIndex.platformAnchor` | `{group: composition.krateo.io, version: "", resource: installers, namespace: "", name: ""}` | the object whose `status.platformImages.digests` bounds the images the platform entry may add; `version`, `namespace` and `name` are required, no default (**breaking** since this change: `apiVersion` and `kind` are gone) |
| `imageIndex.platformAnchorRbac` | `{enabled: true, kyvernoServiceAccount: {namespace: kyverno, name: kyverno-admission-controller}}` | Role and RoleBinding that let Kyverno's admission controller read the anchor |
| `backgroundController.namespace`, `.name` | `kyverno`, `kyverno-background-controller` | the one identity allowed to write `last-test` and `tested-digest` |

The chart renders the three policies, the settings ConfigMap, the approver RBAC (two Roles, and two RoleBindings per approver group) and, unless `createRecordNamespace` is `false`, the record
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

**The switch.** `childKrateo.blueprintRollout.enabled`, default `false`. It is platform-wide (the `ChildPlatformProfile`), like the other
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
`0.3.784`) is above it, and a unit test renders the shipped default with the switch on so a stale default fails CI. A kept CompositionDefinition whose entry is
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
  runs 380 cases for the rollout guard, the record guard and the image index guard (each rule allowed and refused, the exact messages, the writer and cluster-admin identities, namespace teardown, and requests outside the index), one per outcome of each rule, both ways. The record cases cover every refusal and its allowed counterpart: registering as someone else, a reserved name, a record created approved, changing registered.* or chart.url, partial or removed validated.* and approved.*, an approval by the submitter of the version, by a non-approver, the later-version bypass (the approver of version 1 submitting, validating and approving version 2 alone), a spoofed or unsynchronised chart.by and chart.at and for another user, an approved version or digest that is not the validated and chart ones, a test that is missing, failed, stale or for another blueprint, re-approval of a newer version, and registering a newer version after an approval. The contract cases cover rule 18 for an opted-in blueprint with and without `tested-contract` v2 (including a test that did not pass, a `tested-contract` that is cleared, is not `v2`, belongs to another blueprint or is missing with no rollout ConfigMap to read, and a blueprint that has not opted in), and the platform-only rule for `tested-contract` (the platform writing and removing it, an approver removing it admitted as for `last-test`; an approver, a member and a same-named service account elsewhere refused; a forgery while raising a stage; an unchanged value; a create). The rollout cases add that an approval write does not void a passed test, and that a newer version cannot be raised until it is tested and approved again. The rollout guard cases: the raises, a stale or missing test, the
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
