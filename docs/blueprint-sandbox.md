---
type: Decision
title: Blueprint sandbox, first layer (a request, a confined run, and a result only the platform can write)
description: How a sandbox test of a blueprint is started, isolated and recorded with Kyverno policies alone: the request ConfigMap, the stamped run namespace, the runner Job, the write-back of last-test and tested-digest, teardown. The runner is a stub in this layer.
tags: [sandbox, test, admission, kyverno, platform, guard, rbac]
timestamp: 2026-12-05T00:00:00Z
---

# Blueprint sandbox, first layer

A blueprint is tested in a sandbox before a second admin can approve it (see
[blueprint-rollout](./blueprint-rollout.md): rule 18 of the record guard needs `last-test` `Passed` and
`tested-digest` equal to the approved digest). This chart, `blueprint-sandbox`, is the **first layer** of that
test: the lifecycle of one run, in Kyverno policies and ConfigMaps only. There is no controller.

**What is a stub.** The runner Job only sleeps, sets a reason on itself and exits, and the verdict is a ConfigMap
holding `pass` or `fail`. The real runner (install the chart at its digest into the run namespace, telemetry, the
verdict from the platform's data) replaces both. Everything around them, the request, the stamps, the confinement,
the write-back, the teardown, is the real thing and is proven on a live cluster. See [What is a stub](#what-is-a-stub).

The chart is a **platform singleton**, installed once on the parent, after `blueprint-rollout`, in the namespace of
the Kyverno install. It is published as `oci://ghcr.io/krateo-blueprints/charts/blueprint-sandbox` (a private package).

## The flow

```text
 approver (portal, own identity)
   | create ConfigMap krateo-sandbox/run-<blueprint>      data: blueprint: <blueprint>
   v
 krateo-sandbox-request-stamp   (MutatingPolicy)   stamps requested-by, chart digest/version/url from the record, the TTL label
 krateo-sandbox-request         (ValidatingPolicy) approver? shape? record validated? stamps genuine? room for one more run?
   v
 krateo-sandbox-run             (GeneratingPolicy, as Kyverno's background controller)
   |-- Namespace bp-sbx-<runId>   stamps, Pod Security, TTL
   |   |-- ResourceQuota, LimitRange, NetworkPolicy default-deny, RoleBinding -> ClusterRole krateo-sandbox-runner
   `-- Job krateo-sandbox/sandbox-runner-<runId>        (the stub runner)
   v   the Job ends (Complete or Failed)
 krateo-sandbox-writeback       (MutatingPolicy, mutateExisting, as Kyverno's background controller)
   `-- one patch: krateo-system/blueprint-rollout   <blueprint>.last-test and <blueprint>.tested-digest
   v
 krateo-sandbox-teardown        (DeletingPolicy)  deletes the request once ITS result is written
   `-- synchronization deletes the run namespace and the Job;  krateo-sandbox-teardown-pods deletes the pods
```

`runId` is `r` plus the first 12 hex digits of the request ConfigMap's `metadata.uid`: assigned by the API server, so
the requester cannot choose it, and unique per run even for the same blueprint.

## Install

Install it after `blueprint-rollout`, with the same `approverGroups`, `recordNamespace`, `recordPrefix` and
`config.*`, and the same Kyverno background controller account. The chart renders no tenant-facing RBAC and no
`ClusterRoleBinding`.

| value | default | what it is |
|---|---|---|
| `sandboxNamespace` | `krateo-sandbox` | where requests, runner Jobs and the runner service account live; kept on uninstall |
| `runNamespacePrefix` | `bp-sbx-` | run namespaces are `<prefix><runId>`; every namespace with this prefix is protected |
| `config.namespace`, `config.name` | `krateo-system`, `blueprint-rollout` | the rollout ConfigMap the result is written to |
| `recordPrefix`, `recordNamespace` | `blueprint-record-`, `krateo-blueprint-records` | the records read |
| `approverGroups` | `["admins"]` | who may start a run |
| `tenantUsername` | `sandbox-test` | the `krateo.io/tenant-username` of every run namespace |
| `backgroundController.*`, `cleanupController.*` | `kyverno` / `kyverno-background-controller`, `kyverno-cleanup-controller` | Kyverno's service accounts; the background controller alone stamps and writes the result |
| `rbac.aggregateToKyverno` | `true` | render the grants below as ClusterRoles Kyverno aggregates into its own |
| `maxRuns` | `5` | most run namespaces at once (soft: a race can let a few more through) |
| `activeDeadlineSeconds`, `ttl` | `2700`, `2h` | the Job's hard deadline, and the Kyverno TTL of the request and the run namespace; `ttl` must be longer |
| `teardownSchedule` | `*/1 * * * *` | how often the teardown policies look (Kyverno's cleanup controller, cron) |
| `podSecurity.enforce`, `.warn` | `baseline`, `restricted` | Pod Security labels of every run namespace |
| `quota.hard`, `limitRange.*` | pods 20, 4 CPU, 8Gi, no load balancers or node ports, ... | the run's budget |
| `runner.*`, `stubVerdict` | a curl image, 5 s; `pass` | the stub (see below) |
| `runnerRules` | namespaced kinds, no `escalate`, no `bind`, no `networkpolicies` | the rules of ClusterRole `krateo-sandbox-runner` |

### What Kyverno must be allowed to do (RBAC)

`rbac.aggregateToKyverno` renders two ClusterRoles carrying Kyverno's aggregation labels, so no service account name
is bound and nothing is added to the Kyverno values. Turn it off only when the Kyverno install values carry the same
grants.

* **Background controller** (`rbac.kyverno.io/aggregate-to-background-controller`): create, update, patch and delete
  Namespaces and Jobs; get, list and watch the RoleBindings, NetworkPolicies, ResourceQuotas and LimitRanges it
  generates; and `bind` on ClusterRole `krateo-sandbox-runner`, by name. `bind` is what lets it create the runner's
  RoleBinding without holding what the role grants, and it is granted to this controller only. Kyverno's own default
  already lets it create, update, patch and delete RoleBindings, NetworkPolicies, ResourceQuotas, LimitRanges and
  ConfigMaps (the rollout ConfigMap included) and read Namespaces and ConfigMaps.
* **Cleanup controller** (`rbac.kyverno.io/aggregate-to-cleanup-controller`): get, list, watch and delete Namespaces,
  ConfigMaps and Pods. The TTL label and both teardown policies run as this account; without the grant they fail
  silently (the log says `forbidden`).
* **Admission controller**: reads the record ConfigMap and lists Namespaces. Kyverno's default role already allows it.

## RBAC for the person who starts a run (the portal)

The portal creates the request under the admin's own identity, so the chart grants it, in the sandbox namespace only:

| who | grant | where |
|---|---|---|
| each group in `approverGroups` | Role `krateo-sandbox-requester`: `create`, `get`, `list`, `watch` on `configmaps`; `get`, `list`, `watch` on `jobs` (batch) | `krateo-sandbox`, by a RoleBinding |

* **No ClusterRole, no ClusterRoleBinding.** Tenants are in no approver group and hold nothing in `krateo-sandbox`.
* **`create`, `get`, `list`, `watch` on ConfigMaps** start a run and show a running test. **`get`, `list`, `watch` on
  Jobs** show its progress (the Job is `sandbox-runner-<runId>`, labelled `krateo.io/sandbox-blueprint=<blueprint>`).
* **No `delete`, no `update`.** The design has no cancel: a request is removed by the platform when its result is
  written, or by its TTL. A cancel would need `delete` on ConfigMaps (Kubernetes cannot restrict it by name) and a
  decision on what a half-run leaves behind; it is not part of this layer.
* **409 AlreadyExists is the signal "a test of this blueprint is already running"**: the request is named
  `run-<blueprint>`, the API server allows one object of a name, so a second request cannot exist while the first
  does. The slot is free again once the first run's result is written and the teardown has run.
* Kubernetes cannot restrict `create` by name, so an approver can also create other ConfigMaps in `krateo-sandbox`.
  Only names `run-*` are policed, and nothing reads another name; the platform's own ConfigMaps there
  (`sandbox-runner-stub`, `sandbox-stub-verdict`) cannot be replaced, because replacing needs `update`.

## The request: refusals

Everything but `blueprint` is derived from the record by policy, never supplied by the requester. A refusal carries
exactly one message (a contract with the portal, shown unchanged; Kyverno prefixes them with
`Policy krateo-sandbox-request failed:`). `<blueprint>` is substituted.

```text
blueprint-sandbox: a test request cannot be changed.
blueprint-sandbox: only rollout approvers can start a sandbox test.
blueprint-sandbox: a test request carries the data key blueprint and nothing else.
blueprint-sandbox: a test request is named run-<blueprint>, and <blueprint> is a valid blueprint name.
blueprint-sandbox: <blueprint>: no blueprint record exists; register the blueprint first.
blueprint-sandbox: <blueprint>: the record's current version is not validated; validate it before testing.
blueprint-sandbox: the labels and annotations of a test request are set by the platform.
blueprint-sandbox: too many sandbox tests are running (<maxRuns>); try again when one has finished.
```

They are listed in the order one is reported when several apply. The first is for UPDATE (only Kyverno's background
controller may change a request); the rest are for CREATE:

1. the requester is in `approverGroups`;
2. `data` holds the key `blueprint` and nothing else;
3. the name is `run-<blueprint>` and `<blueprint>` is a DNS-1123 name of at most 50 characters;
4. the record `<recordNamespace>/<recordPrefix><blueprint>` exists;
5. the record's current version is validated (`validated.digest` = `chart.digest` and `validated.version` =
   `chart.version`);
6. the labels and annotations are exactly the platform's stamps; anything else under `krateo.io/` or
   `cleanup.kyverno.io/`, or a stamp with another value, is refused;
7. fewer than `maxRuns` namespaces carry the run prefix.

The stamp policy runs first and **overwrites** the stamps, so a requester who supplies
`krateo.io/requested-by` or `krateo.io/chart-digest` gets the real values, not a refusal (the request is stamped with
the authenticated user and the record's digest, version and url). Only a stamp key the platform does not set, such as
`krateo.io/sandbox-run-id`, is refused.

## The run namespace, and who can stamp

The run policy generates, as Kyverno's background controller:

| object | in | content |
|---|---|---|
| Namespace `<prefix><runId>` | cluster | label `krateo.io/sandbox-run-id`, label `krateo.io/sandbox-blueprint`, annotation `krateo.io/blueprint` (the record name), annotation `krateo.io/tenant-username` (`tenantUsername`), annotations `krateo.io/chart-digest` and `krateo.io/requested-by`, label `cleanup.kyverno.io/ttl`, Pod Security labels |
| ResourceQuota `sandbox-quota`, LimitRange `sandbox-limits` | run namespace | `quota.hard`, `limitRange.*` |
| NetworkPolicy `default-deny` | run namespace | ingress and egress for every pod |
| RoleBinding `sandbox-runner` | run namespace | ClusterRole `krateo-sandbox-runner` to ServiceAccount `krateo-sandbox/sandbox-runner` |
| Job `sandbox-runner-<runId>` | `krateo-sandbox` | the runner, `backoffLimit: 0`, `activeDeadlineSeconds` |

Every stamped value is computed by the policy from the stamped request. The **namespace guard**
(`krateo-sandbox-namespace`, a ValidatingPolicy on Namespaces) makes them unforgeable: a Namespace is protected when,
before or after the request, its name starts with the run prefix, or it carries the label `krateo.io/sandbox-run-id`
or `krateo.io/sandbox-blueprint`, or the annotation `krateo.io/blueprint` or `krateo.io/chart-digest`, or the annotation
`krateo.io/tenant-username` equal to `tenantUsername`. Creating, changing or deleting a protected Namespace is refused
to everyone except Kyverno's background controller and cleanup controller, with:

```text
blueprint-sandbox: sandbox namespaces and their run stamps are set by the platform only.
```

Cluster-admin included. A tenant namespace carries another `krateo.io/tenant-username` and is not evaluated further,
so tenant onboarding is untouched.

### The chart digest of a run: `krateo.io/chart-digest`

The run namespace carries `krateo.io/chart-digest: sha256:<64 hex>`: the digest of the chart the run installs. Whoever
indexes what a run installed (the image index writer) reads it here. It is taken from the blueprint record's
`chart.digest` by the platform's stamp of the request (a request is refused unless the record's digest is
`sha256:<64 lowercase hex>` and its current version is validated) and set by Kyverno's background controller when it
creates the namespace. Nobody else can create, change or remove it: the namespace guard refuses it for everyone
else (the runner, any workload of this chart, a tenant, an approver, cluster-admin), and the annotation is also what
makes any namespace protected, so a look-alike namespace cannot carry one. Once set it is fixed: even the platform's
update that would change or remove it is refused with `blueprint-sandbox: the chart digest of a run namespace is fixed when it is created.`
A namespace is deleted instead.

What makes it true: the runner installs exactly this digest, by digest, and no other chart (the runner reads the annotation
of its own run namespace and pulls `<chart.url>@<digest>`, never by tag). The stub runner of this layer installs nothing;
the real runner of the next layer must pull by digest, and its proof is that the installed chart's digest equals the
annotation.

## The result

`krateo-sandbox-writeback` is triggered by a status update of a runner Job that has reached Complete or Failed, and
patches the one ConfigMap `config.namespace/config.name`, by name. One patch writes both keys, and no other:

| key | value |
|---|---|
| `<blueprint>.last-test` | `Passed;<runId>;<finishedAt>` or `Failed;<runId>;<finishedAt>;<reason>` |
| `<blueprint>.tested-digest` | the `krateo.io/chart-digest` annotation of the run namespace |

`finishedAt` is the Job's terminal condition time (RFC 3339, from the API server). It is written by Kyverno's
background controller, the one account the rollout guard lets write these keys, so an approver, cluster-admin or the
runner is refused (`last-test and tested-digest are written by the platform only`).

What it reads, and who wrote it: the Job's conditions (the Job controller), the run namespace's stamps (the background
controller, protected by the namespace guard), and the verdict. The only value the runner supplies is the reason token
on its Job, which can turn one Failed into another and never into a Passed. A run whose namespace is gone, or whose
stamps do not match the Job's labels, writes nothing.

**Passed** needs the Job Complete **and** the verdict `pass`. Everything else is Failed.

### Failed reasons

The closed list of tokens after the fourth `;` of a Failed result, a constant for the portal to map. A token matches
`^[a-z0-9][a-z0-9:._/,-]{0,120}$` and contains no `;`. The write-back replaces a runner token that does not match with
`reason-malformed`.

```yaml
# Written by the platform's write-back itself.
- deadline-exceeded        # the Job hit activeDeadlineSeconds (the Job controller's DeadlineExceeded)
- runner-failed            # the Job failed and the runner set no reason
- reason-malformed         # the runner's reason is not a plain token (a ';', a newline, uppercase, over 121 characters)
- verdict:fail             # the Job completed and the verdict is fail
- verdict-unavailable      # the Job completed and there is no verdict, or not pass or fail
# Set by the runner on its own pod (annotation krateo.io/sandbox-reason). The stub sets install:helm-failed and a malformed one.
- install:helm-failed
# Reserved for the real runner (the next layer); the portal can map these now. <...> is a variable part.
- preflight:name-mismatch
- preflight:cluster-scoped:<Kind>/<name>
- preflight:foreign-namespace:<Kind>/<namespace>/<name>
- preflight:sandbox-values:<why>
- preflight:pull:digest-not-found
- preflight:digest-moved
- install:not-ready:<workload>
- verdict:<reason>[,<reason>]
```

`verdict:fail` is the stub's. The real verdict replaces it with `verdict:<reason>[,<reason>]` using the telemetry
handler's own reason words.

### Who can set the reason

A runner's reason token is the annotation `krateo.io/sandbox-reason` on the runner's pod in `krateo-sandbox`. (It is on the
pod, not on the Job: Kyverno keeps the generated Job in sync with its definition and reverts an annotation set on it.)
`krateo-sandbox-reason`, a ValidatingPolicy on Pods of that namespace, refuses creating, changing or removing it for
everyone except the `sandbox-runner` service account acting from the pod it was issued to: Kubernetes puts the pod's
name in the request's user extra (`authentication.kubernetes.io/pod-name`), and the policy compares it with the name of
the pod being written. So the same account used from outside a pod, or with the token of another run's pod, is refused,
and so is a tenant, an approver, Kyverno's background controller, and any workload of this chart (none writes pods). What
the reason cannot do: the verdict (Passed or Failed) comes from the Job's conditions and the platform-owned verdict
input, never from this annotation, so a forged reason could at most change the text of a Failed result. It is refused
all the same, and the live script proves each refusal and that the result is unchanged.

Refusal: `blueprint-sandbox: a runner's reason is set by that runner on its own pod only.`

## Teardown

Three independent layers:

1. **The result.** `krateo-sandbox-teardown` (a DeletingPolicy, run by Kyverno's cleanup controller on
   `teardownSchedule`) deletes a request once `<blueprint>.last-test` names ITS run (`;<runId>;`). The run policy has
   synchronization on, so deleting the request deletes the run namespace and the Job, and frees the slot.
   `krateo-sandbox-teardown-pods` deletes the runner pods whose run namespace is gone: Kyverno deletes a generated Job
   without cascading to its pods.
2. **The Job's hard deadline**, enforced by the Job controller, so a stuck runner still ends and its Failed result is
   written.
3. **The TTL.** The request and the run namespace carry `cleanup.kyverno.io/ttl: <ttl>`. If the result is never
   written, both go at that age. The namespace has no finalizer of its own: a namespace stuck in `Terminating` because
   of a chart's finalizers is not cleared by force.

## What is a stub

| in this layer | replaced by, in the next |
|---|---|
| the runner Job's script (ConfigMap `sandbox-runner-stub`): sleeps, sets `krateo.io/sandbox-reason` on its own pod, exits; a blueprint named `*-fail` exits 1 with `install:helm-failed`, `*-badreason` exits 1 with a malformed reason, `*-hang` sleeps past the deadline | the runner image: pull at the chart digest, preflight, install into the run namespace, readiness, descriptor |
| the verdict: ConfigMap `sandbox-stub-verdict` (`verdict: pass` or `fail`, value `stubVerdict`), read by the variable **`verdictInput`** of the write-back policy | the platform's telemetry verdict of the run. **That variable, and only it, is the seam.** |
| the default `default-deny` NetworkPolicy alone | the allow rules (DNS, the run's own pods, the telemetry collector) |

Not in this layer, and not claimed: installing the blueprint, the telemetry path, the `krateo.blueprint` stamp the
gateway reads from the namespace (the annotation is stamped; nothing reads it yet), cluster-scoped object
classification, `sandbox-values.yaml`, the CompositionDefinition conformance stage.

### For the next layer: the per-run collector

This layer deploys no collector. When the runner installs the per-run `sandbox-collector` (the otel-collector-daemonset
chart in `mode: deployment`), from otel-collector-daemonset 0.1.44 it must set `opentelemetry-collector.priorityClassName: ""`
in that install's values, or the render fails naming that value.

## Measured on Kyverno 1.19.2 (chart 3.9.2)

* A MutatingPolicy with `mutateExisting` accepts a trigger on `jobs/status`, a target pinned by `resourceNames`, and an
  `ApplyConfiguration` patch that adds keys to `data` without removing the others; a Job that is not ended, or in
  another namespace, writes nothing.
* A GeneratingPolicy with `synchronize` deletes everything it generated when the trigger is deleted (seconds). Two
  caveats, both measured: if a generation FAILED (here, a missing RBAC grant) and the trigger is then deleted, the
  namespace that was already generated is left behind, and only the TTL removes it; and a generated Job is deleted
  without its pods (hence the pod teardown).
* The generated objects carry the label `generate.kyverno.io/trigger-name` with the request's name, so the name
  `run-<blueprint>` must fit a label value: a blueprint name is at most 50 characters.
* In the Kyverno CLI a Namespace validating policy sees `oldObject` as an empty object on CREATE, not null, so the
  guard checks `has(...)` before reading it.

## Tests

* `helm unittest blueprint-sandbox`: the rendered policies, RBAC and schema.
* `blueprint-sandbox/hack/kyverno-test.sh`: the Kyverno CLI (v1.19.2) against the policies as rendered, one case per
  outcome, the denial messages compared byte for byte, the objects generated for a run and the patch the write-back
  makes compared field by field. The CLI cannot express the `jobs/status` trigger, so for the CLI only one line of the
  write-back, `resources: [jobs/status]`, is rendered as `resources: [jobs]` (the script checks that it is the only
  difference); the trigger is proven live.
* `blueprint-sandbox/hack/kind-l1.sh`: a disposable local kind cluster, Kyverno 3.9.2 and blueprint-rollout 0.2.89 from
  the registry: RBAC, refusals, a concurrent second request, the stamps, forged stamps, forged reasons (refused for every identity but the runner on its own pod), the write-back admitted by the
  rollout guard, failures, the deadline, teardown, the TTL on its own. It creates and deletes the cluster itself. CI runs it as the job `blueprint-sandbox-live` (it is not run on a developer machine).
