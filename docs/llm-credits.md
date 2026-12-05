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
| `trial` | `trialUsd` | the tenant's whole life, from signup |
| `standard` | `standardMonthlyUsd` | an anniversary window: signed up on the 12th, the window runs from the 12th to the 12th (clamped to the month's last day for the 29th to the 31st), in whole UTC days |
| any other | not metered | |

Signup is the tenant namespace's `creationTimestamp`. The plan is the one the reaper already uses
(`llm.krateo.io/plan` annotation, then `tenant-plans`, then `tenant-onboarding` `default-llm-plan`, then
`trial`). An upgrade from trial to standard starts a fresh window: spend before the upgrade is not carried.
A trial never resumes by itself; it ends when the plan is upgraded.

## Pipeline

1. **trial-reaper** (every pass) reads each tenant owner's spend from the usage ledger, showback
   (`GET /v1/showback`, metric `llm_cost_usd`, tenant = the owner), over the window, and writes
   `krateo-system/llm-credit-state`. It never touches a key Secret. The gateway's LLM cost reaches the ledger as
   source `gateway`, metric `llm_cost_usd`, one record per owner and 5-minute window (written by observability).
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
`suspendedUntil` (only `monthly_limit`), `owner`, `spentUsd`, `allowanceUsd`, `checkedAt`.

## Failure behaviour

* **Reaper, fail closed.** If showback cannot be read (unreachable, any non-200 answer, an unreadable body), nobody is suspended and nobody is restored: the entries
  stay as they are, the reaper logs `spend unknown` and writes the Event `LLMCreditSpendUnavailable`.
  Other Events: `LLMCreditSuspended` and `LLMCreditRestored`.
* **Chart, fail open.** A missing ConfigMap, a missing entry, an unparsable entry or an unknown reason renders an
  active key. That is safe only because the reaper fails closed upstream.
* `dryRun` is honoured: the pass logs the decisions and writes nothing.

## How fast a change reaches the key

The composition's controller re-renders the chart on every resync, `COMPOSITION_CONTROLLER_RESYNC_INTERVAL`,
3 minutes by default, and on that pass helm's 3-way merge patches the key Secret (the render runs server-side, so
`lookup` sees the live ConfigMap). A change to `llm-credit-state` does not trigger it: expect up to one reaper
interval (default 5 minutes) plus one resync (default 3 minutes) before the gateway sees a change.

## Spend source: the usage ledger, and its limits

The gateway log (`otel_logs`) keeps 7 days, which cannot answer a lifetime or a monthly cap, so spend is read from
showback, which keeps usage. The reaper asks `GET <credits.showback.url>/v1/showback?tenant=<owner>&metric=llm_cost_usd&granularity=daily&from=<first day>&to=<tomorrow>`
and sums `quantity` (USD as the gateway measured it). The owner is the namespace label `krateo.io/tenant-user`, the
same one the chart renders as `owner` on the key; a tenant namespace without it is skipped with a log line, not metered.
There is no credential: `credits.showback` is a URL, a metric name and a timeout.

- **Spend is per owner.** A user with two namespaces has the same spend counted for both entries.
- **Whole UTC days.** The rollups are daily, so every window is whole days from the first day up to today:
  a standard window starts at 00:00 UTC on the signup day of the month, and an upgrade starts the fresh window the
  day after the upgrade day (that day mixes trial spend). Spend of the current day is included as it reaches the ledger.
- **Lag.** The daily rollups refresh every 5 minutes, after the gateway's records are written, so the state trails
  real spend by that plus the reaper interval. A tenant can overspend by what it spends in that time.
- **Spend before the ledger existed is not counted.** A tenant that spent before observability began writing
  `gateway` records starts from zero.
- **The metric must be priced.** showback leaves usage with no covering price period out of every rollup, so
  `llm_cost_usd` needs a price period (unit price 1, currency USD) for the blueprint the gateway records use. Without it
  the ledger reads as zero spend and nobody is ever suspended.
- **Known follow-up: showback's read API is unauthenticated today.** Whoever can reach the Service can read any
  tenant's spend. The reaper sends no credentials; when showback authenticates reads, add them here.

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

The dashboard card is in the portal repository (krateo-platformops/portal): `helm/dashboard-page/templates/restaction.tenant-trial.yaml`
(its jq filter currently returns only `expiresAt`, `warnFrom` and `plan`) and `helm/dashboard-page/templates/list.dashboard-trial.yaml`
(the card). To show a 402 it must also read these keys and render a card for `creditState == "suspended"`
("Your LLM credit is used up" for `trial_exhausted`, "Monthly LLM credit used up, resumes {until}" for `monthly_limit`).
