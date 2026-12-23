---
type: Runbook
title: USD LLM credits
description: How the trial-reaper computes each tenant's USD LLM spend against its plan allowance, publishes the state, and how the gateway key carries it so the gateway answers 402.
tags: [credits, llm, trial, reaper, gateway]
timestamp: 2026-12-05T00:00:00Z
---

# USD LLM credits

Allowances, in USD, are chart values of `trial-reaper` (`credits.trialUsd: 7.5`,
`credits.standardMonthlyUsd: 40`). The feature is off until `credits.enabled: true`.

| Plan | Allowance | Counted over |
|---|---|---|
| `trial` | `trialUsd` | the tenant's whole life, from the signup instant |
| `standard` | `standardMonthlyUsd` | an anniversary window: signed up on the 12th at 09:32, the window runs from the 12th 09:30 to the next 12th 09:30 UTC (the day clamped to the month's last day for the 29th to the 31st), see [Windows](#windows) |
| any other | not metered | |

Signup is the tenant namespace's `creationTimestamp`. The plan is the one the reaper already uses
(`llm.krateo.io/plan` annotation, then `tenant-plans`, then `tenant-onboarding` `default-llm-plan`, then
`trial`). An upgrade from trial to standard starts a fresh window at the upgrade instant: spend before the upgrade is not carried.
A trial never resumes by itself; it ends when the plan is upgraded.

A tenant on the plan `unmetered` is never metered or reaped, and the selfservice blueprint renders no daily LLM budget alert or unpriced-usage alert for it, even when the platform configures `llm-budget-daily-usd-*` limits for other plans. Every other plan without a limit is still refused at render time.

## Pipeline

1. **trial-reaper** (every pass) reads each tenant owner's spend from the usage ledger, showback
   (one `GET /v1/usage/sum` per tenant per pass, metric `llm_cost_usd`, source `gateway`, tenant = the owner),
   over the window, and writes `krateo-system/llm-credit-state`. It never touches a key Secret. The gateway's LLM cost reaches the ledger as
   source `gateway`, metric `llm_cost_usd`, unit USD, one record per owner and 5-minute window (written by observability).
2. **selfservice chart** reads that ConfigMap (`lookup`) when it renders `<cluster>-llm-client-key` and adds the
   suspension to the key's metadata JSON.
3. **The gateway** refuses a suspended key with HTTP 402. That side lives in the agentgateway-policies chart,
   not here.

## The contract with the gateway

Key metadata, next to `tenant` (the instance name) and `plan`:

| Field | Value |
|---|---|
| `owner` | The tenant user, from the label `krateo.io/tenant-user` of the composition's namespace (read with `lookup` at render time). **Absent** when the label is missing or empty, never an empty string. The ledger records cost under it. |
| `suspended` | `trial_exhausted` or `monthly_limit`. **Absent** when active, never an empty string. |
| `suspended_until` | RFC 3339 UTC. Present **only** with `monthly_limit` (the end of the window). |

The gateway answers `402` with `{"error":{"type":"insufficient_credits","code":"<reason>",...}}`. An unknown or
revoked key stays `401`.

## `krateo-system/llm-credit-state`

One key per tenant namespace, JSON: `plan`, `planSince`, `state` (`active|suspended`), `reason`
(`trial_exhausted|monthly_limit`, only when suspended), `since`, `windowStart`, `windowEnd` (null for a trial),
`suspendedUntil` (only `monthly_limit`), `owner`, `spentUsd`, `allowanceUsd` (the allowance actually used),
`allowanceSource` (`plan` or `override`), `checkedAt`.

The fields, the full `state` list, the consumer rule, the cadence and the compatibility promise are the public contract:
see [llm-credit-state-contract](./llm-credit-state-contract.md).

## Per-tenant allowance override (admin only)

An admin can give one customer a bigger or smaller allowance than the plan's, for example a goodwill top-up, a
reduced allowance, or a tiny one on a throwaway tenant to check that the gateway answers 402 without spending the real amount.
The platform-wide chart values stay untouched, so no other tenant is affected.

Source: the ConfigMap `krateo-system/tenant-credit-allowances`, one key per tenant, value a USD amount:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: tenant-credit-allowances
  namespace: krateo-system
data:
  tenant-zz-example: "0.05"
```

* **Key = the owner**, the namespace label `krateo.io/tenant-user`: the same identity the reaper reads the spend
  under and the chart renders as `owner` on the gateway key. It is not the namespace name (unlike `tenant-plans`).
  The override therefore applies to every namespace of that owner, as the spend does. A ConfigMap key may only hold
  letters, digits, `-`, `_` and `.`: an owner outside that alphabet cannot be keyed.
* **Value** = a non-negative decimal USD string (`"0.05"`, `"25"`, `"0"`). It **replaces** the plan's allowance for that
  owner. The window stays the plan's: the lifetime for a trial, the anniversary month for standard. `"0"` suspends at any spend.
  An override does not meter a plan that is not metered.
* **Admin only.** The reaper reads only this ConfigMap in krateo-system, which tenants cannot write. Nothing a tenant can edit
  (composition values, namespace annotations they own) is read.
* **Garbage fails closed.** An entry that is empty, negative, signed, not a plain decimal (`abc`, `1e3`, `nan`, `inf`,
  `1,5`) is ignored: the reaper logs `WARN tenant <owner>: ignoring its entry in tenant-credit-allowances ...` (it
  names the tenant, never the value) and the plan allowance applies. Garbage is never read as 0 (that would suspend a customer)
  nor as unlimited.
* **No ConfigMap** means no overrides, and is not an error. The reaper's Role already grants `get` on ConfigMaps in
  krateo-system (it reads `tenant-plans` the same way), so the feature needs no new RBAC.
* **Effect.** The next reaper pass writes the effective `allowanceUsd` and `allowanceSource: override` into `llm-credit-state`.
  The child `tenant-trial` ConfigMap copies `allowanceUsd` from the state, so the tenant sees the effective allowance.
  Deleting the entry puts the plan allowance back on the next pass; a tenant suspended only by a low override is restored then.
  A change reaches the key within one reaper interval plus one composition resync, as for any state change
  (see [How fast a change reaches the key](#how-fast-a-change-reaches-the-key)).

## Failure behaviour

* **Reaper, fail closed.** If the spend cannot be read, nobody is suspended and nobody is restored: the entry stays
  exactly as it was (a suspension is neither added nor lifted), the reaper logs `spend unknown`, counts
  `reaper_spend_read_errors_total{code}` and writes the Event `LLMCreditSpendUnavailable`. An error is never treated as
  zero spend. "Cannot be read" is: any answer other than 200 (`code` is the HTTP status: `401` no or unknown token,
  `403` not a listed reader or not for this metric, `409` mixed units, `400`, `5xx`), a unit other than USD (`code="unit"`),
  an unreadable body (`body`), showback unreachable (`network`), an unreadable or empty token file (`token`) or no URL
  (`config`). Other Events: `LLMCreditSuspended` and `LLMCreditRestored`.
* **Metric.** `reaper_spend_read_errors_total{code}` is a counter served on `:9102/metrics` of the reaper pod while
  `credits.enabled` (`credits.metricsPort`). It counts one error per tenant read and resets when the pod restarts.
* **Chart, fail open.** A missing ConfigMap, a missing entry, an unparsable entry or an unknown reason renders an
  active key. That is safe only because the reaper fails closed upstream.
* **Practice mode.** While the credit pass is in practice mode (`dryRun: true` with `blockOverLimit` unset, or `blockOverLimit: false`) the pass logs
  the decisions and blocks nobody. Switching blocking off RELEASES: the next pass takes back every suspension it set itself (state
  `suspended` with reason `trial_exhausted` or `monthly_limit`), writes the entry as `active`, sends `LLMCreditRestored`, and the SUMMARY line says how many
  were released and how many are still suspended for another reason (an entry with any other reason is left as it is). A release needs no spend
  figure from showback. While the whole reaper is in practice mode (`DRY_RUN` true) the pass writes nothing else: no figures, no notice, unless `blockOverLimit: false` is set explicitly (then the figures and notices go on, see below). Blocking and
  tearing down expired trials are two switches, see [Two switches](#two-switches-blocking-and-tearing-down).

## Two switches: blocking and tearing down

The reaper does two things that were once one switch (`dryRun`): it **blocks** a customer who spent the allowance (the credit pass above), and it
**tears down** a trial that has expired. The values `blockOverLimit` and `tearDownExpired` decide each of them; both are left out of the values by default, which means
"follow `dryRun`", so a values file written before the switches existed keeps its meaning on an upgrade:

| `dryRun` | `blockOverLimit` | `tearDownExpired` | blocking | tearing down |
|---|---|---|---|---|
| `true` (default) | unset | unset | practice mode | practice mode |
| `false` | unset | unset | live | live |
| `true` | `true` | unset | **live** | practice mode |
| `true` | unset | `true` | practice mode | live |
| `false` | `false` | unset | practice mode | live |
| `true` | `false` | unset | practice mode, **notices on** | practice mode |

The reaper's environment carries the answers: `DRY_CREDITS` and `DRY_TEARDOWN`, and `DRY_RUN`, which is `true` only when both are in practice mode.
`DRY_RUN` true is the master: a `kubectl exec ... env DRY_RUN=1 ...` pass is safe on a reaper with live switches.

* **Practice mode of blocking.** Nobody is blocked: no key gets `suspended` and the gateway keeps answering. While the whole reaper is in practice mode (`dryRun: true`, `blockOverLimit` left out) nothing is written
  and no notice is sent, except the release of earlier suspensions (above). **Setting `blockOverLimit: false` explicitly** turns the notices on without blocking
  anybody and without touching tearing down (the first step of a roll-out; the pod's `DRY_NOTICES` is then `false`); the entries are then kept current (always `active`)
  and the 80 % / 100 % notices are sent (the 100 % one says that access continues), as they are when `dryRun` is false. Each notice is sent once per window and mark, also when blocking is switched on or off in between. The pass still reads every customer's spend and ends with one log line that counts, without names, who is at or over the allowance now:
  `SUMMARY: 12 metered tenant(s) read, 3 at or over their allowance (monthly_limit 1, trial_exhausted 2), 5 at or over 80 %; blocking is OFF ...`.
  The same numbers are gauges on `:9102/metrics`: `reaper_credit_metered_tenants`, `reaper_credit_over_allowance_tenants{reason}`,
  `reaper_credit_at_80_percent_tenants` and `reaper_credit_blocking`. **Read them before turning blocking on**: at the first live pass every customer
  counted under "at or over their allowance" is suspended and gets 402 within about 8 minutes (the pass interval plus one composition resync).
  Without waiting for a pass: `kubectl -n krateo-system exec deploy/trial-reaper -- env ONESHOT=1 DRY_RUN=1 bash /scripts/trial-reaper.sh 2>&1 | grep SUMMARY`.
* **Practice mode of tearing down.** An expired trial is reported (`ns/<name>: EXPIRED ... DRY_RUN (would tear down)`) and nothing else happens: no key is
  revoked, nothing is written to `trial-ledger`, the namespace and the child platform stay, sign-in keeps working, the customer keeps using the platform.
  The expired trial stays a metered customer: it is still read, and still blocked if it is over the allowance. Turning tearing down on from practice mode
  is a start of ending tenants and needs `trial.acceptEndingAtHours` (trial-reaper README, "The trial rules").
* Turning blocking on never needs that consent: it ends nothing, it refuses LLM calls.

## Notices at 80 % and 100 %

When the notices are on (`blockOverLimit` set explicitly to `true` or `false`, or `dryRun` false; with `blockOverLimit` and `dryRun` left at their defaults the reaper is silent), the credit pass tells the customer twice per window:

* at **80 %** of the allowance: Event `LLMCreditNotice80`, "ns/<namespace> spent X of Y USD (<plan> plan): 80 % of the allowance is used";
* at **100 %**, the same pass that suspends: Event `LLMCreditNotice100`, "... the allowance is used up, LLM access is suspended (<reason>)"; with blocking off the text is "... the allowance is used up (blocking is off, access continues)". An entry that is suspended for a reason the reaper did not write is left as it is and gets no notice.

**Once per window, also across a restart.** The instant of each notice is stored in the customer's entry in `llm-credit-state` (`notice80At`,
`notice100At`); a window that has the field never sends that mark again. The state is written after the Events; an Event that cannot be written leaves no
record, so the next pass tries again, and each Event has a fixed name per mark and window, so a repeat after a crash between the two updates the same
Event. A pass that finds the spend already past 100 % sends the 100 % notice only. A **new window** (a trial is one window for its life; a standard
tenant's window ends at its signup anniversary; an upgrade starts a new one) starts without the fields, so both marks can be sent again. A customer
who was suspended before this version has no mark and gets one 100 % notice at the first pass.

**Where the customer sees it.** (1) The alert `llm-credit-notice-<instanceName>` in the customer's own namespace, rendered by the selfservice chart when the
platform key `llm-credit-notices` is `"true"` ([configuration](./configuration.md)): aggregated-value, **an alert only, it opens no incident**; it stays
fired for up to a day after a notice (the longest interval alerts support). (2) The field `notice` of the ConfigMap `tenant-credit`, which reaches the
child portal ([trial-lifecycle](./trial-lifecycle.md), "Credit state in the child"): `"80"`, `"100"` or `""`, for a banner.

**The daily alert stays.** `llm-budget-<instanceName>` fires at a platform-set daily amount, measured in the gateway's log; it is about the pace of a
day. The notice is about the allowance that blocks, measured in the ledger the block reads. A customer reads two different statements, not the same
one twice. Where the platform sets no `llm-budget-daily-usd-*` key there is no daily alert and the notice is the only one.

## How fast a change reaches the key

The composition's controller re-renders the chart on every resync, `COMPOSITION_CONTROLLER_RESYNC_INTERVAL`,
3 minutes by default, and on that pass helm's 3-way merge patches the key Secret (the render runs server-side, so
`lookup` sees the live ConfigMap). A change to `llm-credit-state` does not trigger it: expect up to one reaper
interval (default 5 minutes) plus one resync (default 3 minutes) before the gateway sees a change.

## Spend source: the usage ledger

The gateway log (`otel_logs`) keeps 7 days, which cannot answer a lifetime or a monthly cap, so spend is read from
showback (**>= 0.4.0**), which keeps usage. Per tenant, per pass, ONE call:

```
GET <credits.showback.url>/v1/usage/sum?tenant=<owner>&metric=llm_cost_usd&source=gateway&from=<RFC 3339>&to=<RFC 3339>
Authorization: Bearer <projected ServiceAccount token, audience showback>
```

showback sums the raw ledger: a record counts when its window start lies in `[from, to)`, duplicates are removed
(FINAL), rows with no price are counted, the range is at most 400 days, and a mix of units is a 409. The reaper uses the
`quantity` of the answer, whose `unit` must be USD (compared ignoring case: showback documents `usd`). A range with no records at all
answers `records: 0`, `quantity: 0` and an empty unit: that is a verified zero, not a unit error. The owner is the namespace label `krateo.io/tenant-user`, the
same one the chart renders as `owner` on the key; a tenant namespace without it is skipped with a log line, not metered.

### Authentication: the `auth.readers` entry

showback validates the bearer with a TokenReview and only serves a caller listed in its `auth.readers`. The reaper
mounts a projected ServiceAccount token with audience `showback` (`serviceAccountToken`, 1 hour, refreshed by the kubelet)
and reads it again on every call. The platform must add this entry to showback's values **before** enabling credits:

```yaml
auth:
  readers:
    - user: system:serviceaccount:krateo-system:trial-reaper
      metrics: [llm_cost_usd]
```

The ServiceAccount is `trial-reaper` in the namespace the chart is installed in (`krateo-system` in the install
command of [trial-lifecycle](trial-lifecycle.md); use the actual release namespace otherwise). Without the entry every
read is 403, nothing is suspended and `reaper_spend_read_errors_total{code="403"}` climbs.

### Windows

The ledger holds one record per 5-minute window and showback counts a window by its START. Every boundary the reaper
sends is therefore aligned to a 5-minute ledger boundary, and only whole windows are read (a UTC time of day, never a date):

| Boundary | Rule | Why |
|---|---|---|
| trial `from` | the signup instant (namespace `creationTimestamp`), **floored** to 5 minutes: signup at 09:32 reads from 09:30 | the partial window that contains the signup is counted. That cannot overcount: the tenant's key does not exist before the signup, so nothing was spent in that window before it |
| standard window start and end | the signup instant's day of month and time of day, each boundary **floored** to 5 minutes; the day is clamped to the month's last day and always computed from the original day (signed up on Jan 31: Jan 31, Feb 28 (29), Mar 31, never drifting to the 28th) | the end of one window and the start of the next are the same computed instant, so no ledger window falls between two windows or into both |
| upgrade to standard | the upgrade instant **ceiled** to the next 5 minutes: an upgrade at 09:32 starts the window at 09:35; the window still ends at the next signup anniversary, which stays anchored on signup | ceiled, not floored, so no ledger window counts toward both plans. The partial window between the upgrade and the boundary counts toward neither: it favours the customer by at most 5 minutes |
| `to` | `now` **floored** to 5 minutes | the window still filling is not read yet |

When `from >= to` (an upgrade within the last minutes) the spend is zero and no call is made.

### Limits

- **Spend is per owner.** A user with two namespaces has the same spend counted for both entries.
- **Lag.** The ledger trails the gateway by the observability pipeline, and the current 5-minute window is not read until it
  closes, so the state trails real spend by that plus the reaper interval. A tenant can overspend by what it spends in that time.
- **400 days.** A window longer than showback's 400-day limit is answered with an error, so it is never silently
  truncated: a trial lives far shorter than that, and a standard window is one month.
- **Spend before the ledger existed is not counted.** A tenant that spent before observability began writing
  `gateway` records starts from zero.
- **Unpriced usage is counted.** The raw read does not need a price period, unlike the daily rollups: no price
  configuration is required for the cap to work.

## What the tenant sees

The state is in krateo-system, which tenants cannot read. The selfservice chart therefore copies the tenant's view
into the child ConfigMap `krateo-system/tenant-trial` (the one the trial countdown uses), for standard tenants too:

| Key | Present |
|---|---|
| `plan` | always |
| `expiresAt` | only for a trial with an expiry (the card's countdown keys on it) |
| `creditState` | `active` or `suspended` |
| `creditAllowanceUsd` | with a state |
| `creditWindowEnd` | standard only (RFC 3339 UTC) |
| `creditReason` | only while suspended: `trial_exhausted` or `monthly_limit` |
| `creditSuspendedUntil` | only with `monthly_limit` |

The amount spent is deliberately not copied: it changes on every reaper pass and these values live in the Vcluster
spec, so it would re-apply the child's manifests every pass. A tenant with no entry in the state gets no
ConfigMap unless it is a trial with an expiry. The ConfigMap is display-only.

**Replacement route.** Pushing this view through the vcluster config re-rolls the child's control plane on every credit change. The state
now also travels as data: the `trial-reaper` chart keeps `tenant-credit` in each tenant's host namespace and vcluster copies it to the child
ConfigMap `krateo-system/tenant-credit` (keys `metered`, `state`, `reason`, `allowanceUsd`, `windowEnd`, `suspendedUntil`). See
[trial-lifecycle](./trial-lifecycle.md), "Credit state in the child". The portal reads that object instead of the `credit*` keys above.

The dashboard card is in the portal repository (krateo-platformops/portal): `helm/dashboard-page/templates/restaction.tenant-trial.yaml`
(its jq filter currently returns only `expiresAt`, `warnFrom` and `plan`) and `helm/dashboard-page/templates/list.dashboard-trial.yaml`
(the card). To show a 402 it must also read these keys and render a card for `creditState == "suspended"`
("Your LLM credit is used up" for `trial_exhausted`, "Monthly LLM credit used up, resumes {until}" for `monthly_limit`).
