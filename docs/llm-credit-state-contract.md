---
type: Runbook
title: llm-credit-state contract
description: The public contract of the llm-credit-state ConfigMap written by the trial-reaper: key format, fields, state values, the consumer rule, cadence, key removal, compatibility promise and reader RBAC.
tags: [credits, llm, trial, reaper, contract]
timestamp: 2026-12-14T00:00:00Z
---

# `llm-credit-state` contract

The trial-reaper writes the ConfigMap `llm-credit-state`. Besides the selfservice chart, other components read it, for
example a relay that ends the open sessions of suspended tenants by watching it. This page is that public interface.
How the numbers are computed is in [llm-credits](./llm-credits.md); this page is only what a reader may rely on.
The offline test `trial-reaper/tests/test_credit.py` (class `StateContract`) reads the tables below and fails when the
code and this page disagree.

## Where and how it is keyed

* **ConfigMap** `llm-credit-state`, in the trial-reaper release namespace (`creditNamespace`, `krateo-system` on a platform).
  The reaper labels it `app.kubernetes.io/managed-by: trial-reaper`.
* **One data key per tenant namespace**, the namespace name, for example `tenant-example`. The value is a JSON object
  (a string), serialized with sorted keys.
* A namespace with a metered plan has a key. A namespace on an unmetered plan and a namespace without an owner have none.
  An absent key is not a suspension.

## Removal

The reaper removes a tenant's key on the **next pass** (within one `intervalSeconds`) after either:

* the tenant namespace no longer exists (it is deleted and gone, not merely Terminating), or
* the namespace is on a plan that is not metered (a suspended tenant moved to such a plan is active again).

So a key that disappears from the ConfigMap means the tenant namespace was removed or left metering. It does not say the
composition is gone: deleting a composition while its namespace remains does not remove the key, and neither does a
namespace that lost its owner label (its last entry stays, with `checkedAt` no longer advancing). A reader that must end
sessions of removed tenants treats a deleted key like a deleted tenant, and decides on `state` for keys that remain.
The reaper does this only when the namespace list it read is non-empty (an empty read removes nothing), and while the
whole reaper is in practice mode it writes nothing, so nothing is removed.

## Fields

`required` fields are present in every entry the reaper writes. `optional` fields are present only as described.
`string?` means the JSON value may be `null`. Timestamps are RFC 3339 UTC with seconds, `2026-01-31T09:30:00Z`.

<!-- contract:fields -->
| field | type | presence | meaning |
|---|---|---|---|
| `plan` | string | required | The plan the allowance is counted under (`trial` or `standard`; only metered plans have an entry). |
| `planSince` | string? | required | When the tenant entered this plan, as seen by the reaper. `null` on the first pass that sees the tenant; set to that pass's time when the plan later changes. |
| `owner` | string | required | The tenant's owner identity: the namespace label `krateo.io/tenant-user`. Spend is read and summed per owner. |
| `state` | string | required | One of the values in the state list below. |
| `since` | string | required | When `state` last changed, or when the window last changed. Stable across passes while neither changes. |
| `windowStart` | string | required | Start of the window the allowance is counted over, aligned down to a 5-minute ledger boundary. |
| `windowEnd` | string? | required | End of the window (the next signup anniversary). `null` for `trial`, whose window is the tenant's lifetime. |
| `spentUsd` | number | required | USD spent by the owner in the window, rounded to 6 decimals. |
| `allowanceUsd` | number | required | The allowance in USD that was compared against `spentUsd` (the plan's, or the admin override). |
| `allowanceSource` | string | required | `plan` or `override`: where `allowanceUsd` came from. |
| `namespaceUID` | string | optional | The UID of the namespace the entry was written for. A reader that knows the UID of its own namespace ignores an entry that names another one; the reaper starts a new entry when a namespace of the same name has a different UID. Absent in an entry written before the field existed. |
| `checkedAt` | string | required | When the reaper last evaluated this tenant successfully. |
| `usedUsd` | string | required | `spentUsd` as text with two decimals (`"3.20"`), for display. The block is evaluated with the unrounded `spentUsd`; `state` is the only truth for "used up". |
| `usedAt` | string | required | When `usedUsd` was last published: it moves when `usedUsd` or `state` changes, or when the last value is an hour old, never on every pass. |
| `reason` | string | optional | Only when `state` is `suspended`: `trial_exhausted` (plan `trial`) or `monthly_limit` (any other metered plan). |
| `suspendedUntil` | string | optional | Only when `state` is `suspended` and the window has an end (`monthly_limit`): the window end, when the allowance renews. Absent for `trial_exhausted`. |
| `notice80At` | string | optional | When the 80 % notice of the CURRENT window was recorded (the Event `LLMCreditNotice80`, or only the record when the spend passed 100 % at once). Absent until then and in a new window. A reader may show it as "nearly used up". |
| `notice100At` | string | optional | When the 100 % notice of the current window was sent (Event `LLMCreditNotice100`). Absent until then and in a new window. |
<!-- /contract:fields -->

A tenant is suspended when `spentUsd >= allowanceUsd`; an allowance of `0` suspends at any spend.

## `state` values

The complete set of values the reaper can write:

<!-- contract:states -->
* `active`
* `suspended`
<!-- /contract:states -->

## Consumer rule

* `state == "active"` means serve.
* **Anything else means suspended**: `suspended`, a value this page does not list, an empty or missing `state`, or a
  value that is not a JSON object. A reader must not treat an unknown value as active.
* Parse the value as JSON and ignore fields you do not know: fields are added over time.
* If the reaper cannot read a tenant's spend (the usage service is unreachable, an error status, an unexpected unit, no
  token) it keeps that tenant's entry exactly as it was and writes an Event, so `checkedAt` stops advancing. The reaper
  fails closed on suspending and restoring: it neither suspends nor restores on an unknown. A reader that needs freshness
  can compare `checkedAt` with the clock; it is not part of the serve/suspended decision.

## Writes and the empty map

* The reaper writes the ConfigMap with one `kubectl apply` of the whole object per pass: an in-place update of the one
  object, a single API write. It never deletes and re-creates it, so a reader never sees a missing or half-written
  ConfigMap during an update. The ConfigMap is created by the first write; before that it does not exist (a reader must
  tolerate NotFound). Nothing in the chart deletes it on a normal pass.
* A pass writes only when the data changed, and never when it cannot trust its inputs. If the reaper cannot list
  namespaces or read its config, or cannot read the current state, the pass aborts and writes nothing. A failed listing
  never produces an empty map.
* An **empty `data` map is legitimate and healthy**: it is written when the last metered tenant is removed or moves
  to an unmetered plan while other namespaces still exist. The reaper then keeps the empty ConfigMap rather than
  deleting it. A reader can therefore see an empty map after a bulk removal; it is the result of real removals, not of
  an error.

## `owner` is the join key

`owner` equals the `owner` metadata the gateway client key carries (the selfservice chart renders it from the same
namespace label). Join an entry to a client key by `owner`, not by namespace name. One owner can have several tenant
namespaces; each has its own entry and all of them carry the same `owner`.

## Cadence

The reaper evaluates every metered tenant once per pass, every `intervalSeconds` (default 300 seconds, the chart value
`intervalSeconds`, env `RECONCILE_INTERVAL`). The ConfigMap is rewritten after a pass whenever anything in it changed,
which for a metered tenant is every pass because `checkedAt` advances. Spend is read over whole 5-minute ledger
windows, so the newest window still filling is not counted: a state change can lag the underlying usage by the pass
interval plus up to 5 minutes. Treat the ConfigMap as eventually consistent and react to watch events, do not poll faster.
While the credit pass is in practice mode (`dryRun: true` with `blockOverLimit` unset, or `blockOverLimit: false`) the reaper blocks nobody: it releases the suspensions it set itself (the entry becomes `active`, `reason` and `suspendedUntil` removed) and, when the notices are on (`blockOverLimit` set explicitly, or `dryRun` false), keeps the entries current (always `active`) and sends the 80 % / 100 % notices.
While the whole reaper is in practice mode with `blockOverLimit` left out it writes nothing else. An entry suspended with a `reason` this contract does not list is never released by the reaper.

## Compatibility promise

Fields and `state` values are only ever **added**. Renaming or removing a field, changing a field's type or meaning,
changing the key format, or removing a `state` value is a breaking change and gets a changelog fragment (`changelog.d/`) marked BREAKING.
A new `state` value is announced in a changelog fragment too, and is already safe for readers that follow the consumer rule.
The test named above pins this page to the code, so neither can change without the other.

## RBAC a reader needs

A reader needs `get`, `list` and `watch` on this one ConfigMap in its namespace, restricted by `resourceNames`. A
`watch` or `get` on a single named object works with `resourceNames`; a plain `list` does not, so start the watch with
a `metadata.name` field selector.

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: llm-credit-state-reader
  namespace: krateo-system
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    resourceNames: ["llm-credit-state"]
    verbs: ["get", "watch"]
```

Grant nothing else. A reader never needs a Secret, and the state does not contain one: the reaper itself never reads or
writes a client key Secret for credits.
