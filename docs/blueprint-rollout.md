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
| `<name>.tested-values-typed`, `<name>.tested-values-chart` | with the typed sandbox test values on (`valuesGuard`): the sha256 of the typed values the run used (`none` when there were none) and of the chart's own `sandbox-values.yaml` as the run found it (`absent` when it has none). Written by the platform on every result; the first is what rule 18b compares with the current values |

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
   `tested-contract` cannot be forged or changed by anyone but the platform either. The same holds for `<name>.tested-values-chart` and
   `<name>.tested-values-typed` (always protected, even with the typed values off); a write that touches only those two keys is refused with
   its own message (the second below), so nobody reads about `last-test` when they touched a values key.
5. **Stage and tenants need an approver.** Adding, changing or removing any `<name>.stage` or
   `<name>.tenants` key needs the requester to be in one of the `approverGroups` (default
   `["admins"]`). The background controller never changes those keys, so it holds no exemption
   from this rule; rule 5 simply does not look at the keys it writes.

## What a requester sees

A refusal carries exactly one message. They are a contract with the portal, which shows them
unchanged. A message never repeats a name or a value that was typed: it says what is not allowed and what to do.

```text
blueprint-rollout: a stage is not one of platform, selected or all; use one of those.
blueprint-rollout: lowering the stage of a blueprint is not allowed (platform, then selected, then all; never back). Withdrawing a blueprint is not supported yet.
blueprint-rollout: removing the stage of a blueprint is not allowed. Withdrawing a blueprint is not supported yet.
blueprint-rollout: the stage of a blueprint can be raised only after a second admin approved a version that passed the sandbox test (last-test Passed and tested-digest equal to the approved digest).
blueprint-rollout: stage selected needs at least one tenant.
blueprint-rollout: a tenant added to a blueprint does not exist. Check the tenant names, or create the tenant first.
blueprint-rollout: removing tenants from a rollout is not allowed. Withdrawing a blueprint is not supported yet.
blueprint-rollout: last-test, tested-digest and tested-contract are written by the platform only.
blueprint-rollout: tested-values-typed and tested-values-chart are written by the platform only.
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

## The chart pin

A blueprint chart is pinned in one of two shapes, told by the scheme of `chart.url`. The scheme is the discriminator because the
record, the sandbox and the child catalog already key on it (`oci://`), and a second field could disagree with it.

| shape | `chart.url` | pinned by | digest renders as |
|---|---|---|---|
| OCI | `oci://<host>[:port]/<path>/<chart>` | `chart.digest`, the manifest digest | `sha256:<64 lowercase hex>` |
| Helm repository | `https://<host>[:port]/<path>/<chart>` | `chart.archiveDigest`, the sha256 of the `.tgz` | `sha256:<64 lowercase hex>` |

For a Helm repository the URL is the repository URL followed by the chart's name: the repository's index is
`<url without its last segment>/index.yaml`, the last segment is the chart name (as for `oci://`, where the repository is the URL
without its last segment). `chart.version` is the version in that index. The `.tgz` digest is the one the repository publishes in
the entry's `digest` field of `index.yaml`, which renders it as bare hex; the record keeps it as `sha256:` plus lowercase hex, the
same rendering as an OCI digest, so the portal writes the prefix and lowercases. Plain `http://` is never accepted. The two shapes are
never mixed: an `https://` record carries `chart.archiveDigest` and no `chart.digest`, an `oci://` one the reverse (rule 28).

A repository chart is fetched anonymously (public repositories only; credentials are not supported yet). The sandbox runner checks the
bytes it downloaded against the pin, and the index's `digest` against the pin, before it unpacks anything (see
[blueprint-sandbox](blueprint-sandbox.md)). The pin is authoritative: an index that disagrees refuses, it is never adopted.

core-provider's CompositionDefinition has no field for a Helm repository pin yet (core-provider#929 is open). Until it has one, nothing
downstream of the sandbox pins an `https://` chart: the sandbox runner checks the downloaded bytes against `chart.archiveDigest`, but the
CompositionDefinition written for the blueprint cannot carry it. `chart.digest` is, and stays, the OCI manifest digest. The child catalog
(`rolloutComponents`) renders only `oci://` records and skips an `https://` record.

## The record and its guard

Each blueprint has one record ConfigMap, `<recordPrefix><name>` in `recordNamespace`, written by the portal in
three steps: Register, Validate, Approve. A second ValidatingPolicy, `krateo-blueprint-record`, guards it on
CREATE and UPDATE (DELETE is not matched). The rollout guard and the child catalog trust `approved.*`, so
the policy makes an approval a four-eyes decision that cannot be forged or skipped. The policy only decides whether a write is allowed; what an approver may reach is the approver RBAC below.

All values are strings.

| key | written by | when | changeable afterwards |
|---|---|---|---|
| `chart.url` | the registrar (Register) | CREATE | no |
| `chart.version`, `chart.digest` or `chart.archiveDigest` | whoever submits a version (Register) | CREATE, and later when a new version is registered | yes |
| `chart.metering` | the same writer, at the same moment as `chart.url`, `chart.version` and `chart.digest` (the registrar writes it from the chart's `Chart.yaml` annotation `krateo.io/metering`): `adapter` or `host`; absent means `host`. Records registered before the registrar writes this field have no `chart.metering` and are therefore `host`: an adapter blueprint approved that way bills as `host` until it is resubmitted with `chart.metering: adapter` and approved again | CREATE, and later with a new version | yes, as `chart.version` and `chart.digest`: a change is a new submission (rules 8 to 10) |
| `chart.usage` | the same writer, at the same moment as `chart.metering` (the registrar writes it from the chart's default values, `blueprintContract.usage.metrics[]` of contract v2; during the v1 migration window, `serviceContract.usage.metrics[]` is read for a chart whose only contract key is `serviceContract`, and a chart with both keys is refused; projected to `{name, unit, kind}`, sorted by `name` and serialised compactly, which is rule 22): a compact JSON array of `{"name","unit","kind"}` objects, keys in that order, sorted by name, 1 to 200 entries, which the blueprint sandbox stamps on the test request as the metrics the run must find; absent means none declared | CREATE, and later with a new version | yes, as `chart.metering`: a change, or its removal, is a new submission (rules 8 to 10) |
| `chart.gate` | the registrar, with the other `chart.*` keys, from the critical actions the chart declares (a capability's `gate` in its contract, see the design note on critical actions): a compact JSON array of `{"acr","capability","covers":[{"groups","resources","verbs"}],"label","operations":[{"group","resource","verbs"}]}` objects, keys in that order (alphabetical at every level, as `jq -cS` writes them; for a transition the earlier order is accepted too, see below the rules); `[]` says that the chart declares no critical action (rule 74), sorted by `capability`, 1 to 50 entries; `operations` (1 to 50, sorted by group then resource, none twice, verbs sorted and none twice) are what the gate refuses; `covers` (1 to 100) are the capability's own rules as RBAC reads them (groups, resources and verbs, a `*` matching anything, `<resource>/*` a subresource), so that a gate can be checked against what the capability grants; the exact strings are in `blueprint-rollout/tests/gate-examples.json`; `acr` is the capability's `requiresAcr`, a key of `gatedActions.levels` (the platform's one map, in this chart's values); `label` is 1 to 160 characters, without a quote, a backslash, `;`, a control character, DEL (U+007F), U+2028 or U+2029 (it sits behind the byte-exact denial text); `verbs` are from `create`, `update`, `patch`, `delete`, `deletecollection`, `connect` (admission cannot refuse a read). Absent means no gate | CREATE, and later with a new version | yes: a change, or its removal, is a new submission (rules 8 to 10) |
| `chart.resource` | the registrar, with `chart.gate`: the plural of the blueprint's own kind in `composition.krateo.io` (core-provider derives the kind from `Chart.yaml` and the plural from it; the registrar writes it, the guard never computes it): lower-case letters and digits, at most 63. Absent for a chart with no kind of its own | the same as `chart.gate` | the same |
| `chart.groups` | the registrar, with `chart.gate`: the CRDs the chart really ships, a compact JSON array of `"<group>/<plural>"`, sorted by code point (the order of the UTF-8 bytes), none twice, 1 to 100, none in `composition.krateo.io` (that group's kinds are core-provider's: the blueprint's own is `chart.resource`). Absent means none. Several blueprints can ship CRDs in one group, so the plural is part of the entry | the same as `chart.gate` | the same |
| `chart.by`, `chart.at` | the submitter of the current `chart.version`, `chart.digest`, `chart.metering` and `chart.usage`, written with them and never alone; `chart.by` is the requester (on CREATE it equals `registered.by`) | CREATE, and each time `chart.version` or `chart.digest` changes | only together with `chart.version` or `chart.digest` |
| `chart.console` | the submitter, with the other `chart.*` keys, from the package's descriptor (the same writer and the same comparison with the published package as `chart.gate`; no other writer): a compact JSON object `{"clientId":"<client>","requiresAcr":"<level>"}`; absent means the blueprint has no console that asks for a sign-in level | with a submission | yes: a change is a new submission (rules 8 to 10) |
| `approved.console` | the approval, with `approved.*`: it writes `approved.console` equal to `chart.console` of the version approved (absent on both sides is equal); no other writer | UPDATE only, with an approval | yes: rules 63 to 66 |
| `registered.by` | the registrar, equal to the requester | CREATE | no |
| `registered.at` | the registrar | CREATE | no |
| `validated.version`, `validated.digest`, `validated.by`, `validated.at` | the validator (Validate), all four together, `validated.by` equal to the requester | after Register, again for each new version | yes, always all four together |
| `approved.by`, `approved.at`, `approved.version`, `approved.digest` | an approver other than `chart.by` (Approve), all four together, `approved.by` equal to the requester | UPDATE only, after a validated version passed the sandbox test | yes, only by a new approval; never removed, never partially |
| `approved.metering` | the approver, with `approved.*`, equal to the `chart.metering` of the version approved (absent means `host` on both sides) | UPDATE, at approval | only by a new approval (rules 20, 21). It is the mode billing follows |
| `approved.usage` | the approver, with `approved.*`, equal to the `chart.usage` of the version approved (absent means none, and absent on both sides is equal) | UPDATE, at approval | only by a new approval (rules 24, 25). It is the declaration the sandbox verdict was judged against |
| `approved.gate`, `approved.groups`, `approved.resource` | the approver, with `approved.*`, equal to `chart.gate`, `chart.groups` and `chart.resource` of the version approved (absent means none, and absent on both sides is equal). The platform generates its refusals from these, never from `chart.*` | UPDATE, at approval | only by a new approval (rules 37, 38). A new version registered WITHOUT a gate removes `chart.gate`, `chart.groups` and `chart.resource` (one unit with `chart.version`); `approved.*` stays as approved until the next approval, which carries the absent values. A policy the platform generated from an earlier approval stays until its explicit retirement |
| `approved.submittedBy` | the approver, with `approved.*` (optional: absent, or blank, for a record approved before it existed) | UPDATE only, together with an approval | yes: `chart.by` at that moment, the person who submitted the version approved (rules 42 and 43) |
| `rejected.by`, `rejected.at`, `rejected.version`, `rejected.digest`, `rejected.reason` | a rollout approver other than the submitter, all five together, with the step-up level | UPDATE only | yes: the version and pin of the record, never an approved digest, reason plain text of 10 to 500 characters (no secrets in it: it is shown to the submitter word for word and is in the audit trail); removed only by a new submission (rules 44 to 49) |
| `install.state`, `install.by`, `install.at`, `install.presentBy`, `install.presentAt`, and optionally `install.upgradePolicy`, `install.targets` | a rollout approver, in their own name, with the step-up level; never a program | UPDATE only, never on CREATE | yes: rules 52 to 61 (below) |
| `contract.version` | the portal at Register (record create), optionally; an approver may change it later with a record PATCH | CREATE, or any later UPDATE | yes: set to `v2`, or remove the key. It is the blueprint's opt-in to the blueprint contract check (see `docs/blueprint-contract.md`): absent means not opted in. Rule 26 |

The rules, in the order a violation is reported (the first wins):

1. CREATE: the name must not be in `reservedNames`. A name in that list is refused with a message saying a platform component uses it.
2. CREATE: `registered.by` is the requester.
3. CREATE: `registered.at` is present.
4. CREATE: `chart.by` equals `registered.by`.
5. CREATE: `chart.at` is present.
6. CREATE: no `approved.*` (a record cannot be created already approved).
7. UPDATE: `registered.by`, `registered.at` and `chart.url` do not change and are not removed.
8. UPDATE: when `chart.version`, `chart.digest`, `chart.archiveDigest`, `chart.metering` or `chart.usage` changes (an absent `chart.metering` is `host`), `chart.by` is the requester.
9. UPDATE: when `chart.version`, `chart.digest`, `chart.archiveDigest`, `chart.metering` or `chart.usage` changes, `chart.at` is set to a new value.
10. UPDATE: `chart.by` and `chart.at` change only together with `chart.version`, `chart.digest`, `chart.metering` or `chart.usage`.
11. `validated.*` is written together: all four present, or none changed.
12. `validated.by` is the requester.
13. `approved.*` is written together and never removed.
14. The requester is in one of the `approverGroups` and does not carry `delegatedGroup`. A credential that carries `delegatedGroup` (default `krateo:principal:delegated`, the group authn puts on a credential issued to act for a person) is never an approver, whatever other groups it carries: approving is a person's decision, and an agent only prepares it. authn guarantees that a person's own sign-in never carries this group and that the level group is never put on such a credential; this check is the second safeguard. Requires authn 0.82.0 or later.
15. `approved.by` is the requester.
16. `approved.by` is not `chart.by`: the approver did not submit the version approved (a record with no `chart.by` cannot be approved). This is compared with the submitter of the *current* version, not with `registered.by`: otherwise the approver of version 1 could submit, validate and approve version 2 alone.
17. `approved.version` equals `validated.version`, and `approved.digest` equals `validated.digest`, which equals the pin digest: `chart.digest` for an `oci://` chart, `chart.archiveDigest` for an `https://` one (see [The chart pin](#the-chart-pin)). `validated.digest`, `approved.digest` and `<name>.tested-digest` carry the pin digest of either shape.
18. The sandbox test passed for this digest: in the rollout ConfigMap, `<name>.last-test` starts with `Passed` and `<name>.tested-digest` equals `approved.digest`. **For a blueprint that opted in to the blueprint contract** (the record being written has `contract.version: "v2"`), the same approval also needs `<name>.tested-contract` equal to `v2`: the sandbox run that passed was stamped for the contract and the contract's policy denied nothing in it. The two checks are separate and report separate messages: a test that did not pass gets the first message below whatever the record says, and a pass without `tested-contract` v2, for an opted-in blueprint, gets the second. A blueprint without `contract.version` is checked exactly as before. `contract.version` is read from the record as it will be after the write, so setting it to `v2` in the same write as an approval needs the proof, and removing it in the same write is an approver's right under rule 26 and skips this check; opting in after the approval is not an approval, so nothing is checked then: the proof is collected by testing the same approved digest again (no re-approval is needed, the bytes are the same) or at the next version. Rule 18 applies only when an approval is being written.

18b. **Only with `valuesGuard.enabled`** (the typed sandbox test values, `blueprint-sandbox` chart): the pass counts only for the values it was tested with. `tested` is `<name>.tested-values-typed` in the rollout ConfigMap, which the platform writes from the run (the stamp of the run namespace, or `none`; an absent key counts as `none`); `current` is the sha256 of the exact bytes of `values.yaml` in `blueprint-sandbox-values-<name>` (the bytes the run policy hashed and the object's `krateo.io/values-sha256` stamp), or `none` when the object is absent or its document is empty. The approval needs `tested == current`: a change, a clearing or a deletion after the pass refuses it, ON THE SERVER, with `blueprint-rollout: <name>: the typed sandbox values changed after the test passed; test again before approving (tested-values-typed must equal the current values).` An existing pass with no hashes still approves while no typed values exist, and is refused (a test without the typed values) once they do. Reported after both rule 18 messages, so a blueprint with no passing test is told that first. A whitespace-only edit is a change (the hash is of the bytes): it can only cause a re-test, never a false pass. With the switch off nothing is read and nothing changes. Like rule 18 it applies only when an approval is being written.
19. `chart.metering` and `approved.metering`, when present, are `adapter` or `host`. `chart.metering` has no other rule: it is treated exactly as `chart.version` and `chart.digest` (same writer, same immutability and re-approval model: after an approval, a change to it only moves the record to a new unapproved submission and leaves the approval as it was).
20. `approved.metering` changes only together with an approval (it cannot be edited, or removed, on its own).
21. An approval carries the submission's metering: `approved.metering` equals `chart.metering`, an absent value counting as `host` on both sides, as `approved.digest` equals `chart.digest` (rule 17). Billing follows what was approved, never a pending submission: a registrant who submits a new version with another `chart.metering` changes nothing that is billed until a second admin approves it.
22. `chart.usage`, when present, is a compact JSON array (no spaces) of 1 to 200 objects `{"name":...,"unit":...,"kind":...}` with exactly those keys in that order: `name` matches `[a-z0-9._-]{1,128}`, `unit` matches `[A-Za-z0-9._/%{}-]{1,32}`, `kind` is `gauge`, `capacity` or `counter`. The entries are sorted by `name` ascending in byte order and no `name` appears twice (consecutive names are compared after the split), so a declaration has exactly one valid string. The writer's contract: the registrar reads `blueprintContract.usage.metrics[]` (contract v2) from the chart's default values, which are the one source, except that during the blueprint-contract v1 migration window a chart whose only contract key is the v1 `serviceContract` is read from `serviceContract.usage.metrics[]` instead (the item schema is identical in v1 and v2: `name`, `unit`, `kind`, with the same `name` pattern and `kind` values), and a chart carrying both keys is refused at registration; the window ends when no v1 chart is registered any more. The registrar projects each metric to `{name, unit, kind}`, sorts the list by `name`, and serialises it compactly (no spaces, keys in that order). These are the sandbox verdict client's own limits, so a record that passes here is a declaration the verdict Job accepts. Its approval counterpart is `approved.usage` (rules 23 to 25).
23. `approved.usage`, when present, has the shape of rule 22.
24. `approved.usage` changes only together with an approval (it cannot be edited, or removed, on its own).
25. An approval carries the submission's usage: `approved.usage` equals `chart.usage` (both absent is equal), as `approved.metering` equals `chart.metering` (rule 21). A later change to `chart.usage` is a new submission (rules 8 to 10) that leaves `approved.usage` as it was until a new approval, exactly as for metering.
30. `chart.gate`, when present, is exactly `[]` (no critical action) or has the shape above, with every entry in the alphabetical key order or every entry in the earlier one (`capability`, `acr`, `label`, `operations`, `covers`), never mixed: a compact JSON array of 1 to 50 capabilities, sorted by `capability` with none twice, each with 1 to 50 operations (sorted, verbs sorted and none twice), 1 to 100 covers, and a label of 1 to 160 characters without `"`, `\`, `;`, a control character, DEL (U+007F), U+2028 or U+2029. The whole string is at most 30000 bytes of UTF-8, so a list of many long labels in a non-Latin script reaches it before 50 capabilities: a longer one is refused like one of the wrong shape.
31. `chart.groups`, when present, is a compact JSON array of 1 to 100 `"<group>/<plural>"` names, sorted, none twice, none in `composition.krateo.io`.
32. A gate (`chart.gate`, and `approved.gate` by the same rule) never names the core group (the empty name), `rbac.authorization.k8s.io`, `admissionregistration.k8s.io`, `apiextensions.k8s.io`, or a `*` in a group or resource.
33. A gate names only the verbs `create`, `update`, `patch`, `delete`, `deletecollection` and `connect`.
34. A gate's `acr` is a key of `gatedActions.levels`. The map is the only place a level is translated.
35. An operation is on the blueprint's own kind or on a CRD the chart ships: either its group is `composition.krateo.io` and its resource is exactly `chart.resource` or one of its subresources (`<resource>/...`), or its `<group>/<plural>` (the plural being the resource before any `/`) is in `chart.groups`. `approved.gate` is judged against `approved.resource` and `approved.groups`. Another blueprint's kind is never allowed.
36. `approved.gate`, `approved.groups` and `approved.resource`, when present, have the shapes of rules 30, 31 and 40.
37. `approved.gate`, `approved.groups` and `approved.resource` change only together with an approval.
38. An approval carries the submission's gate, groups and resource: all equal the `chart.*` values (absent on both sides is equal). A later change to `chart.gate`, `chart.groups` or `chart.resource` is a new submission (rules 8 to 10, which now count these two keys as well) that leaves `approved.*` as it was until a new approval.

39. A gate restricts only what its capability grants: for every verb of every operation some cover names the operation's group (or `*`), its resource (or `*`, or `<resource>/*` for a subresource) and the verb (or `*`). The covers are part of what is approved, so the approver sees them, and the check cannot be skipped by leaving them out (a gate without covers is refused by rule 30). The chart value `gatedActions.levels` maps a capability's `requiresAcr` (the key) to `acr` (the name the denial text carries) and `group` (what a person must carry); it is the one place the platform translates a level.
40. `chart.resource` and `approved.resource`, when present, are lower-case letters and digits, at most 63.
41. **Approving or rejecting needs the second factor.** A decision (an approval written, or a rejection added) by an approver who does not carry `decisionStepUp.group` (default `krateo:loa:2`) is refused with exactly `krateo:step-up-required acr=gold capability=blueprint.record.decide; Approving or rejecting a blueprint version`, which the portal reads to ask for the code. This refusal is not made by the Kyverno policy but by a ValidatingAdmissionPolicy of its own (`templates/record-step-up-policy.yaml`) with reason `Forbidden`, so it is an HTTP 403: the portal asks for the code only on a 403, and a Kyverno webhook denial is a 400 whatever reason it names (measured on v1.19.2). It refuses only a decision by a rollout approver without the level group; a caller that is not an approver, or a delegated credential (see rule 14), passes through it and is refused by rule 14 of the record guard, and every other write is untouched by it. Only a decision is asked for: registering, validating and testing write other keys and are not. **This critical action is not in the installer's gated-actions list, on purpose:** that list matches by resource and verb and would also catch registering and testing, and a literal namespace there would stop guarding if the record namespace moved. An empty group fails the render; there is no switch to turn the rule off.
42. `approved.submittedBy`, when it changes, changes together with an approval.
43. At an approval, `approved.submittedBy`, when present, equals `chart.by`.
44. A rejection writes `rejected.by`, `rejected.at`, `rejected.version`, `rejected.digest` and `rejected.reason` together; the reason is plain text of 10 to 500 characters without control characters, DEL, U+2028 or U+2029. No secrets in it.
45. A rejection is written by a rollout approver who is not `chart.by`, and `rejected.by` is that approver (the second person, as for an approval).
46. `rejected.version` and `rejected.digest` are the record's `chart.version` and pin: a rejection is for exactly this digest.
47. A version that was approved (`approved.digest`) cannot be rejected: taking an approval back is a different action, not built.
48. `rejected.*` are added as one whole rejection or removed; nothing else changes them. A write that removes them is a new submission (a new `chart.by` and `chart.at`, rules 8 and 9), which is how the same digest is submitted again after a rejection.
49. A rejected version cannot be approved; an older approval stays in force meanwhile, so tenants keep what they had.
    After a rejection is removed by a new submission, "submitted by" is the person who removed it (rule 8: `chart.by` is the requester of that write). Rejections are protected only as long as nobody may delete in the record namespace: the approver Role has no `delete`, and a person who may delete a record or a key outside this chart's roles can undo a rejection.
50. `chart.groups` and `approved.groups` name no reserved group, with the group named in the refusal. Reserved, by exact name: the platform's own API groups (`core.krateo.io`, `templates.krateo.io`, `widgets.templates.krateo.io`, `builders.templates.krateo.io`, `breakglass.krateo.io`, `showback.krateo.io`, `observability.krateo.io`, `selfservice.krateo.io`, `identity.krateo.io`, `audit.krateo.io`, `accessreview.krateo.io`, `marketplace.krateo.io`, `authn.krateo.io`, `oidc.authn.krateo.io`, `serviceaccount.authn.krateo.io`, `basic.authn.krateo.io`, `oauth.authn.krateo.io`, `ldap.authn.krateo.io`, `ogen.krateo.io`, but not its subgroups such as `keycloak.ogen.krateo.io`) and the Kubernetes components' (`apps`, `batch`, `policy`, `autoscaling`, `k8s.io`, `kubernetes.io`, `cilium.io`, `kyverno.io`, `cert-manager.io`, `wgpolicyk8s.io`); and by suffix everything under `.authn.krateo.io`, `.templates.krateo.io`, `.k8s.io`, `.kubernetes.io`, `.cilium.io`, `.kyverno.io` and `.cert-manager.io`. A provider blueprint's own group (`github.krateo.io`, `git.krateo.io`, `keycloak.ogen.krateo.io`) is not reserved. **Third-party operators are not built in**, because exactly such operators are offered as blueprints on platforms that do not run them yet: where the platform itself runs one, add its group to `extraReservedGroups` (examples: `external-secrets.io`, `generators.external-secrets.io`, `postgresql.cnpg.io`, `barmancloud.cnpg.io`, `k8s.keycloak.org`, `agentgateway.dev`, `mongodb.com` with its subgroups, `clickhouse.com`, `kagent.dev`, `kube.cloud.ovh.com`). `extraReservedGroups` adds groups; nothing removes one from the built-in list.
51. **A version that was approved keeps its digest.** While `chart.version` equals `approved.version`, the pin (`chart.digest`, or `chart.archiveDigest` for an https chart) must be `approved.digest`. Re-submitting the same version with another build is refused; the build needs a new `chart.version`. core-provider enforces the digest the entry carries (a pinned definition shows `Ready` false with `ChartDigestMismatch`, `ChartVersionMismatch` or `ChartUnreadable` and keeps running what it has), and it never changes only the digest at the same version, because hooks and forms do not follow that cleanly.

**The install decision** (install-rules 1, the annotation `blueprints.krateo.io/install-rules: "1"` on the guard: a program that acts on `install.*` reads it first and does nothing if it is missing or lower). `install.state` is `present` or `removed`. `install.by` and `install.at` are who wrote any `install.*` key last, and when. `install.presentBy` and `install.presentAt` are who made the blueprint present, and when. `install.upgradePolicy` is `Manual` (the default) or `Automatic`; `install.targets` is a sorted JSON array of at most 64 names (DNS labels, no spaces); **no `install.targets` means every customer the blueprint is approved for**, so going from none to a list narrows it (a removal, rule 60) and going from a list to none widens it.

52. A record starts with no install decision: `install.*` are not on CREATE.
53. An account named in `installRefusedUsers` (by default the definition writer's, `system:serviceaccount:krateo-definition-writer:definition-writer`) never changes `install.*`, whatever groups it carries. Nothing is exempt: a program that installs reads the record and never writes it.
54. Only a rollout approver, in their own name (not a delegated credential), changes `install.*`.
55. `install.state`, `install.by`, `install.at`, `install.presentBy` and `install.presentAt` are written together; `install.*` are removed only all together.
56. The values have the shapes above.
57. `install.by` is the writer and `install.at` a new time, on every write that changes an `install.*` key.
58. `install.by`, `install.at`, `install.presentBy` and `install.presentAt` change only together with `install.state`, `install.upgradePolicy` or `install.targets`.
59. `install.presentBy` and `install.presentAt` are written only when the state becomes `present` (the writer is `install.presentBy`, with a new time); a repeated `present` leaves them as they were.
60. Removing a blueprint (`removed`, or removing all `install.*` keys), removing a target, and `Automatic` (every customer moves on each new approval) need an approver other than `install.presentBy`; `Automatic` only on a blueprint that is already present, so never on the write that makes it present, whatever stood there before (a write that makes a blueprint present clears it or sets `Manual`). Removing a target includes going from no `install.targets` to a list.
61. Only a blueprint with an approval (`approved.digest`) can be made `present`.
62. **An undecided submission is changed by its submitter.** While the version in the record has neither been approved (`approved.digest` equal to its pin) nor rejected, only `chart.by` changes its package data (`chart.version`, the pin, `chart.metering`, `chart.usage`, `chart.gate`, `chart.groups`, `chart.resource`, `chart.console`), in one write or several. Anyone else rejects it first (rule 45, with a reason) and then submits the new version; the rejection stays in the record. After an approval or a rejection anyone may submit the next version, and a record that has no submission yet is not protected, so registering is unchanged.
63. `chart.console` and `approved.console`, when present, are a compact JSON object `{"clientId":"<client>","requiresAcr":"<level>"}` with the keys in this order: a client of 1 to 63 characters (letters, digits, dot, underscore and hyphen, starting with a letter or digit) and a level of 1 to 63 characters from letters, digits and `:._-`.
64. The level of a console is a key of `gatedActions.levels`: the platform's map is the only place a level is translated.
65. `approved.console` changes only together with an approval.
66. An approval carries the submission's console: `approved.console` equals `chart.console` (absent on both sides is equal). A later change to `chart.console` is a new submission that leaves `approved.console` as it was until a new approval.

**Rule 74: an approved gate does not disappear by leaving it out.** While `approved.gate` names an action, a new submission and an approval with `chart.gate` absent are refused, with a sentence that says what to do. An absent `approved.gate` and `[]` mean the same, everywhere that reads it; at a first registration an absent `chart.gate` and `[]` are both accepted. A version whose chart declares no critical action any more says `[]`; the approval copies it (rule 38), the approver sees the actions as removed, and the gate writer lifts them. Where no action was approved before, an absent key still means none. Other writes to the record are not asked.

**The earlier key order** (`capability`, `acr`, `label`, `operations`, `covers`) is accepted for a transition, so that a writer of that order and records written in it keep working. It is removed once both hold: the portal that writes the alphabetical order is in use, and this command lists no record (then rewrite none; there is nothing left to rewrite):

```sh
kubectl -n krateo-blueprint-records get configmap -o json \
  | jq -r '.items[] | select(.metadata.name | startswith("blueprint-record-"))
      | select([.data["chart.gate"], .data["approved.gate"]] | any(. != null and startswith("[{\"capability\""))) | .metadata.name'
```

`approved.gate` stays a byte for byte copy of `chart.gate`, whichever order that has.

**The rule number.** Every refusal of the record guard ends with `[rule <number>]`, the number of the rule that refused (`[rule 18b]`), taken from the prefix each rule already carries and added in one place, the policy's `messageExpression`. Numbers are stable: a new rule gets a new number, and a number is never reused for another rule. When several rules refuse one write, the answer is the first of them in the order of the numbers as text (`"18"` before `"18b"` before `"2"`), as before. A caller that compares a whole sentence must now expect the suffix; one that looks for the sentence inside the answer is not affected.

Every change of an `install.*` key also asks the second factor, as a decision does: without the level group the write is refused with HTTP 403 and `krateo:step-up-required acr=<acr> capability=blueprint.install.decide; Installing or removing a blueprint` (the same policy object as rule 41, its own validation). `install.state` is the record's decision, not the composition's: whoever removes a CompositionDefinition directly is gated by the installer's gated actions, not by this rule.

Who writes a new version into an existing record: today nobody. The portal's register form only creates a record (its own comment calls the new-version update "FUTURE FLOW, not built"), and "update to the latest version" patches the CompositionDefinition, not the record. When the new-version write is built it must write or remove `chart.gate`, `chart.groups` and `chart.resource` in the same write as `chart.version` and `chart.digest`. The guard cannot refuse a stale gate by itself: a new digest with an unchanged `chart.gate` is also what a new version of the same gate looks like. What stops a stale gate is the approval: the approver sees the gate that will be enforced, and `approved.*` must equal it.

27. `chart.url` is `oci://<host>/<path>/<chart>` or `https://<host>/<path>/<chart>` (host `[A-Za-z0-9.-]+` with an optional port, then one or more path segments `[A-Za-z0-9._-]+`, `~` also in an `https://` one). No userinfo, query or fragment, and never `http://`.
28. The pin is not a mix: an `https://` URL has `chart.archiveDigest` and no `chart.digest`, an `oci://` URL has `chart.digest` and no `chart.archiveDigest`.
29. The pin digest, `chart.digest` for `oci://` or `chart.archiveDigest` for `https://`, is `sha256:` followed by 64 lowercase hex characters (a bare hex string, an uppercase one, a short one or another algorithm is refused).

Rules 27 to 29 are checked on CREATE and when `chart.url`, `chart.digest` or `chart.archiveDigest` changes, so a record written before they existed is not refused for an unrelated update.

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
blueprint-rollout: <name>: chart.url must be oci://<host>/<path>/<chart> or https://<host>/<path>/<chart> (a Helm repository URL and the chart's name); plain http:// is not accepted.
blueprint-rollout: <name>: an oci:// chart is pinned by chart.digest (the manifest digest) and an https:// chart by chart.archiveDigest (the sha256 of its .tgz); the two are never mixed.
blueprint-rollout: <name>: the chart's pin digest (chart.digest for oci://, chart.archiveDigest for https://) must be sha256: followed by 64 lowercase hex characters.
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

## Limits and scale

Kyverno evaluates the policy with a fixed CEL cost budget per request, and a request over it is refused
with `per-program cost limit exceeded` whatever it asked for. The policy is written to stay far under it:
it works out which blueprints a write changes (it does not look at the others), and reads a key only by
index, never with `in` over the whole ConfigMap (that costs the size of the map on every use and made
every write fail at about 50 blueprints before this was fixed).

Measured on kind with Kyverno v1.19.2 and 50 tenants (each figure one write, wall time of the request):

| Blueprints (keys) | Ordinary key, one blueprint, add a blueprint, raise a stage with 1, 10, 50 tenants | Many blueprints in one write |
|---|---|---|
| 500 (1500) | all admitted, 0.12 to 0.19 s | 200 admitted; 201 refused by the limit below |
| 1500 (4500) | all admitted, 0.25 to 0.34 s | 320 admitted; 640, 1000 and 1500 refused by the evaluator's cost limit |
| 2800 (8400, near the 1 MiB ConfigMap limit) | all admitted, 0.54 to 0.60 s | 200 admitted; 201 refused by the limit below |

So the number of blueprints changed by one write is what costs, and it is bounded here, with room: a
write that changes more than `maxChangedBlueprints` (default 200; one blueprint counts once however many
of its keys change) is refused with `this write changes more blueprints than one write may change (maxChangedBlueprints).
Split it into several writes.` The platform's own writers change one blueprint per write (a test run stamps its blueprint's
`last-test` and `tested-digest`). The largest permitted record (`chart.usage` 200 entries, `chart.groups`
100 names) is approved in 0.14 s. CI runs this (`blueprint-rollout-scale-kind`): 500 blueprints, 50
tenants, a write at the limit admitted, one above it refused by this message and never by the cost limit.

A blueprint that a write does not change is not judged again by that write. So an old inconsistency
no longer blocks an unrelated change, and one thing is no longer reported at the next write: a
tenant listed for a `selected` blueprint whose Namespace has since been deleted. Before, every write to the
ConfigMap was refused with "these tenants do not exist" until someone fixed it; now nothing reports it until
that blueprint's own keys are written. This is a known limit. Nothing else a later change elsewhere can
make invalid is lost: a record changed after a raise was never re-checked by a write to the ConfigMap, and
the other rules (stage lowered or removed, unknown stage, tenants removed, who may write what) only concern
the keys a write changes.

The sandbox guards were not measured the same way. Their `in` tests are over a request's own small
record (a fixed set of keys), and `values-guard` refuses values over 4800 bytes before it parses
anything, so their cost is bounded by the object, not by how many blueprints exist.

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
| `recordNamespace` | `configmaps`, any name | `get`, `patch` (no `create`: see below); also `list` with `approverRbac.listRecords` |
| `config.namespace` | `configmaps` named `config.name` (and `settingsName` when `settingsNamespace` is the same namespace) | `get` |
| `settingsNamespace`, when it is not `config.namespace` | `configmaps` named `settingsName` | `get` |

**Listing the records.** With `approverRbac.listRecords: true` (default `false`) the approver groups may also `list` in `recordNamespace`, so that the portal can show what waits for approval. A list returns every ConfigMap of that namespace whole: all the keys of each record, among them who registered, validated, approved or rejected a version and the reason of a rejection. There is no `watch`, and the Role for `valuesNamespace` does not change. A page selects the `<recordPrefix>*` names.

**The typed sandbox test values** live in a namespace of their own, `valuesNamespace` (default `krateo-blueprint-sandbox-values`), rendered with the approvers' `get` and `patch` there only with `valuesGuard.enabled`; the record namespace holds records only, and a policy refuses to create or change a `blueprint-sandbox-values-*` object in it. **No create right here.** The approvers' `create` on ConfigMaps in `valuesNamespace` is rendered by the `blueprint-sandbox` chart next to the guard that limits it (`docs/blueprint-sandbox.md`, "Test values typed in the portal"), and only while that guard is installed in the cluster. This chart renders none, so installing the charts in either order opens nothing.

The chart grants RBAC only in namespaces it creates (the record namespace) or the platform guarantees (`krateo-system`). The
page's widget and RESTAction reads are not granted here: the page chart that owns the page namespace grants them. A test
asserts that the chart renders no object outside the record, settings and rollout namespaces.

The record rule is unnamed because record names vary and RBAC has no prefix match. It means an approver can `patch`
every ConfigMap in `recordNamespace`, so that namespace must hold only records, each with its
own guard; this is why the settings (which list the approver groups) render in `settingsNamespace`, where an
approver can only read them, and why the chart fails to render with `settingsNamespace` equal to `recordNamespace`.

The same namespace also holds `blueprint-sandbox-values-*` ConfigMaps (the typed test values), which are not records: their own guard is in the blueprint-sandbox chart, and approvers can patch them there (and create them, where that chart's typed test values are on). Anything that lists the records must select `<recordPrefix>*` names only.

The settings ConfigMap (`settingsName`) also carries `decide.reject: "true"`. It is a fact about the release, not a setting: a constant of the template, present because the record guard rendered with it enforces the rejection rules (the rules that govern `rejected.*` and its removal by a new submission, and that stop an approved digest being rejected or a rejected one approved). The guard has no switch, so the key is always there in a release that has the rules; the portal shows "Reject" only when it is `"true"` and greys it out, with the reason, when it is missing. An approver can read it and cannot change it.
A test asserts that no ConfigMap of the chart lands in `recordNamespace`, and the kind test patches as a user of an
approver group to show the guard still evaluates the write.

## Other RBAC is not this chart's job

Apart from the approver RBAC, the chart creates no other Role, and never a ClusterRole (the one exception is the read-only role of the optional definition delete guard, below, rendered only when that guard is on). For the policy to read what it needs, Kyverno's
**admission controller** must be able to `get` ConfigMaps in the record namespace and `list`
Namespaces. Kyverno's default aggregated roles already grant both; if you restrict them, grant it
where the rest of Kyverno's access is granted. The background controller
needs nothing from this chart: it is only the identity allowed to write the test keys.

## The definition delete guard

A blueprint's definition can't be deleted while applications of it exist. This is an optional part of the chart, **off by default**
(`definitionGuard.enabled: false`; with it off none of the guard is rendered, and the settings ConfigMap only gains `activeRules: []`).

**Why admission.** Kubernetes accepts the delete of a `CompositionDefinition`. core-provider sees it afterwards and, when it was the last definition
of its kind, uninstalls every application of the kind and removes the generated CRD (measured on core-provider 2.13.187: the delete returned after
109 seconds, the CRD, the application and its ConfigMap were gone). core-provider cannot refuse after the fact; only an admission policy can. A
`ValidatingAdmissionPolicy` cannot count other objects, so the guard is a Kyverno `ValidatingPolicy` (`krateo-definition-delete-guard`, Kyverno 1.19.2, the
same engine as the rest of this chart) that lists them.

**What it reads, live, on every DELETE of a definition.**

- The definition's own `status`: `kind`, `apiVersion` and `resource` (the plural) of the CRD core-provider generated for it.
- The applications: a list of that kind in all namespaces, selected by the labels core-provider puts on every application,
  `krateo.io/composition-definition-name` and `krateo.io/composition-definition-namespace` (measured: core-provider adds them itself). An application that
  is already being deleted still counts until it is gone.
- The other definitions: the delete is **allowed** when another definition exists that is not being deleted, is not remote (`spec.deploy.targetRef` unset)
  and has the same group and kind (`status.managed`, or `status.kind` with the group of `status.apiVersion`). This is core-provider's own condition for
  taking applications over when a definition disappears (`adopterFor` in its compositiondefinitions controller: the oldest live local definition of
  the kind adopts them and moves them to a version it serves). Measured: with a second definition of the same chart, the delete was accepted and
  the two applications were re-labelled to the second definition and kept. A definition that has not reconciled yet has no status and does not count: the
  guard refuses rather than guess.

**The rule, and its text.** One fixed sentence, with the number of applications and nothing else from the request:

> A blueprint's definition can't be deleted while applications of it exist (2 left). Delete the applications first, or keep another definition of the same kind. [rule 71]

If the definition has a generated kind in its history (the annotation `krateo.io/external-create-succeeded`) but its `status.kind` is gone, the
applications cannot be looked up and the delete is refused with "The applications of this blueprint's definition could not be checked, so it can't be
deleted. [rule 71]". A definition that never generated a kind (no `status.kind` and no such annotation) is deleted as usual.

**Allowed without a count.**

- Accounts in `definitionGuard.exemptUsers` (exact user names; a service account is `system:serviceaccount:<namespace>:<name>`; no wildcard; empty by
  default). The check is in the webhook's own match conditions, so the API server does not call Kyverno for them. Name the service account of the
  platform's installer step here, or an update that removes a blueprint on purpose is refused as well.
- A definition annotated `krateo.io/deletion-policy: orphan`. Measured: core-provider then removes the definition and leaves the generated CRD, the
  applications and their objects in place, so there is nothing for the rule to protect.

**Fail closed.** `failurePolicy: Fail`, `Deny`. If the list cannot be read, the delete is refused. The engine cannot catch an error inside the policy, so
the person sees Kyverno's text, not ours: `admission webhook "vpol.validate.kyverno.svc-fail-finegrained-krateo-definition-delete-guard" denied the
request: Policy krateo-definition-delete-guard error: error: failed to list resource: permission denied: <plural>.composition.krateo.io is forbidden ...`
(measured with the ClusterRole removed; the count comes back with our own sentence when it is restored). The webhook is scoped to the DELETE of
`compositiondefinitions` only (match constraints), so Kyverno being down blocks nothing else. Measured with Kyverno's pod gone and its webhook
configurations in place (a crash or a lost node): the delete of a definition is refused in about 90 ms with `failed calling webhook ...: connection refused`,
and an unrelated write is not. A graceful stop (the admission controller scaled to 0) is different: Kyverno removes its own webhook configurations, and
with Kyverno **uninstalled** or stopped that way the delete is accepted (measured): the guard is only as present as Kyverno.

**The order a portal follows.** Switch the guard on only with a portal version that deletes a blueprint's applications before its definition; an older one
shows the refusal. Measured: with one application still being deleted the definition's delete is refused (HTTP 400, reason from Kyverno's webhook, not
403) with the text `admission webhook "vpol.validate.kyverno.svc-fail-finegrained-krateo-definition-delete-guard" denied the request: Policy
krateo-definition-delete-guard failed: A blueprint's definition can't be deleted while applications of it exist (1 left). Delete the applications first, or keep another definition of the same kind. [rule 71]`
(the `message` of the Status; the status `code` is 400). An application created between the two steps is refused the same way. Once every application is gone the delete
goes through, the generated CRD goes with the definition, and nothing of the applications is left.

**Taking over.** Measured with a second definition of the same chart at another version: after the first definition was deleted the applications were the same
objects (same UIDs, their release objects untouched), labelled to the second definition and moved to the version it serves.

**Open limit.** Two definitions of one kind deleted at the same moment could each count the other as its successor. Measured once (one with applications, one
without, deleted in parallel): the one with applications was refused. The window exists only while both requests are admitted before either is marked as being deleted.

**Telling a page that it is on.** The read-only settings ConfigMap (`blueprint-rollout-settings`) has the key `activeRules`, a JSON array of numbers in
ascending order, built from the same value as the policy: it contains 71 exactly when `definitionGuard.enabled` is true (`[]` otherwise). It lists only rules that a
switch turns on; always-on rules are not in it.

**Rights.** One read-only ClusterRole `krateo-definition-delete-guard`, aggregated into Kyverno's admission controller by the label
`rbac.kyverno.io/aggregate-to-admission-controller: "true"`: `list` on every resource of the group `composition.krateo.io` (the kinds are generated, so
there is no name list; a Role cannot list across the tenants' namespaces) and `list` on `compositiondefinitions.core.krateo.io`. No `get`, no `watch`, no
right on Secrets, and a tenant is bound to nothing. This is the only ClusterRole the chart renders, and only with the guard on.

**Speed.** `definitionGuard.timeoutSeconds` (1 to 30, default 10) is the API server's wait for the policy. Measured on a small machine in three runs, a server-side
dry-run delete: 70 to 100 ms allowed with 0 applications; refused in 140 to 160 ms with 1 and with 50 applications and in 150 to 260 ms with 500 (the
count in the sentence was exact each time), against the 10 second default. The list is the only cost, so the time grows with the number of applications of that one definition, not of the platform.

**Deleting a namespace or the whole platform.**

- Deleting the namespace that holds a definition while its applications live in other namespaces: the namespace controller's delete of the definition is
  refused, so the namespace stays `Terminating` with its applications untouched, and its condition `NamespaceDeletionContentFailure` carries our sentence, so the
  cause is readable on the namespace. Deleting the applications lets it finish by itself (measured). With the
  guard off the same namespace delete is accepted and the applications go with it. The guard does not exempt the namespace controller: doing so would make
  every namespace delete uninstall the applications of its definitions. Delete the applications first, or annotate the definition `orphan`.
- Deleting the whole platform: delete the applications first (or the namespaces that hold them, then the definitions), or remove the guard (`helm uninstall`
  of the chart, or `definitionGuard.enabled: false`) before the definitions. Removing Kyverno itself removes the guard with it (above).

**Verified.** `blueprint-rollout/tests/definition_guard_test.yaml` (helm-unittest: off by default, the policy, the exempt accounts, the text, the
role); `hack/kyverno-definition-guard-test.sh` (Kyverno CLI cases, every refusal's text byte for byte); `hack/kyverno-definition-guard-controls.sh` (every
rule removed in turn, the cases must fail); `hack/kind-definition-guard.sh` (live on kind with Kyverno 3.9.2 and core-provider 2.13.187, two tiny blueprints:
refused with applications, allowed without, allowed with a second definition, allowed for the exempt account and with the orphan annotation, refused when
the list is unreadable, dry-run, `--cascade=foreground`, `background` and `orphan`, deletecollection, the namespace, scale at 0, 1, 50 and 500
applications, Kyverno's pod gone and Kyverno removed; every refusal has a control run without the rule, and `PLANT=1` installs no guard so the rows must go red).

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
| `approverRbac.listRecords` | `false` | also let the approver groups `list` the ConfigMaps of `recordNamespace` (see "Approver RBAC") |
| `valuesGuard.enabled` | `false` | render rule 18b (a pass counts only for the typed test values it was tested with) and the rollout keys only the platform writes; set it together with `blueprint-sandbox`'s `valuesGuard.enabled` (`hack/check-values-guard-switch.sh` runs in CI) |
| `approverGroups` | `["admins"]` | groups allowed to change a stage or tenants, and to approve a blueprint version |
| `delegatedGroup` | `krateo:principal:delegated` | a caller carrying it is never an approver (stage, tenants, approval) |
| `installRefusedUsers` | the definition writer's service account | accounts that never write `install.*` (rule 53) |
| `decisionStepUp.group`, `decisionStepUp.acr` | `krateo:loa:2`, `gold` | the level group a decision needs, and the acr the refusal asks the portal for (rule 41) |
| `extraReservedGroups` | `[]` | API groups added to the reserved list of rule 50 |
| `reservedNames` | `[]` | blueprint names a record may not take (see the record guard); supplied by the platform installer |
| `backgroundController.namespace`, `.name` | `kyverno`, `kyverno-background-controller` | the one identity allowed to write `last-test` and `tested-digest` |

The chart renders the two policies, the settings ConfigMap, the approver RBAC (two Roles, and two RoleBindings per approver group) and, unless `createRecordNamespace` is `false`, the record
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
below `0.3.785`.

**Withdraw is not supported, and the child must keep the CompositionDefinitions.** The guard refuses lowering
a stage or removing tenants, so an entry never legitimately leaves the list. If one did leave (a record
edited so it no longer validates, the ConfigMap restored from an old copy), the child installer would prune
its CompositionDefinition. The child installer stamps `helm.sh/resource-policy: keep` on the
CompositionDefinition of an appended `registerOnly` entry (installer #1342, first in installer `0.3.751`),
and Helm reads `keep` from the live object, so it must be stamped by a render before any entry could go.
The floor for the child installer is `0.3.785`, the first whose schema also takes every key of such an entry
(`statusDataTemplate[].schema`); an older one refuses its whole component list. The chart's default pin
(`childKrateo.installer.version`) is above it, and a unit test renders the shipped default with the switch on so a stale default fails CI. A kept CompositionDefinition whose entry is
gone keeps its instances but nothing rebuilds it.

**When a change reaches a child.** Changing the rollout ConfigMap does not change the SelfserviceKrateo, so
nothing triggers a render. The composition dynamic controller re-renders every resync interval (flag
`--resync-interval`, env `COMPOSITION_CONTROLLER_RESYNC_INTERVAL`, default 3 minutes): each observe runs a
Helm upgrade dry run with live lookups and compares the release digest. Expect an exposed blueprint to
reach a child within about one resync interval plus the child installer's own reconcile; no trigger is built
for it. A deployment that sets a longer interval on its controllers sees a proportionally longer lag.

Tests: `chart/tests/child_rollout_*_test.yaml` (helm-unittest with a faked cluster).

### Where the blueprints are registered

By default the CompositionDefinitions are in `krateo-system` inside the customer's platform, beside the platform's own parts. Teams inside
the platform (`child-tenancy-tenants`) can only be given blueprints from `krateo-catalog`, so a platform that is to have teams needs an entry
in the `ChildPlatformProfile`:

```yaml
childKrateo:
  blueprintRollout:
    platforms:
      - namespace: tenant-alpha      # the platform's namespace
        name: dev                    # its cluster name
        definitionNamespace: krateo-catalog
```

- **Write the entry before the platform is ordered.** Once a platform has a blueprint from the rollout, another namespace is refused: the
  present CompositionDefinition would stay and a second one would appear beside it.
  The refusal stops every other change of that platform too, until the entry is as it was; its text says what to put back.
- Don't take a blueprint out of a platform's list again. The platform's installer refuses a list that has become shorter, and with it every
  later change, until the blueprint is back. The render can't see such a blueprint and doesn't refuse: if the place was changed in between and
  the blueprint comes back, there are two definitions of it.
- Switching teams on doesn't change the place. A platform without an entry keeps its blueprints in `krateo-system`; its teams work, and a
  team that asks for one of them reads "not offered" in its status.
- With an entry for `krateo-catalog` and teams switched on, the group of the teams reads the definitions there (`readerGroups`). Every
  member sees every blueprint in that namespace; creating one still takes the team's own right.
- An entry for `krateo-system` is the same as no entry. Two entries for one platform are refused.

## Verified

- `blueprint-rollout/tests/` (helm-unittest, run in CI): the policy renders as above, carries each
  message word for word, follows relocated values (including a custom record namespace), the record
  Namespace renders on and off, and the schema rejects unsafe values.
- `blueprint-rollout/hack/kyverno-test.sh` (the Kyverno CLI v1.19.2, run in CI) renders the chart and
  runs 297 cases for the rollout guard and the record guard (and 13 more, in `typed-values-cases.json`, for the typed sandbox values: rule 18b) (each rule allowed and refused, the exact messages, and requests outside the guarded ConfigMaps), one per outcome of each rule, both ways. The record cases cover every refusal and its allowed counterpart: registering as someone else, a reserved name, a record created approved, changing registered.* or chart.url, partial or removed validated.* and approved.*, an approval by the submitter of the version, by a non-approver, the later-version bypass (the approver of version 1 submitting, validating and approving version 2 alone), a spoofed or unsynchronised chart.by and chart.at and for another user, an approved version or digest that is not the validated and chart ones, a test that is missing, failed, stale or for another blueprint, re-approval of a newer version, and registering a newer version after an approval. The contract cases cover rule 18 for an opted-in blueprint with and without `tested-contract` v2 (including a test that did not pass, a `tested-contract` that is cleared, is not `v2`, belongs to another blueprint or is missing with no rollout ConfigMap to read, and a blueprint that has not opted in), and the platform-only rule for `tested-contract` (the platform writing and removing it, an approver removing it admitted as for `last-test`; an approver, a member and a same-named service account elsewhere refused; a forgery while raising a stage; an unchanged value; a create). The rollout cases add that an approval write does not void a passed test, and that a newer version cannot be raised until it is tested and approved again. The rollout guard cases: the raises, a stale or missing test, the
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

### What an approval does and does not pin

- An approval pins the chart's OCI manifest (`approved.digest`), not the images the chart names. A chart that names an image by tag can still change in content; the approval page should list `status.chartImages` and mark the images without a digest (a later change, a note only).
- **Never delete an approved version from the registry.** A tenant's definition that cannot fetch the pinned digest goes not Ready (`ChartUnreadable`) and keeps what it runs.
- A pinned definition gets a controller of its own in core-provider (about 50m CPU and 128Mi), even when pools are on: fine for customers' blueprints, not for platform components.
