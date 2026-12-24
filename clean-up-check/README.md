# clean-up-check

Reports clean-up policies that haven't run on their schedule. Kyverno 1.19.2 may stop sweeping after a failed sweep.

A CronJob reads the Kyverno `DeletingPolicy` and `NamespacedDeletingPolicy` objects, prints one JSON line per policy and one line per
run, and two Alerts read those lines. A platform singleton, off by default. Read-only: the check writes nothing to the cluster.

## What it does

Every `everyMinutes` minutes (15) the CronJob runs `files/check.sh`:

1. It reads the API server's discovery documents for `policies.kyverno.io`. A cluster where neither kind is served gets one run line,
   `kinds_not_served`: no clean-up policies is an answer, not an error.
2. It lists the two kinds in every namespace and judges each policy with `files/evaluate.jq`: has it run within `overdueAfterRuns`
   (3) runs of its own `spec.schedule`? The time of its last run is `status.lastExecutionTime`; a policy that has never run counts
   from its `creationTimestamp`.
3. It prints one line per policy, then exactly one run line, also when it fails or is interrupted.

### The lines

One line per policy, fixed event name:

```json
{"event":"krateo.cleanup.policy","kind":"NamespacedDeletingPolicy","namespace":"zd","name":"req","result":"overdue","overdue_seconds":120,"schedule":"* * * * *","last_run":"2026-12-24T08:00:00Z"}
```

| `result` | Meaning | Bad |
|---|---|---|
| `ok` | it ran within the limit, or it is younger than the limit and has not been due yet | no |
| `overdue` | it has run before, and the last run is older than `overdueAfterRuns` schedule periods | yes |
| `never_ran` | it has never run, and it is older than `overdueAfterRuns` schedule periods | yes |
| `not_permitted` | the clean-up controller may not `list` or not `delete` something the policy matches (see below). `detail` names what. It wins over `overdue` and `never_ran`; `overdue_seconds` still carries the schedule's own lateness | yes |
| `suspended` | `spec.suspend` is true: it is expected not to run (Kyverno 1.19.2 has no such field; the check honours it if a later one does) | no |
| `unknown` | its schedule is a shape this check does not judge (`detail: schedule_not_judged`: names, lists, ranges, `@` macros), a time cannot be read (`time_unreadable`), a review of the rights could not be had (`access_not_read`) or its namespaces cannot be named (`namespaces_not_named`). Never read as `ok` | yes |

`overdue_seconds` is a number: how long past the limit (0 when it is not overdue).

One run line per run:

```json
{"event":"krateo.cleanup.run","result":"success","read":4,"bad":1}
```

| `result` | Meaning |
|---|---|
| `success` | at least one of the two kinds is served, and every policy of it was judged: `read` is the number of policies listed and of policy lines written, `bad` the number of bad ones |
| `kinds_not_served` | neither kind is served |
| `unknown` | something could not be read (`detail`: `api_discovery`, `list_<kind>`, `list_unreadable`, `list_paged`, `evaluate`, `line_count`, `interrupted`). No policy line is written, `read` is 0, and the Job fails. A refused read is never an empty list |

The exit status is 0 whenever the check worked, also when a policy is overdue: the Alerts read the lines. It is not 0 only when the
check itself did not work.

Each `kubectl` call is bounded from outside with `timeout` (`kubectlTimeoutSeconds`), and the Job by `activeDeadlineSeconds`. The script
never passes `--request-timeout` to `kubectl`: with it, `kubectl` ignores the in-cluster configuration.

### The rights of the clean-up controller

The check also asks whether the clean-up controller may list and delete what each policy matches; if not, the result is `not_permitted`.
For every policy that is not suspended it asks, with a `SubjectAccessReview` for the controller's service account (`cleanupController.serviceAccount` and `.namespace`), whether it
may `list` **and** `delete`, for every `(group, resource)` of `spec.matchConstraints.resourceRules` and in every namespace the policy
reaches:

- a `NamespacedDeletingPolicy` reaches its own namespace;
- a `DeletingPolicy` reaches the namespaces its `spec.matchConstraints.namespaceSelector` names (the label `kubernetes.io/metadata.name`,
  as `matchLabels` or an `In` expression), or the whole cluster when it has no selector. A selector that names no namespace that way
  cannot be asked about: the policy is `unknown`, never `ok`. A cluster-wide question is therefore asked only where the policy is
  cluster-wide, so a controller that has its rights inside one namespace raises no false alarm for a policy of that namespace.

Distinct questions are asked once. An answer that cannot be had (the review is refused or fails) makes an otherwise healthy policy
`unknown`. The only right this adds is `create` on `subjectaccessreviews`.

## The Alerts

Both read the lines of the pods named `krateo-clean-up-check` (a fixed service name, set with the pod annotation
`resource.opentelemetry.io/service.name`) in the namespace of the release.

| Alert | Fires when | Interval | `maintenancePolicy` |
|---|---|---|---|
| `clean-up-policy-overdue` | a policy line has a result other than `ok` and `suspended` (`overdue`, `never_ran`, `not_permitted`, `unknown`), or a run line says `unknown` | 1h | `Ignore` |
| `clean-up-check-silent` | no run line with `success` or `kinds_not_served` in the last `alerts.silentAfterRuns` (3) runs: the CronJob is suspended, deleted, failing, or its lines do not reach the store | 15m | default |

The first one's runbook has the query that names the policy, since when it did not run and what to do: restart the Kyverno clean-up
controller and look for `Failed to process request` in its log, or change the spec of the policy.
The second one's `where` counts the matching lines inside a subquery and compares the count with 0, so a window with no such line
makes the condition false for every row and the Alert counts 0 and fires (a plain "below 1" on the lines themselves never fires on
missing rows).

## Values

| Value | Default | Meaning |
|---|---|---|
| `enabled` | `false` | the CronJob, its ServiceAccount, rights and script. Switch it on only where Kyverno's clean-up policies are installed |
| `alerts.enabled` | `false` | the two Alerts. Needs the Alert kind (`alerts.observability.krateo.io`) and `enabled: true` (refused otherwise) |
| `everyMinutes` | `15` | minutes between runs (1 to 59) |
| `overdueAfterRuns` | `3` | runs of a policy's own schedule it may miss |
| `cleanupController.serviceAccount`, `.namespace` | `kyverno-cleanup-controller`, `kyverno` | whose rights the check asks about (both required) |
| `activeDeadlineSeconds`, `kubectlTimeoutSeconds` | `300`, `60` | limits of the Job and of one `kubectl` call |
| `alerts.namespace` | `krateo-system` | where the Alerts live (the namespace the alert provider reads) |
| `alerts.silentAfterRuns` | `3` | the second Alert's look-back, in runs |
| `networkPolicy.enabled` | `false` | egress to DNS and the API server only; `networkPolicy.apiServerCidrs` narrows it to those addresses, empty allows the API server port (`apiServerPort`, 443) to any address |
| `image` | `alpine/k8s` pinned by digest | kubectl, jq and a shell |

The chart renders with the Kyverno kinds or the Alert kind missing, because nothing is rendered until you switch it on: switch the
CronJob on where Kyverno is, the Alerts on where the Alert kind is. With nothing switched on it renders no object.

## Rights

A `ClusterRole` with `get` and `list` on `deletingpolicies` and `namespaceddeletingpolicies` (`policies.kyverno.io`), `create` on
`subjectaccessreviews` (it only asks a question), and `get` on the discovery documents. Nothing else: no Secret, no write. Switch `rbac.create` off to bind your own role.

## Tests

- `helm unittest clean-up-check`: renders, rights, CronJob, Alerts, the refusals.
- `bash clean-up-check/tests/script.sh`: the script with a fake `kubectl`, the truth table of the check (empty and never run, old, fresh,
  daily and five-minute schedules, odd schedules, suspended, read refused, kinds not served, garbage, paged, a hanging call, a
  planted mix).
- `bash clean-up-check/hack/kind-live.sh`: kind with real Kyverno 1.19.2. A policy that can list but not delete (planted) stops running,
  and the check names it; a healthy policy is `ok`; with the check's own right removed the run says `unknown` and its Job fails.
  `hack/crds/` holds the Alert CRD the Alerts are validated against (vendored for this test only; the chart does not ship it).
