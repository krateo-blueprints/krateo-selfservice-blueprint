---
type: Runbook
title: Alerts and maintenance windows
description: Every Alert the charts render, its interval and spec.maintenancePolicy, and the alert-provider-crds version the field needs.
tags: [alerts, maintenance, alert-provider]
timestamp: 2026-12-20T00:00:00Z
---

# Alerts and maintenance windows

alert-provider consults the declared `MaintenanceWindow`s before it opens an incident for a firing Alert. By default (`spec.maintenancePolicy` unset, which means `Suppress`) a firing that a window explains opens no incident, until the window's end plus its settle time plus the Alert's own `interval`. With an Alert whose `interval` is a day, a platform that is scaled to zero every night therefore never opens an incident for it. `spec.maintenancePolicy: Ignore` makes the Alert ignore windows.

**Requirement.** The field is in the Alert CRD of the alert-provider CRD chart `alert-provider-crds` **0.2.98 or later** (0.2.96 and earlier do not declare it; there is no 0.2.97). Allowed values: `Suppress`, `Ignore`; not defaulted, so an Alert that sets none behaves as `Suppress`. The charts here render the field only where the cluster's Alert CRD declares it in a served version (`selfservice-krateo.alertDeclaresMaintenancePolicy`), so an older CRD never prunes it.

## The Alerts these charts render

| Alert | Chart | Interval | `maintenancePolicy` | Can a platform scale-down cause the condition? |
|---|---|---|---|---|
| `llm-budget-<instance>` | selfservice-krateo | 1d | `Ignore` | No: a spending limit is about money, and no calls go through a platform that is down. |
| `llm-unpriced-<instance>` | selfservice-krateo | 1d | `Ignore` | No: unpriced gateway rows cannot come from the platform being down, since no calls go through either. |
| `<child>-etcd-snapshot` | selfservice-krateo | 1h | unset (`Suppress`) | Yes: the hourly snapshot job does not run while the platform is scaled down, so "no good snapshot" is expected during a window. |
| `backup-copy-<job>-missing` | backup-copy | 1h | unset (`Suppress`) | Yes: an absence alert; the copy job does not run while the platform is down. |
| `backup-copy-<job>-failed` | backup-copy | 1h | unset (`Suppress`) | Yes: a copy that is running when its source or destination is scaled down fails, so a failed line can come from the scale-down. |

The platform charts `trial-reaper`, `announcements`, `restore-check` and the others in this repository render no Alert. Intervals are unchanged.
