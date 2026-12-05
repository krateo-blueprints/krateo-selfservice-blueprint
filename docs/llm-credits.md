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
| `standard` | `standardMonthlyUsd` | an anniversary window: signed up on the 12th, the window runs from the 12th to the 12th (clamped to the month's last day for the 29th to the 31st), in UTC |
| any other | not metered | |

Signup is the tenant namespace's `creationTimestamp`. The plan is the one the reaper already uses
(`llm.krateo.io/plan` annotation, then `tenant-plans`, then `tenant-onboarding` `default-llm-plan`, then
`trial`). An upgrade from trial to standard starts a fresh window: spend before the upgrade is not carried.
A trial never resumes by itself; it ends when the plan is upgraded.

## Pipeline

1. **trial-reaper** (every pass) reads each tenant's spend from the gateway access log in ClickHouse
   (`otel_logs`, `ScopeName = 'agentgateway.access'`, `LogAttributes['tenant']` = the key's `metadata.tenant`
   = the `SelfserviceKrateo` `spec.instanceName`, `cost_usd`), `readonly=2`, over the window only. A namespace
   with several instances is summed. It writes `krateo-system/llm-credit-state`. It never touches a key Secret.
2. **selfservice chart** reads that ConfigMap (`lookup`) when it renders `<cluster>-llm-client-key` and adds the
   suspension to the key's metadata JSON.
3. **The gateway** refuses a suspended key with HTTP 402. That side lives in the agentgateway-policies chart,
   not here.

## The contract with the gateway

Key metadata, next to `tenant` and `plan`:

| Field | Value |
|---|---|
| `suspended` | `trial_exhausted` or `monthly_limit`. **Absent** when active, never an empty string. |
| `suspended_until` | RFC 3339 UTC. Present **only** with `monthly_limit` (the end of the window). |

The gateway answers `402` with `{"error":{"type":"insufficient_credits","code":"<reason>",...}}`. An unknown or
revoked key stays `401`.

## `krateo-system/llm-credit-state`

One key per tenant namespace, JSON: `plan`, `planSince`, `state` (`active|suspended`), `reason`
(`trial_exhausted|monthly_limit`, only when suspended), `since`, `windowStart`, `windowEnd` (null for a trial),
`suspendedUntil` (only `monthly_limit`), `spentUsd`, `allowanceUsd`, `tenants[]`, `checkedAt`.

## Failure behaviour

* **Reaper, fail closed.** If ClickHouse cannot be read, nobody is suspended and nobody is restored: the entries
  stay as they are, the reaper logs `spend unknown` and writes the Event `LLMCreditSpendUnavailable`.
  Other Events: `LLMCreditSuspended`, `LLMCreditRestored`, `LLMCreditUnpricedUsage` (gateway rows with no `cost_usd`
  are not counted, so a gateway that stops logging cost is visible rather than reading as zero spend).
* **Chart, fail open.** A missing ConfigMap, a missing entry, an unparsable entry or an unknown reason renders an
  active key. That is safe only because the reaper fails closed upstream.
* `dryRun` is honoured: the pass logs the decisions and writes nothing.

## How fast a change reaches the key

The composition's controller re-renders the chart on every resync, `COMPOSITION_CONTROLLER_RESYNC_INTERVAL`,
3 minutes by default, and on that pass helm's 3-way merge patches the key Secret (the render runs server-side, so
`lookup` sees the live ConfigMap). A change to `llm-credit-state` does not trigger it: expect up to one reaper
interval (default 5 minutes) plus one resync (default 3 minutes) before the gateway sees a change.

## ClickHouse access

`credits.clickhouse.credentialsSecret.name` names a Secret in the release namespace with keys `username` and
`password` for a user with `SELECT` on `default.otel_logs` only (default name
`clickhouse-credit-enforcer-credentials`; the observability chart must create it). The Secret reference is
optional, so a missing Secret keeps the reaper's teardown running and the credit pass fails closed.

## What the portal needs to show

The state is parent-side in a namespace tenants cannot read. To explain a 402 the child's `tenant-trial`
ConfigMap (seeded by the selfservice chart, today only for trials with an expiry) would also carry
`creditState`, `creditReason`, `creditSpentUsd`, `creditAllowanceUsd`, `creditSuspendedUntil`, taken from the same
entry, and be seeded for standard tenants too; the dashboard card would render them like the trial countdown.
