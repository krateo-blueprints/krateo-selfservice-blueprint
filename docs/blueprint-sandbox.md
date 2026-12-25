---
type: Decision
title: Blueprint sandbox, first layer (a request, a confined run, and a result only the platform can write)
description: How a sandbox test of a blueprint is started, isolated and recorded with Kyverno policies alone: the request ConfigMap, the stamped run namespace, the runner Job, the write-back of last-test and tested-digest, teardown. The runner is a stub by default; the real runner (`runner.mode: real`) is proven live on kind, see [Runner](#runner).
tags: [sandbox, test, admission, kyverno, platform, guard, rbac]
timestamp: 2026-12-05T00:00:00Z
---

# Blueprint sandbox, first layer

A blueprint is tested in a sandbox before a second admin can approve it (see
[blueprint-rollout](./blueprint-rollout.md): rule 18 of the record guard needs `last-test` `Passed` and
`tested-digest` equal to the approved digest, and, for a blueprint that opted in to the blueprint contract, `tested-contract`
`v2`). This chart, `blueprint-sandbox`, is the **first layer** of that
test: the lifecycle of one run, in Kyverno policies and ConfigMaps only. There is no controller.

**What is a stub.** With the default `runner.mode: stub` the runner Job only sleeps, sets a reason on itself and exits,
and the verdict is a ConfigMap holding `pass` or `fail`. The real runner (install the chart at its digest into the run
namespace, telemetry, the verdict from the platform's data) replaces both, and has been run live: see
[What is a stub](#what-is-a-stub) for what that proof covers and what it does not. Everything around them, the request,
the stamps, the confinement, the write-back, the teardown, is the real thing and is proven on a live cluster.

The chart is a **platform singleton**, installed once on the parent, after `blueprint-rollout`, in the namespace of
the Kyverno install. It is published as `oci://ghcr.io/krateo-blueprints/charts/blueprint-sandbox` (a private package).

## The flow

```text
 approver (portal, own identity)
   | create ConfigMap krateo-sandbox/run-<blueprint>      data: blueprint: <blueprint>
   v
 krateo-sandbox-request-stamp   (MutatingPolicy)   stamps requested-by, chart digest/version/url from the record, the contract opt-in, the TTL label
 krateo-sandbox-request         (ValidatingPolicy) approver? shape? record validated? stamps genuine? room for one more run?
   v
 krateo-sandbox-run             (GeneratingPolicy, as Kyverno's background controller)
   |-- Namespace bp-sbx-<runId>   stamps (and the contract stamp, only for an opted-in blueprint), Pod Security, TTL
   |   |-- ResourceQuota, LimitRange, NetworkPolicy default-deny, RoleBinding -> ClusterRole krateo-sandbox-runner
   |   `-- real runner only: NetworkPolicies allow-dns, allow-same-namespace, collector-egress-gateway
   |-- real runner only: ServiceAccount sandbox-runner-<runId> and its RoleBinding, in krateo-sandbox
   `-- Job krateo-sandbox/sandbox-runner-<runId>        (the stub runner, or the real one)
   v   the Job ends (Complete or Failed); with the real runner, the verdict Job ends after it
 real runner only: Job krateo-sandbox-verdict/sandbox-verdict-<runId> (the platform's verdict Job) waits for the runner Job,
   fetches the verdict from ClickHouse, writes ConfigMap krateo-sandbox-verdict/sandbox-verdict-<runId>; its end is the trigger
 krateo-sandbox-writeback       (MutatingPolicy, mutateExisting, as Kyverno's background controller)
   `-- one patch: krateo-system/blueprint-rollout   <blueprint>.last-test, <blueprint>.tested-digest and, for a stamped run, <blueprint>.tested-contract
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
| `valuesNamespace` | `krateo-blueprint-sandbox-values` | where the typed test values live, a namespace of their own; must match the `blueprint-rollout` chart |
| `approverGroups` | `["admins"]` | who may start a run |
| `delegatedGroup` | `krateo:principal:delegated` | a caller carrying it may neither start a run nor write the typed test values, whatever else it carries. A credential that carries `delegatedGroup` (default `krateo:principal:delegated`, the group authn puts on a credential issued to act for a person) is never an approver, whatever other groups it carries: approving is a person's decision, and an agent only prepares it. authn guarantees that a person's own sign-in never carries this group and that the level group is never put on such a credential; this check is the second safeguard. Requires authn 0.82.0 or later. |
| `tenantUsername` | `sandbox-test` | the `krateo.io/tenant-username` of every run namespace |
| `backgroundController.*`, `cleanupController.*` | `kyverno` / `kyverno-background-controller`, `kyverno-cleanup-controller` | Kyverno's service accounts; the background controller alone stamps and writes the result |
| `rbac.aggregateToKyverno` | `true` | render the grants below as ClusterRoles Kyverno aggregates into its own |
| `maxRuns` | `5` | most run namespaces at once (soft: a race can let a few more through) |
| `activeDeadlineSeconds`, `ttl` | `2700`, `2h` | the Job's hard deadline, and the Kyverno TTL of the request and the run namespace; `ttl` must be longer |
| `teardownSchedule` | `*/1 * * * *` | how often the teardown policies look (Kyverno's cleanup controller, cron) |
| `podSecurity.enforce`, `.warn` | `baseline`, `restricted` | Pod Security labels of every run namespace |
| `quota.hard`, `limitRange.*` | pods 20, 4 CPU, 8Gi, no load balancers or node ports, ... | the run's budget |
| `runner.*`, `stubVerdict` | a curl image, 5 s; `pass` | the stub (see below) |
| `networkPolicy.*`, `collector.gatewayNamespace` | no addresses; `kube-system`, `k8s-app: kube-dns`; `krateo-system` | real mode: the NetworkPolicies, see [Isolation in real mode](#isolation-in-real-mode). `apiServerCIDRs` and `egressDenyCIDRs` are required in real mode; `denyLoadBalancerAddresses` (default true) adds the cluster's LoadBalancer addresses to the runner's deny list |
| `runnerRules` | namespaced kinds, no `escalate`, no `bind`, no `networkpolicies` | the rules of ClusterRole `krateo-sandbox-runner` |

### What Kyverno must be allowed to do (RBAC)

`rbac.aggregateToKyverno` renders two ClusterRoles carrying Kyverno's aggregation labels, so no service account name
is bound and nothing is added to the Kyverno values. Turn it off only when the Kyverno install values carry the same
grants.

* **Background controller** (`rbac.kyverno.io/aggregate-to-background-controller`): create, update, patch and delete
  Namespaces and Jobs; get, list and watch the RoleBindings, NetworkPolicies, ResourceQuotas and LimitRanges it
  generates; and `bind` on ClusterRole `krateo-sandbox-runner`, by name. `bind` is what lets it create the runner's
  RoleBinding without holding what the role grants, and it is granted to this controller only. In real mode it also
  holds create, update, patch, delete, get, list and watch on ServiceAccounts, and `bind` on Role `sandbox-runner`, by
  name, for the per-run account. Kyverno's own default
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
| each group in `approverGroups` | Role `krateo-sandbox-requester`: `create`, `get`, `list`, `watch` on `configmaps`; `get`, `list`, `watch` on `jobs` (batch) and on `pods` (to read the run's phase) | `krateo-sandbox`, by a RoleBinding |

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

## Test values typed in the portal (`valuesGuard`)

OFF by default (`valuesGuard.enabled: false`): nothing below renders, no policy, no create right, no marker. When on, a rollout approver
can type the values a blueprint is tested with in the portal, instead of only the chart's own `sandbox-values.yaml`.

**The object.** One ConfigMap per blueprint, `blueprint-sandbox-values-<blueprint>` in `valuesNamespace` (default `krateo-blueprint-sandbox-values`), with ONE data key `values.yaml`
of at most 4800 bytes (under the 4882-byte limit of CEL's `yaml.parse`). Approvers already hold `get` and `patch` on every ConfigMap of
that namespace; the guard is what limits what they write there.

**Two policies** (`templates/values-guard.yaml`), both on CREATE and UPDATE only. They never match DELETE: a refused delete would hang the
namespace controller and the garbage collector, and an object an administrator deletes simply counts as no typed values.

* `krateo-sandbox-values-stamp` (MutatingPolicy) sets, from the platform and never from the writer: `krateo.io/values-set-by` (the
  authenticated username), `krateo.io/values-set-at` (RFC 3339) and `krateo.io/values-sha256` (the sha256, lowercase hex, of the exact bytes
  of `data["values.yaml"]`; of the empty bytes when cleared). Clearing is a PATCH with an empty document: accepted, stamped, no typed values.
* `krateo-sandbox-values` (ValidatingPolicy, `failurePolicy: Fail`) refuses, the first that applies winning. The message is
  `blueprint-sandbox-values[<code>]: <sentence>`; a value never appears in it, and neither does a blueprint name or a key path.

| code | refused when |
|---|---|
| `step-up` | the writer is not in `valuesGuard.stepUpGroup` (the installer maps acr gold to it). The message is the installer's marker: `krateo:step-up-required acr=gold capability=blueprint.sandbox-values.write; Changing the values a blueprint is tested with` |
| `not-approver` | the writer is not in `approverGroups` |
| `name` | the name is not `blueprint-sandbox-values-<blueprint>`, `<blueprint>` a DNS-1123 name of at most 50 characters |
| `no-record` | the record `blueprint-record-<blueprint>` does not exist |
| `shape` | data is not exactly the key `values.yaml`, or there is `binaryData`, or a `krateo.io/` label, or a `krateo.io/` annotation other than the three stamps |
| `oversize` | more than 4800 BYTES (counted in bytes, before anything is parsed; a document of multi-byte characters can be under 4800 characters and over 4800 bytes) |
| `not-plain-yaml` | outside quotes, the document has a YAML anchor, alias, tag or complex key (a `&`, `*`, `!` or `?` that starts a token), a `#` that is not after white space, a string that starts inside a word (`x' : *a '`), or a quote that never closes. Refused BEFORE the parse, because the parser's error text for them quotes the document (an unknown anchor's name, an invalid map key), and no message may carry a typed value. Only what is outside quotes is tested: inside `"..."` or `'...'` those characters mean nothing, so a cron schedule `"*/5 * * * *"`, `"R & D"`, `"*.example.com"` and `"!important"` are accepted, and so is the JSON the portal writes (any JSON document passes unless it is not valid JSON) |
| `not-a-map` | the document parses and is not a map. Empty or comments only is allowed (no typed values) |
| `too-deep` | nested more than 16 levels (refused, never skipped) |
| `stamp-forged` | a stamp is not what the platform sets |
| `create-name` | an approver CREATES any ConfigMap in the namespace other than `blueprint-sandbox-values-<blueprint>`. An administrator who is an approver is held to the same rule. Needs no step-up |

**No message carries a typed value.** The guard's own messages name neither the blueprint nor a key path, and never a value; the one text that is not ours, the evaluator's, is measured to quote the document only for the constructs `not-plain-yaml` refuses (every other parse error carries a line number and no content), and `hack/kyverno_cases.py` fails any case whose document holds the marker `UNIQMARK` if it comes back in the output. The runner redacts every typed value (raw lines and parsed strings of four characters or more) from its log and from the error it logs: a schema `pattern` error and a YAML error do quote them, and a test (`typed_redact_test.go`) holds a control that proves it.

A document that does not parse has no code: CEL cannot catch a parse error, so `yaml.parse` fails the evaluation and, with
`failurePolicy: Fail`, the write is refused with the evaluator's error text (`error converting YAML to JSON: ...`). Everything before it in
the table is evaluated first, so a writer who is not allowed gets the right code whatever the document.

**The credential check (`credential`).** It walks the parsed document's string leaves (list items are `[n]`, shallow levels first, keys in
sorted order) and refuses the first one for which, in this order: (1) the value has the SHAPE of a credential, under any key: PEM armor
(`-----BEGIN `), a JWT, an AWS access key id (`AKIA` or `ASIA` + 16), a Google API key (`AIza` + 35), `sk-` + 20 or more, `npm_`, `xox[abprs]-`, a `ghp_`, `gho_`, `ghs_`,
`github_pat_` or `glpat-` token, `Bearer` or `Basic` followed by 8 or more characters, a Slack webhook (`hooks.slack.com/services/`), a URL with a password
(`://user:pass@`, the user may be empty: `redis://:pass@host`), or a value holding `password=` or `pwd=` followed by something, in any case (a connection string); (2) it is skipped, never refused: empty, `true`/`false`, an integer, a duration, an `http(s)://` URL
without userinfo, a value that is entirely `${...}` or entirely `{{ ... }}` (the sandbox templates nothing, so this is inert text; rule 1 still
applies to it); (3) by the leaf key (for a leaf named `value`, `data`, `content`, `string`, `plaintext`, `text` or `stringData`, its parent key):
(a) ending in `apiKey`, `privateKey` or `accessKey` (any case, `_` or `-` allowed): refused unless the value is NAME-SHAPED; (b) ending in a
reference part (`name`, `ref`, `key`, `keyRef`, `file`, `path`, `namespace`, `url`, `uri`, `endpoint`, `audience`, `interval`, `ttl`, `claim`, `id`,
`profile`, `scope`, `algorithm`, `kind`, `type`, `class`, `enabled`, `lifetime`, `expiry`, ...): refused only when the key also holds a strong or weak
word below and the value is not NAME-SHAPED; so `passwordSecret.name`, `secretKey`, `credentialsSecretName`, `passwordKey: password` and `tokenId: my-token` pass,
while `passwordKey: <a mixed-case run>` and `passwordKey: /etc/x` are refused. One exception: a key whose LAST part is `file` or `path` may hold an absolute path of ordinary characters (`^/[A-Za-z0-9._/-]+$`), so `passwordFile: /etc/x` and `tokenPath: /var/run/secrets/db.token` pass and `passwordFile: ../x` does not; (c) a STRONG word, containing `password`, `passwd`, `passphrase` or `pwd`, or `pass` as a
whole key or as its last part (`pass`, `smtpPass`, `smtp_pass`; not `bypass` or `compass`): refused whatever the value; (d) containing `secret`, `token` or `credential`: refused unless the value is NAME-SHAPED (so `existingSecret: db-creds` passes and
a mixed-case run of 16 letters and digits under `clientSecret` is refused). NAME-SHAPED is lowercase letters and digits separated by `-` or `.`, starting with a letter, at
most 63 characters, not 16 or more hex digits, not 32 or more characters without a separator. The message is:
`blueprint-sandbox-values[credential]: a value in the values looks like a credential; use the name of a Secret or a stand-in value.`

Known misses, by design (this is a guard against pasting, not a guarantee): a short low-entropy value under a weak word (`token: example`,
`clientSecret: hunter2`) is name-shaped and passes; a credential under a key with none of these words passes; a secret split over keys passes.
YAML 1.1 scalars such as `y`, `n`, `yes`, `on` are booleans here, as in Helm, and a boolean is never a credential.

**A run with typed values** (needs `valuesGuard.enabled`, `runner.typedValues` and `runner.mode: real`; with any of them off nothing below renders, and
the stub never reads typed values, so a stub run never claims any).

* The run policy reads `blueprint-sandbox-values-<blueprint>` ONCE (`resource.Get`, which answers null for a missing object) and computes `sha256`
  of the exact bytes of `values.yaml`, or the literal `none` when there is no object or its document is EMPTY (a document of comments only is not
  empty: it is hashed, which at worst costs one more test). The hash comes from the bytes the Job carries: not from the object's own stamp and not
  from the runner. It is stamped on the run namespace as `krateo.io/typed-values-sha256`, protected like the digest and fixed once set
  (`krateo-sandbox-namespace`: not even the platform changes or removes it), and the namespace guard already refuses everyone else.
* Unless it is `none`, the policy puts the same bytes in the annotation `krateo.io/sandbox-typed-values` of the runner Job's POD TEMPLATE, and the
  container gets them as `TYPED_VALUES_DOC` through the downward API (a `fieldRef` on that annotation, never a literal `value`: Kubernetes expands
  `$(NAME)` in a literal env value and in args, and expands nothing in a `fieldRef`, so the bytes reach the runner as they are). The Job gets
  `TYPED_VALUES=v1` only when there are bytes. The copy is therefore FIXED WITH THE JOB (a runner cannot change the annotation: the reason guard
  lets it change only its own reason, phase and chart-hash annotations), nothing is written to a ConfigMap, and typed values written while a test
  runs do not reach it. The runner reads them once, at the start; a stamped run with no bytes is `typed-missing` (a failure, never a silent pass).
  The bytes are at most 4800 and are no secret (the credential check refuses what looks like one), so an annotation is the right size and place.
* The background controller reads the values object with a Role in the values namespace that allows `get` on ConfigMaps there and nothing else
  (`krateo-sandbox-read-typed-values`); no ConfigMap right is added cluster-wide and none is a write right. The namespace belongs to
  `blueprint-rollout`: the Role is rendered when it exists (a `lookup`) or `valuesGuard.rolloutRules` is `assumed`, so a sandbox chart installed
  first renders no Role, a run then cannot read the values and fails, and the next upgrade adds the Role.
* The write-back adds two keys to the rollout ConfigMap, on every result, a failure included, so the latest run decides:
  `<blueprint>.tested-values-typed` (the namespace stamp, or `none`) and `<blueprint>.tested-values-chart` (the hash of the chart's own
  `sandbox-values.yaml`, which only the runner can know because it opened the chart: the runner reports it on its own pod as
  `krateo.io/sandbox-values-chart-sha256`, a sha256 or `absent`; anything else is `absent`). The chart hash is recorded, never a gate: it is
  derivable from the digest. The reason guard lets the run's own account set that annotation on its own pod, in the same way as the reason, and
  checks its shape. `blueprint-rollout` lets only the platform write both keys (its rule 4).
* Old runner image with new charts: the release that builds the runner sets `runner.typedValues`, and the image tag is this chart's version, so they
  move together (`tests/typed_values_test.yaml`).

**A namespace of its own.** The sandbox test's values live in a namespace of their own, `valuesNamespace`, and the record namespace holds records only, so a person who is later given `get` on the records does not reach the typed values. `blueprint-rollout` renders the namespace (kept on uninstall, `createValuesNamespace`) and the approvers' `get` and `patch` there, with `valuesGuard.enabled`; this chart renders the approvers' `create` and the background controller's `get`. Approvers hold in the values namespace exactly the rights they hold in the record namespace plus `create`, and no right on the record namespace beyond what `blueprint-rollout` grants. A `blueprint-sandbox-values-*` object left in the record namespace by a previous version is never read (neither by the run policy nor by approval rule 18b), and `blueprint-rollout` refuses to create or change one there; delete it, then write the values again in the new namespace. There is nothing to migrate: the values are typed per test.

**The approvers' create right.** RBAC cannot restrict a name on `create`, so the guard is the only limit on which ConfigMap an approver may create in `valuesNamespace`. The Role `blueprint-sandbox-approver-create` (`create` on `configmaps`, one RoleBinding per group in `approverGroups`) is therefore rendered by THIS chart, only with `valuesGuard.enabled` and only while the guard policy `krateo-sandbox-values` and the values namespace are in the cluster (a `lookup` at install or upgrade time; `valuesGuard.rolloutRules: assumed` skips the lookups for a rendering applied by another tool). On a first install the guard is not yet in the cluster, so the right appears with the next upgrade. `blueprint-rollout` renders no create right, so installing the two charts in either order never opens a create right without the guard. Switching off removes the right with the guard, in the same upgrade.

**The capability marker.** With everything above on (guard, `runner.typedValues`, the real runner, the create right rendered) AND the cluster showing that `blueprint-rollout` is in force (a `lookup` at install or upgrade time finds its `krateo-blueprint-record` policy with rule 18b and its `krateo-blueprint-rollout` policy with the platform-only keys; `valuesGuard.rolloutRules: assumed` skips the lookup) the chart also renders the ConfigMap
`blueprint-sandbox-capabilities` in the sandbox namespace, key `sandboxValues`, value `v1`; the page offers the typed values only when it reads
that. A missing ConfigMap, a missing key or another value means "offer nothing" (an old platform). Approver groups can read ConfigMaps in that
namespace already, and an approver can create ConfigMaps there but never replace or delete one. A sandbox chart installed before the rollout chart has no marker, and the next upgrade adds it, so the unsafe order is
harmless; so is switching off in either order. `hack/check-values-guard-switch.sh` checks in CI that the create right, the guard and the marker switch together
(with `rolloutRules: assumed`); the lookups themselves are proven by `hack/kind-typed.sh` step 6.

**Tests.** `tests/values_guard_test.yaml` (off renders nothing, enabled without a group fails the render, operations are CREATE and UPDATE
only); `tests/kyverno/values-cases.json` and `tests/kyverno/credential-cases.json` (68 cases, every decision of the rule, the false refusals the measurement found, a path 4 levels deep inside lists; the credential-shaped strings are assembled by the harness, so no file holds one) through `hack/kyverno-test.sh` (4800 bytes pass, 4801 and a multi-byte document refused, depth 16 pass and
17 refused, every code above, clearing, the three stamps and a forged stamp overwritten); `hack/kyverno-values-controls.sh` plants one defect per
line of the policy in the rendered file and requires the cases to fail on it.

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
the authenticated user and the record's digest, version, url and contract opt-in). Only a stamp key the platform does not set, such as
`krateo.io/sandbox-run-id`, is refused.

## The run namespace, and who can stamp

The run policy generates, as Kyverno's background controller:

| object | in | content |
|---|---|---|
| Namespace `<prefix><runId>` | cluster | label `krateo.io/sandbox-run-id`, label `krateo.io/sandbox-blueprint`, **the contract stamp** (label `krateo.io/contract-version: v2`, only when the blueprint's record has `contract.version: v2`, see [The contract stamp](#the-contract-stamp)), annotation `krateo.io/blueprint` (the record name), annotation `krateo.io/tenant-username` (`tenantUsername`), annotations `krateo.io/chart-digest` and `krateo.io/requested-by`, label `cleanup.kyverno.io/ttl`, Pod Security labels |
| ResourceQuota `sandbox-quota`, LimitRange `sandbox-limits` | run namespace | `quota.hard`, `limitRange.*` |
| NetworkPolicy `default-deny` | run namespace | ingress and egress for every pod |
| RoleBinding `sandbox-runner` | run namespace | ClusterRole `krateo-sandbox-runner` to ServiceAccount `krateo-sandbox/sandbox-runner` (real mode: to `krateo-sandbox/sandbox-runner-<runId>`) |
| NetworkPolicies `allow-dns`, `allow-same-namespace`, `collector-egress-gateway` | run namespace | real mode only, see [Isolation in real mode](#isolation-in-real-mode) |
| ServiceAccount `sandbox-runner-<runId>`, RoleBinding `sandbox-runner-<runId>` to Role `sandbox-runner` | `krateo-sandbox` | real mode only: what the Job runs as |
| Job `sandbox-runner-<runId>` | `krateo-sandbox` | the runner, `backoffLimit: 0`, `activeDeadlineSeconds` |

Every stamped value is computed by the policy from the stamped request. The **namespace guard**
(`krateo-sandbox-namespace`, a ValidatingPolicy on Namespaces) makes them unforgeable: a Namespace is protected when,
before or after the request, its name starts with the run prefix, or it carries the label `krateo.io/sandbox-run-id`,
`krateo.io/sandbox-blueprint` or `krateo.io/contract-version`, or the annotation `krateo.io/blueprint` or `krateo.io/chart-digest`, or the annotation
`krateo.io/tenant-username` equal to `tenantUsername`. Creating, changing or deleting a protected Namespace is refused
to everyone except Kyverno's background controller and cleanup controller, with:

```text
blueprint-sandbox: sandbox namespaces and their run stamps are set by the platform only.
```

Cluster-admin included. A tenant namespace carries another `krateo.io/tenant-username` and is not evaluated further,
so tenant onboarding is untouched.

The guard fails closed, for protected Namespaces only. Its `matchConditions` is the protected test itself, on the new
object or the old one, and Kyverno copies match conditions into the webhook configuration it generates. A write to any
other Namespace is therefore never sent to Kyverno: while Kyverno is down, a tenant namespace, the trial reaper's
deletes and every other Namespace write still succeed, and only the run namespaces and the stamps wait for Kyverno. A
look-alike cannot dodge the scope: a `bp-sbx-` name, a stamp label or annotation added by the request, or one removed
by it, each puts the write in scope.

### The contract stamp: `krateo.io/contract-version`

A blueprint opts in to the [blueprint contract](./blueprint-contract.md) by `contract.version: "v2"` on its record. The
request-stamp policy copies that, and only that exact value, to the request as the annotation `krateo.io/chart-contract`
(`v2`, or empty: every request carries the annotation, so the validating policy's check of the exact set of stamps is the
same for all), and the validating policy requires it to be what the record says. The run policy then puts the label
`krateo.io/contract-version: v2` on the run namespace **only** when the request says `v2`: a record without
`contract.version` gets no label, and nothing else changes for it. The real runner also receives it as the env
`CONTRACT_VERSION`.

The label is what the `blueprint-contract` chart's sandbox policy selects on (it Denies a bad descriptor in a namespace
that carries it) and what the write-back reads to record `tested-contract`. It is unforgeable like the other stamps: the
namespace guard counts the label as making a Namespace protected, so nobody but Kyverno's background controller can put
it on a namespace (a tenant, an approver or cluster-admin cannot opt a namespace in, or take a run out of the check), and
the record cannot be edited into the request, because the request's stamps are the platform's.

### The chart digest of a run: `krateo.io/chart-digest`

The run namespace carries `krateo.io/chart-digest: sha256:<64 hex>`: the digest of the chart the run installs. Whoever
needs to know which chart a run installed reads it here. It is taken from the blueprint record's
`chart.digest` (`chart.archiveDigest` for an `https://` chart, see [the chart pin](blueprint-rollout.md#the-chart-pin)) by the platform's stamp of the request (a request is refused unless the record's digest is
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
patches the one ConfigMap `config.namespace/config.name`, by name. One patch writes these keys, and no other:

| key | value |
|---|---|
| `<blueprint>.last-test` | `Passed;<runId>;<finishedAt>`, `Passed (install-only);<runId>;<finishedAt>` (a host-metered blueprint, real runner only) or `Failed;<runId>;<finishedAt>;<reason>` |
| `<blueprint>.tested-digest` | the `krateo.io/chart-digest` annotation of the run namespace |
| `<blueprint>.tested-contract` | **only for a stamped run** (the run namespace carries `krateo.io/contract-version: v2`): `v2` when `last-test` is `Passed` or `Passed (install-only)`, and the empty string on any Failed result; for an unstamped run the key is **removed** when present. See below |

`finishedAt` is the Job's terminal condition time (RFC 3339, from the API server). It is written by Kyverno's
background controller, the one account the rollout guard lets write these keys, so an approver, cluster-admin or the
runner is refused (`last-test, tested-digest and tested-contract are written by the platform only`).

**`tested-contract`.** The patch writes it in the same write as `last-test` and `tested-digest`, from the run namespace's
stamp, which the runner cannot touch. A stamped run that passed writes `v2`: the contract policy denied no descriptor and
the runner found exactly one (see [the runner's contract steps](#the-contract-check)). A stamped run that failed for any
reason writes the empty string, and the reason is in `last-test`, written by the same run, so `""` always means "the
latest run was stamped and failed". The value means "proven for `tested-digest`": the record guard's rule 18 asks for
`v2` next to a `tested-digest` equal to the approved digest, and a reader such as the portal must do the same. Nothing
else refuses on the key. A failed re-test of an approved version clears it and changes neither the approval nor what is
exposed. A run without the
stamp, pass or fail, **removes** the key (a second mutation of the write-back, a JSON patch `remove`, issued only when the key
is present, so it is idempotent: with the key absent nothing is removed and nothing errors). So an old `v2` or `""` never
outlives a later unstamped run, and an old `v2` cannot stand for a new digest.

| value | meaning |
|---|---|
| absent | the latest run was not contract-stamped, or the blueprint was never tested |
| `""` | the latest run was stamped and failed (reason in `last-test`) |
| `v2` | proven for `tested-digest` |

What it reads, and who wrote it: the Job's conditions (the Job controller), the run namespace's stamps (the background
controller, protected by the namespace guard), and the verdict. The only value the runner supplies is the reason token
on its Job, which can turn one Failed into another and never into a Passed. A run whose namespace is gone, or whose
stamps do not match the Job's labels, writes nothing.

**Passed** needs the Job Complete **and** the verdict `pass`. Everything else is Failed.

With the real runner the trigger is the end of the platform's verdict Job (see [The verdict Job](#the-verdict-job)) and the
table of outcomes is:

| runner Job | verdict Job | result ConfigMap | `last-test` |
|---|---|---|---|
| Failed, `DeadlineExceeded` | any | any | `Failed;..;deadline-exceeded` |
| Failed | any | any | `Failed;..;<the runner's reason, `preflight:*` or `install:*` only>`, else `runner-failed`, `reason-malformed` |
| Complete, adapter-metered | Complete | `verdict: pass` | `Passed;<runId>;<finishedAt>` |
| Complete, adapter-metered | Complete | `verdict: fail` | `Failed;..;verdict:<reason words>`, or `verdict:fail` when there are none |
| Complete, adapter-metered | Complete | none, another run's, or anything else | `Failed;..;verdict-unavailable` |
| Complete, host-metered | Complete | `verdict: install-only` | `Passed (install-only);<runId>;<finishedAt>` |
| Complete, host-metered | Complete | anything else | `Failed;..;verdict-unavailable` |
| Complete | Failed | any (even a `pass`) | `Failed;..;verdict-unavailable` |
| not ended, or gone | any | any | `Failed;..;verdict-unavailable` |

`Passed (install-only)` has a capital P, one space and parentheses: the record guard and the Approve page both test that
`last-test` starts with `Passed`. `finishedAt` is the verdict Job's terminal condition time. The first result written for a
run wins: a later status update of the verdict Job writes nothing once `last-test` names the run. A result ConfigMap counts
only when its `runId` and `blueprint` are the run's.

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
# Set by the real runner (runner.mode real, see "Runner"). <...> is a variable part, always lowercase.
- preflight:name-mismatch              # Chart.yaml's name or version differs from what was registered
- preflight:not-a-chart                # the digest is not a single-layer Helm chart, or it is a library chart
- preflight:cluster-scoped:<kind>/<name>
- preflight:foreign-namespace:<kind>/<namespace>/<name>
- preflight:networkpolicy:<name>
- preflight:sandbox-values:<why>        # <why> is not-yaml, not-a-map, oversize or schema
- preflight:pull:digest-not-found
- preflight:digest-moved
- install:not-ready:<kind>/<name>
# Set by the real runner for a stamped run only (the blueprint opted in to the contract): see "The contract check".
- install:contract:<rule-id>            # the sandbox contract policy refused the descriptor the chart renders; <rule-id> is one of the ids of docs/blueprint-contract.md
- install:contract:unknown              # refused by that policy, with a message that names no known rule id (for example malformed YAML)
- install:contract:descriptor-missing   # the install succeeded and the chart rendered no ConfigMap <blueprint>-blueprint-descriptor labelled krateo.io/blueprint-descriptor=true
- install:contract:descriptor-count     # the install succeeded and more than one ConfigMap in the run namespace carries that label
# The telemetry verdict (real runner). <reason> is the handler's reason word, lowercase, `-` for `_`, distinct, sorted, at most 113 characters.
- verdict:<reason>[,<reason>]
```

A `<kind>` is lowercase (`preflight:cluster-scoped:clusterrole/sandbox-collector`): an uppercase letter would not match
the token grammar above and would be replaced by `reason-malformed`. For the same reason the verdict's reason words
will be written with `-` where the telemetry handler writes `_`.

`verdict:fail` is the stub's, and the real runner's when a failing verdict carries no usable reason word. Otherwise the real
verdict is `verdict:<reason>[,<reason>]` using the telemetry handler's own reason words (`declared-missing`,
`health-not-ok`, ...). The real runner may report only `preflight:` and `install:` tokens: anything else it sets is
`reason-malformed`, so a `verdict:` token is always the platform's.

### Who can set the reason

A runner's reason token is the annotation `krateo.io/sandbox-reason` on the runner's pod in `krateo-sandbox`. (It is on the
pod, not on the Job: Kyverno keeps the generated Job in sync with its definition and reverts an annotation set on it.)
`krateo-sandbox-reason`, a ValidatingPolicy on Pods of that namespace, refuses creating, changing or removing it for
everyone except the runner's service account acting from the pod it was issued to (`sandbox-runner` for the stub, and
`sandbox-runner-<runId>` in real mode, the run id being the one the pod is labelled with): Kubernetes puts the pod's
name in the request's user extra (`authentication.kubernetes.io/pod-name`), and the policy compares it with the name of
the pod being written. So the same account used from outside a pod, or with the token of another run's pod, is refused,
and so is a tenant, an approver, Kyverno's background controller, and any workload of this chart (none writes pods). What
the reason cannot do: the verdict (Passed or Failed) comes from the Job's conditions and the platform-owned verdict
input, never from this annotation, so a forged reason could at most change the text of a Failed result. It is refused
all the same, and the live script proves each refusal and that the result is unchanged.

Refusal: `blueprint-sandbox: a runner's reason is set by that runner on its own pod only.`

### The phase

So that a person can see where a run is, the real runner records the phase it is in and when it began, on its own pod
in `krateo-sandbox`, beside the reason:

| Annotation | Value |
|---|---|
| `krateo.io/sandbox-phase` | `installing` or `testing`, nothing else |
| `krateo.io/sandbox-phase-at` | when the phase began: UTC, RFC 3339 (`2026-12-16T12:30:05Z`) |

- `installing` is set when the runner starts and covers steps 1 to 4 below (pull, render, the collector, the blueprint)
  until the blueprint is ready. `testing` is set once the blueprint is ready and its descriptor is written: the run holds
  to the deadline, watching health and telemetry (step 6).
- Display only. The write-back and the verdict never read it, and a runner that cannot record it logs the failure and
  carries on: a run is never failed for it.
- The reason guard protects both annotations like the reason: the runner of the run, on its own pod, only (the same
  refusal), and a value outside the closed set, or a time that is not UTC RFC 3339, is refused
  (`blueprint-sandbox: the phase is installing or testing, and its time is UTC (RFC 3339).`).
- **There is no `cleaning-up` phase, on purpose.** Nothing the runner can do observes the cleanup: the run namespace and
  the Job are removed by the teardown policies (`teardownSchedule`) after the result is written, when the runner has
  already exited. What is observable is the result already written (`last-test` names the run) while the request
  ConfigMap still exists, since `krateo-sandbox-teardown` deletes the request only after the write-back and the run
  namespace goes with it. A consumer that wants to say "cleaning up" derives it from those two facts, not from this
  annotation, and says since when: the time the result was written is the third field of `last-test`
  (`<Passed|Failed>;<runId>;<time>;...`). The teardown looks every `teardownSchedule` (a minute by default), so a request that
  still exists many schedules after that time is a teardown that is stuck, and the elapsed time shows it.
- The stub runner does not set it.

## Runner

`runner.mode` selects what the Job runs. `stub` (the default) is the first layer's script and changes nothing. `real`
runs the runner image, `ghcr.io/krateo-blueprints/blueprint-sandbox-runner:<chart version>`. Switching a cluster to `real`
is a deliberate step. It is proven live on kind (`hack/kind-l3.sh`, see [Tests](#tests)): the real runner image installs real
charts served by digest and the result is written, for a pass, a failure and a preflight refusal, and the run is torn down.

In `real` mode the run is confined (see [Isolation in real mode](#isolation-in-real-mode)) and its verdict is the
platform's, from ClickHouse (see [The verdict Job](#the-verdict-job)): `sandbox-stub-verdict` is not read. What `real` does
not change is the default, which stays `stub`: real mode refuses to render without cluster-specific values that have no default
(the API server and egress-deny ranges, where ClickHouse is), and its verdict Job needs a login Secret that another chart
provisions, so it cannot be the default of a chart installed with none. What the live proof does not cover: the platform's own
telemetry gateway (the proof's cluster runs a stand-in that writes to the ClickHouse fixture; one adapter-metered case
goes through it with nothing planted, another plants the rows an adapter's data would have produced), a blueprint that needs
a private image or ships a NetworkPolicy (refused by design), and a cluster that enforces NetworkPolicy (kind's CNI is not
asserted to).

### The verdict Job

With the real runner the policy `krateo-sandbox-run` also generates, in `verdict.namespace` (default `krateo-sandbox-verdict`, a
platform namespace this chart creates and keeps), Job `sandbox-verdict-<runId>`: the same image, command `/verdict`,
ServiceAccount `sandbox-verdict`. It is neither the runner nor the tenant: it holds the only copy of the ClickHouse login
the sandbox uses. Nothing of real mode is generated or rendered in `krateo-system`.

**Prerequisites.**
- This chart is applied first: it owns and creates the namespace `verdict.namespace`.
- The Secret `verdict.endpointSecret` (default `clickhouse-sandbox-endpoint`; keys `server-url`, `username`, `password`: the
  ClickHouse user `sandbox-reader`) is provisioned INTO that namespace by its owner, the krateo-observability chart (its value
  `sandboxVerdict.endpointSecret.namespace`); that chart does not create the namespace. This chart never copies the login.
  `server-url` is the ClickHouse HTTP endpoint, e.g. `http://krateo-clickstack-clickhouse-clickhouse-headless.krateo-system.svc:8123`.
- `verdict.clickhouse` (`namespaceSelector`, `podSelector`, `port`, optionally `ports` and `tls`) says where ClickHouse is, for the Job's egress. There is no
  default and real mode refuses to render without it. Example: `namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: krateo-system}}`,
  `podSelector: {matchLabels: {app: krateo-clickstack-clickhouse-clickhouse}}` (`clickhouse.com/role: clickhouse-server` is stable
  too), `port: 8123`. `networkPolicy.apiServerCIDRs` and `networkPolicy.dnsCIDRs` are shared with the run namespaces.
- `verdict.clickhouse.tls` (`enabled`, `port`, `mountPath`, `caConfigMap`; off by default, and then nothing of it is rendered) gives the
  calls to ClickHouse a CA. With `enabled: true` the verdict Job mounts key `ca.crt` of the ConfigMap `caConfigMap` (default
  `krateo-internal-ca`, in `verdict.namespace`, provisioned there by its owner like the Secret) read-only at `mountPath` (default
  `/etc/clickhouse-ca`), and the Job only talks to ClickHouse over `https` with a certificate signed by that CA: `server-url` in the
  Secret must then be an `https` address (the encrypted port, default 8443). The ConfigMap volume is optional, so a missing ConfigMap
  does not hold the pod in ContainerCreating; the Job stops at once with `certificate missing: ca.crt of ConfigMap <name>/<namespace>`.
  A CA file without a certificate, a certificate that this CA did not sign, one for another host name, and an `http` address stop the
  Job too, each with one sentence of fixed text; there is no way back to an unencrypted call. The NetworkPolicy then allows `port` and
  `tls.port` together (`ports`, a list, can name more; each port once), so the address can move from one to the other without a gap.

1. It polls the runner Job (`krateo-sandbox`) until it is Complete or Failed. A Failed runner: it writes nothing and
   exits 0, so a failed run makes no call; the write-back reads the runner's reason.
2. Runner Complete and the blueprint **host-metered**: install and health only, no telemetry is asked and no credential
   is read. It writes `verdict: install-only`.
3. Runner Complete and **adapter-metered**: it calls `GET /sandbox-verdict` as ClickHouse user `sandbox-reader`
   (`param_run_id`, `param_blueprint`, `param_declared`, `param_deadline`), with HTTP Basic from the mounted Secret. Up to
   `verdict.attempts` calls, each cut at `verdict.callTimeoutSeconds`, `verdict.retrySeconds` apart. Only HTTP **200** with
   exactly one JSON object whose `run_id` and `blueprint` echo the request counts; `pending`, `invalid_request` and anything
   else is no verdict, and so is a `pass` that carries reasons. After the last attempt it exits 1 with no result.
   Its logs show every attempt, never the login. (A Kyverno `http.Get` was rejected: its transport errors abort the
   evaluation silently, with no log and no retry.)
4. A definite answer is written once as ConfigMap `sandbox-verdict-<runId>` in `verdict.namespace`: `runId`,
   `blueprint`, `verdict` (`pass`, `fail` or `install-only`), `reason` (the failure words), `evaluatedAt`, `deadline`,
   and the TTL label. The full answer, metric names included, is not stored.

**If the Secret is missing.** Only an adapter-metered run needs the login, so only its verdict pod mounts the Secret; a host-metered
run's verdict Job has no volume at all and passes install-only whether or not the Secret exists. The adapter-metered volume is
`optional`: with no Secret in `verdict.namespace` the pod still starts, checks the mounted files first, logs
`credential missing: <endpointSecret>/<verdict.namespace>` and exits 1 at once, without waiting for the runner. The verdict Job is Failed
within seconds, and the write-back (the verdict Job's end with the runner not ended) records
`Failed;<runId>;<finishedAt>;verdict-unavailable`. No reason token names the cause: the log does. A `Passed` is never written and no
result ConfigMap exists. Provision the Secret before the first run. (Before this behaviour the volume was required: the pod sat in
`ContainerCreating` with `FailedMount` and nothing was written until the Job's hard deadline.)

The verdict Job's own hard deadline is derived, not the runner's: the longer of the observation window
(`verdict.startAfterSeconds + observationSeconds + settleSeconds`) and the runner's budgets (two pulls, the collector, the install), plus
`attempts x (callTimeoutSeconds + retrySeconds)` and `verdict.jobGraceSeconds`, never more than `activeDeadlineSeconds + jobGraceSeconds`
(1425 seconds with the defaults, not 3000). It ends a verdict Job that is stuck for any other reason.

**How it knows the blueprint is host-metered, and what it declares.** The request-stamp policy stamps, from the blueprint's
record, `krateo.io/chart-metering` (`adapter`, or `host` when the record has none or anything else) and
`krateo.io/chart-usage` (the record's `chart.usage`, empty when absent). The validating policy requires both to be the
record's. The run policy copies them to the run namespace (`krateo.io/chart-metering`) and to the Jobs' env (`METERING`,
`DECLARED`); the runner records both in its descriptor. `DECLARED` is a JSON array of `{"name","unit","kind"}`, 1 to 200
entries, names `^[a-z0-9._-]{1,128}$`, units `^[A-Za-z0-9._/%{}-]{1,32}$`, kind `gauge`, `capacity` or `counter`; the verdict
Job refuses anything else before a request is made, and an adapter-metered blueprint that declares nothing has no verdict.

**Who can do what.** The account `sandbox-verdict` holds no Secret permission: the Secret `verdict.endpointSecret` is
mounted (read-only, mode 0440; adapter-metered runs only) into its pod, which only the platform can create in `verdict.namespace`. Its two grants are
namespaced: `get` on Jobs in `krateo-sandbox`, and `create` on ConfigMaps in `verdict.namespace`. No tenant, approver or runner
account has any binding there, and there is no `update` or `delete`, so nobody but that account can write a result. The
runner's account, ClusterRole and NetworkPolicy reach nothing in `verdict.namespace`.

**What Kyverno is granted for it.** To generate and read the Jobs, Kyverno's background controller needs Jobs verbs. Before real
mode that is the rule `batch/jobs get, list, watch, create, update, patch, delete` of the aggregated ClusterRole
`krateo-sandbox-kyverno-background`, which is cluster-wide. In real mode that rule is not rendered; instead a namespaced Role
`krateo-sandbox-kyverno-jobs` with the same verbs, bound to the background controller by a RoleBinding, exists in `krateo-sandbox`
and in `verdict.namespace`, and nowhere else. The controller therefore cannot create a Job in `krateo-system` or any other namespace.

**Network.** Four NetworkPolicies in `verdict.namespace` select the verdict pods (`krateo.io/sandbox-role: verdict`):
`sandbox-verdict-default-deny` (ingress and egress, no rule), `sandbox-verdict-dns` (cluster DNS pods and `networkPolicy.dnsCIDRs`,
UDP and TCP 53), `sandbox-verdict-apiserver` (`networkPolicy.apiServerCIDRs` on `networkPolicy.apiServerPorts`) and
`sandbox-verdict-clickhouse` (the pods `verdict.clickhouse` selects, on its port, and on the encrypted port with `tls.enabled`). Nothing else is allowed.

### Isolation in real mode

**A service account per run.** The run policy generates `sandbox-runner-<runId>` in `krateo-sandbox` (the Job's pod can only
use an account of its own namespace) and the Job runs as it. Nothing shared remains: in real mode the chart renders neither
the `sandbox-runner` account nor its binding, so the runner of one run holds nothing in another run's namespace. It is
deleted with the run by synchronization. The account is bound twice, by RoleBindings only:

| where | to what | what it allows |
|---|---|---|
| `krateo-sandbox` | Role `sandbox-runner` | `get`, `patch` on pods: to set `krateo.io/sandbox-reason` on its own pod, which the reason guard confines to that pod |
| the run namespace | ClusterRole `krateo-sandbox-runner` (a ClusterRole used through a RoleBinding grants nothing cluster-wide) | install the release and read readiness, in that namespace only |

The ClusterRole's rules (value `runnerRules`): `*` on pods, pods/log, services, endpoints, configmaps, secrets,
serviceaccounts, persistentvolumeclaims and events; `*` on deployments, statefulsets, daemonsets, replicasets, jobs,
cronjobs, horizontalpodautoscalers, poddisruptionbudgets and ingresses; `create`, `get`, `list`, `watch`, `update`,
`patch`, `delete` on roles and rolebindings. Not granted: any verb on `networkpolicies` (the runner cannot delete the run's
`default-deny`), `escalate` or `bind`, `pods/exec`, resourcequotas, limitranges, namespaces, nodes, CRDs, ClusterRoles, and
anything cluster-scoped; the only cluster-scoped call the runner makes is API discovery, which every authenticated identity
may make. Secrets are `*` because Helm stores its release in Secrets of the release's namespace and a chart has its own;
that is confined to the run namespace. Kyverno's background controller is given the verbs to generate the account and
`bind` on Role `sandbox-runner` (and on the ClusterRole), so it binds them without holding what they grant.

**What the account may change on a pod.** A Role cannot name a runner pod (its name is random), so the account holds `get` and
`patch` on every pod of `krateo-sandbox`. The reason guard (`krateo-sandbox-reason`) narrows that at admission: an account named
`sandbox-runner-<runId>` (or the old shared `sandbox-runner`) may only UPDATE a pod whose `krateo.io/sandbox-run-id` label
(before the change) is its own run id, and change nothing but the `krateo.io/sandbox-reason` annotation: not a label (the run-id
label included), another annotation, the spec, the finalizers or the owner references. So the runner of one run can neither touch
the pod of another run nor relabel its own, and cannot create pods there. The refusal is `blueprint-sandbox: a runner may change
the reason of a pod of its own run and nothing else.`

**NetworkPolicies of the run namespace**, on top of `default-deny` (ingress and egress), generated by the run policy:

| policy | selects | allows |
|---|---|---|
| `allow-dns` | every pod | egress to the DNS pods (`networkPolicy.dnsNamespace`, `dnsPodLabels`) and to each `networkPolicy.dnsCIDRs`, on UDP and TCP 53 |
| `allow-same-namespace` | every pod | ingress from and egress to the run's own pods, on any port: the blueprint's components, and its adapter reaching `sandbox-collector` |
| `collector-egress-gateway` | the collector's pods (`app.kubernetes.io/name: opentelemetry-collector`, `app.kubernetes.io/instance: sandbox-collector`) | egress to the telemetry gateway, on TCP of `collector.gatewayEndpoint`'s port (4317) |

The gateway's pods are selected by `collector.gatewayNamespace` and the label `app.kubernetes.io/component:
krateo-otel-gateway`, which otel-collector-gateway publishes as a contract, and by nothing else: never by a Helm release
name, which the chart does not fix.

**The runner's own NetworkPolicy** (`sandbox-runner`, in `krateo-sandbox`). The runner's pod is in `krateo-sandbox`, not in
the run namespace, so the run's `default-deny` does not confine it. The policy selects every pod that carries the run-id
label: no ingress; egress to DNS (as above), to `networkPolicy.apiServerCIDRs` on `networkPolicy.apiServerPorts` (443 and
6443), and TCP 443 to every address except `networkPolicy.egressDenyCIDRs`, which reaches anonymous registries and nothing
in the cluster, the cloud metadata server included; `networkPolicy.allowCIDRs` adds destinations on any TCP port (a test's
plain-HTTP registry).

**The LoadBalancer addresses of the cluster** (`networkPolicy.denyLoadBalancerAddresses`, default true in real mode). A static
deny list cannot name the public LoadBalancer addresses a cluster assigns dynamically (one set per tenant, plus the platform's
own gateway), so a test could reach a tenant's public endpoint on TCP 443. A NetworkPolicy `except` narrows only the `ipBlock`
it sits in and rules add up, so the addresses have to be in the same `0.0.0.0/0` block as the allow. The chart therefore does
not render the 443 rule in `sandbox-runner`; the GeneratingPolicy `krateo-sandbox-runner-egress` (fed by the MutatingPolicy below) generates it as its own
NetworkPolicy, `sandbox-runner-egress` (same pod selector, egress only): TCP 443 to `0.0.0.0/0` except `egressDenyCIDRs`, then
every IPv4 `status.loadBalancer.ingress[].ip` of every Service of type LoadBalancer in the cluster as a `/32`, sorted and
without duplicates. DNS, the API server and `allowCIDRs` stay in `sandbox-runner`; moving them was not needed, and two
NetworkPolicies that select the same pods are the union of their rules.

* *What triggers it.* A generated object is bound to the trigger that first generated it: only that trigger's events update it
  (measured on Kyverno 1.19.2: a second Service's events ran and changed nothing), so Services cannot be the generating policy's
  triggers. It has one, the ConfigMap `sandbox-runner-egress-deny` in the sandbox namespace, which carries `egressDenyCIDRs` (a
  change of values is an update of it) and is where `generateExisting` builds the first copy. A second policy, the
  MutatingPolicy `krateo-sandbox-runner-egress-trigger` (`mutateExisting`), moves every Service event onto that ConfigMap: a
  LoadBalancer Service created, updated (its status, where the address is set, is matched as `services/status`), deleted, or
  changed to another type sets the annotation `krateo.io/lb-addresses` on it to the cluster's sorted, comma-joined LoadBalancer
  IPs. The value is the content, not a counter or a clock, so an event that changes no address changes nothing. The chart does not render that annotation (the ConfigMap carries `krateo.io/trigger-for`, its own, so an annotations map always exists for the patch): a rendered empty value was reset on the live object by every Helm upgrade, and the composition controller runs one at each reconcile. An upgrade from a chart that did render it removes the key once; the next Service event writes it back, and nothing reads it in between, because the NetworkPolicy is built from the Services themselves. Each update of the ConfigMap rebuilds the
  whole NetworkPolicy from a fresh list of every Service, so nothing is incremental. `synchronize` is off: the NetworkPolicy is
  applied server-side to the same object. It is not itself a trigger: a deleted or edited copy is rebuilt at the next Service
  event or values change, and until then the gate below refuses runs on it.
* *What it grants.* The background controller gets a namespaced Role for NetworkPolicies and ConfigMaps in the sandbox namespace
  (writes to ConfigMaps only on `sandbox-runner-egress-deny`, by name), and (with `rbac.aggregateToKyverno`) a read of Services
  cluster-wide.
* *Fail closed.* Rules add up, so with the generated NetworkPolicy missing the runner has no TCP 443 egress at all, never more.
  What could be wrong is a stale one. `krateo-sandbox-run` starts no run (no run namespace, no Job; the request is made again)
  unless `sandbox-runner-egress` exists and its `0.0.0.0/0` block excepts every CIDR of the ConfigMap's data and every
  LoadBalancer IP the Services have at that moment (read from the Services, not from the annotation, so a late or missed
  mutation cannot let a run start on a stale list). There is no sleep or retry in the flow.
* *Bounded window.* From the moment an address appears in a Service's status to the moment both policies have run (two hops of the background
  controller's queue, normally seconds), a run that is already going can reach that address on TCP 443; a run that has not
  started is held back by the gate. The NetworkPolicy is the runner's own, shared by every run, so the update covers the runs that are going as soon as it lands.
* *Only IPs.* A LoadBalancer that publishes a `hostname` (some clouds do) cannot be put in an `ipBlock`: only IP ingress is
  covered, and IPv6 ingress is skipped because the block is IPv4. Cluster-internal ranges stay in `egressDenyCIDRs`.
* *Off.* `denyLoadBalancerAddresses: false` renders the static 443 rule in `sandbox-runner` as before, and none of the above. A
  `sandbox-runner-egress` the policy generated earlier is not deleted by the chart; delete it by hand.

A cluster whose DNS is answered by a node-local cache (GKE with NodeLocal DNSCache, for one) must set `networkPolicy.dnsCIDRs` to the DNS service address and the cache's link-local address, or no pod of a run resolves a name.

Every address is a value and none has a default, because the right ranges are the cluster's. `egressDenyCIDRs`
is required, and so is `apiServerCIDRs` unless `apiServerEgress` is `port`: in real mode the chart refuses to render without them (the egress deny list must name the
private ranges, the link-local range that holds the metadata server, and the cluster's pod, service and node ranges).
`dnsCIDRs` is for clusters where a node-local DNS cache answers on the node and the pod selector alone breaks DNS.

`networkPolicy.apiServerEgress` chooses how the API server is named, and the choice is explicit. `address` (default): `apiServerCIDRs` on
`apiServerPorts`, and the chart refuses to render with an empty list. `port`: where the API server address is on every node (a Cilium
cluster) a NetworkPolicy `ipBlock` never selects it and any rule that names the address blocks the API server, so the runner's and the
verdict Job's rule is `apiServerPorts` alone with no destination. `apiServerPorts` must then be set to the API server's own port without
443 (the default ports list 443, so they must be set explicitly), `apiServerCIDRs` must be empty (both at once is refused), and 443 is
refused because a port without an address would open every HTTPS destination.

A blueprint that ships its own NetworkPolicy is refused up front (`preflight:networkpolicy:<name>`) and the runner could not
create one anyway.

### Inputs

Every input is platform-set, as container env of the generated Job, computed from the same stamped request that
stamps the namespace. The runner trusts nothing else, and refuses to start (exit 2, no reason) if one is missing or
malformed.

| env | value |
|---|---|
| `RUN_ID`, `RUN_NAMESPACE` | `r<12 hex>`, `<runNamespacePrefix>r<12 hex>` |
| `BLUEPRINT` | the record name; also the Helm release name |
| `CHART_URL`, `CHART_VERSION`, `CHART_DIGEST` | the request's stamped `krateo.io/chart-url`, `chart-version`, `chart-digest`; the URL is `oci://` or `https://` (never `http://`), and the digest is the OCI manifest digest for the first, the sha256 of the `.tgz` (the record's `chart.archiveDigest`) for the second |
| `POD`, `POD_NAMESPACE` | downward API: the pod to annotate |
| `COLLECTOR_CHART`, `COLLECTOR_VERSION`, `COLLECTOR_DIGEST` | values `collector.chart`, `version`, `digest`; the collector is pulled by digest and the runner refuses a digest that is not `sha256:` plus 64 hex |
| `GATEWAY_ENDPOINT` | value `collector.gatewayEndpoint` |
| `SANDBOX_DEADLINE` | RFC 3339 UTC: the request's creation plus `verdict.startAfterSeconds` plus `verdict.observationSeconds` |
| `SETTLE_SECONDS`, `PULL_TIMEOUT`, `INSTALL_TIMEOUT`, `COLLECTOR_TIMEOUT` | values `verdict.settleSeconds`, `runner.pullTimeoutSeconds`, `installTimeoutSeconds`, `collectorTimeoutSeconds` |
| `PLAIN_HTTP_REGISTRIES` | value `runner.plainHttpRegistries`, a comma list of registry hosts reached over plain HTTP; empty except in a test that runs its own registry |

### Steps

Nothing is written to the cluster before step 4.

1. **Pull by digest, anonymously.** (This is the `oci://` shape; for `https://` see the next paragraph.) The manifest is fetched by the stamped digest and its bytes must hash to it
   (otherwise `preflight:digest-moved`); the chart must be one Helm chart layer, whose bytes must hash to the manifest's
   layer digest (otherwise `preflight:digest-moved`). The version tag is then looked up and must still resolve to the
   same digest (otherwise `preflight:digest-moved`): tenants install by the approved version, so a tag that moved means
   what was tested is not what would be installed. A tag that no longer exists is not drift and is recorded. A
   manifest that is not a single-layer Helm chart (or is not JSON, or has a chart layer outside the size bound) is
   `preflight:not-a-chart`. 404, 401 and 403 are
   `preflight:pull:digest-not-found` (an anonymous client cannot tell a missing package from a private one). A timeout,
   429 or 5xx is retried three times and then ends the run with no reason (`runner-failed`): it says nothing about the chart.
   **A Helm repository chart** (`https://<repository>/<chart>`) is fetched in this order, and nothing is unpacked before the fourth
   check: (a) `<repository>/index.yaml` is fetched (at most 32 MiB) and the entry for the chart and version is located (none:
   `preflight:pull:digest-not-found`); (b) the entry's `digest` (bare hex, or with a `sha256:` prefix, any case) must equal the pin,
   otherwise `preflight:digest-moved` naming both; (c) the entry's first `urls` item is resolved against the repository URL when
   relative and downloaded (at most 64 MiB, 60 s a request; only `https` is followed, a redirect or an absolute `http://` url is
   refused); (d) the sha256 of the downloaded bytes must equal the pin, otherwise `preflight:digest-moved` with the expected and the
   actual digest. The pin is authoritative: the index digest is only cross-checked, never trusted alone. No credential is ever sent;
   a 401 or 403 is `preflight:pull:digest-not-found` with an error saying private Helm repositories are not supported yet. The
   runner's egress is TCP 443 only, so a repository or archive host on another port is not reachable.
2. **Identity, values, render, classify.** `Chart.yaml` must name the last segment of the URL, at the stamped version,
   (`preflight:name-mismatch`; the token means only that, so a reader of it knows it is the registered name or version that
   is wrong), and be an application chart, not a library chart (`preflight:not-a-chart`, which is also what an archive that
   does not load as a Helm chart, or has no `Chart.yaml`, is; it is checked first). The values are the chart's `values.yaml` under its
   optional `sandbox-values.yaml` (at most 64 KiB; the rule is `blueprint-sandbox-runner/contract/sandbox-values.json`, which the runner embeds and other services read at a release tag), plus `global.compositionId` set to the run id, which no chart may
   choose. A failure is `preflight:sandbox-values:<why>`: `not-yaml`, `not-a-map`, `oversize`, or `schema` (the merged
   values fail `values.schema.json`, including the chart's own defaults with no `sandbox-values.yaml`). The chart is
   rendered with the Helm engine against the live API (capabilities, and `lookup` under the runner's own namespaced
   credentials); a render error is `install:helm-failed`. Every rendered object, hooks and the `crds/` directory
   included, is classified from API discovery, and the first offender in sorted order (kind, namespace, name) is
   refused:
   * a cluster-scoped object, or anything in `crds/`: `preflight:cluster-scoped:<kind>/<name>`
   * a namespaced object whose namespace is set to another one: `preflight:foreign-namespace:<kind>/<namespace>/<name>`
   * a `NetworkPolicy`: `preflight:networkpolicy:<name>`. The runner has no NetworkPolicy verbs by design (it must not
     be able to delete the run's `default-deny`), so a blueprint that ships one is refused up front, with this reason,
     instead of failing half way through an install. A blueprint that needs one is not testable in the sandbox yet.

   Every image the pod templates reference is also looked up anonymously. That is advisory: an unresolvable image is
   logged and listed in the descriptor, never refused, because an anonymous client cannot see a private registry a node
   can pull from. Private images are not supported: no credential is copied into a run namespace, and such a pod fails in
   step 4 as `install:not-ready:<kind>/<name>`.
3. **The per-run collector.** The pinned otel-collector-daemonset chart is pulled by digest, checked the same way,
   and installed as release `sandbox-collector` with the platform's values: `mode: deployment`,
   `priorityClassName: ""`, `fullnameOverride: sandbox-collector`, `extraEnvs: []` (its defaults read a Secret the run
   cannot have), the `logsCollection`, `hostMetrics`, `kubeletMetrics` and `kubernetesAttributes` presets off,
   `clusterRole.create: false`, and `krateoGateway` with `forwardOnly: true`, the gateway endpoint and the run id. Its
   rendered objects go through the same classification, so a pin that starts rendering a ClusterRole fails as
   `preflight:cluster-scoped:clusterrole/sandbox-collector`, naming the culprit. It is installed before the blueprint so
   its endpoint exists when the blueprint's adapter starts. Failure: `install:helm-failed`, or
   `install:not-ready:deployment/sandbox-collector` if the Deployment is not available within `COLLECTOR_TIMEOUT`.
4. **Install the blueprint.** A server dry run first, then `helm install` into the run namespace with `SkipCRDs`, no
   wait, and hooks waited for by Helm; a failure is `install:helm-failed` (this is where Pod Security `baseline`, the
   quota, and a kind whose CRD is not installed refuse a chart). Then readiness, below, within `INSTALL_TIMEOUT`;
   the first object not ready, sorted by `<kind>/<name>`, is `install:not-ready:<kind>/<name>`. A pod stuck in
   `ErrImagePull` or `ImagePullBackOff` for over 60 seconds fails its workload at once.
5. **The descriptor.** One JSON document, schema 1, in ConfigMap `sandbox-descriptor` of the run namespace and in one
   `DESCRIPTOR` log line: the chart (pulled manifest and layer digests, what the tag resolved to), the collector pin,
   the sha256 of the merged values and whether `sandbox-values.yaml` was present, the objects, what was not waited for,
   the workloads and when they were ready, the image references with what the anonymous lookup resolved, and the image
   ids the kubelet reports running. It is informational, dies with the namespace and is never read by the result.
   It is readable until the teardown (`teardownSchedule`), a window of about a minute after the result is written.
6. **Hold.** The Job is kept alive until `SANDBOX_DEADLINE` plus `SETTLE_SECONDS`, because the platform's telemetry
   verdict does not exist before the end of the window and the write-back fires on the Job's end. Every 10 seconds the
   runner re-checks readiness; a workload not ready for over 60 seconds, continuously, fails the run
   `install:not-ready:<kind>/<name>`.
7. **Exit 0.** The runner never learns a verdict.

Exit codes: 0 the run held to the end, 1 a failure with a reason (the runner first sets `krateo.io/sandbox-reason` on its
own pod, the same annotation the stub uses and the same guard protects), 2 an internal error with no reason (the write-back
then records `runner-failed`). The runner builds every token through one function that lowercases, maps any character
outside `[a-z0-9:._/,-]` to `.`, cuts to 121 characters and makes the first character alphanumeric, and a property test
checks that no input can produce a token the platform would call `reason-malformed`.

### The contract check

Only for a stamped run (`CONTRACT_VERSION=v2`; any other run behaves exactly as above). Two things change in step 4:

* **A refusal by the contract policy.** The chart renders its descriptor ConfigMap (`<release>-blueprint-descriptor`,
  labelled `krateo.io/blueprint-descriptor: "true"`), the `blueprint-contract` chart's sandbox policy
  (`krateo-blueprint-descriptor-sandbox`, Deny, selecting the contract stamp) checks it with the rules of
  [blueprint-contract](./blueprint-contract.md), and Kyverno refuses it. The refusal reaches the runner as the failure
  of the server dry run or of `helm install` (the policy sees the dry run too). The runner reads the rule id out of the
  message (every message is `blueprint-contract[<id>]: ...`) and reports `install:contract:<id>`. A message that names no id
  the runner knows, or a refusal by that policy with no id in it, is `install:contract:unknown`; any other install failure
  stays `install:helm-failed`. Only the first id in a message is reported. The runner's list of ids is tested against the
  chart's rules, so a rule added there and not here fails a test instead of reporting `unknown`.
* **The descriptor must exist.** The runner installs the blueprint as the Helm release named after the blueprint, so a
  conforming chart renders `<blueprint>-blueprint-descriptor`. Right after a successful install, before readiness, the runner
  lists the ConfigMaps of the run namespace labelled `krateo.io/blueprint-descriptor=true`: more than one is
  `install:contract:descriptor-count`; none named `<blueprint>-blueprint-descriptor` is `install:contract:descriptor-missing`.
  A policy cannot see what is absent, so this is the runner's job. The runner needs no new permission: its role already lists ConfigMaps of the run namespace.

A stamped run that gets past both and then passes writes `tested-contract: v2` (see [The result](#the-result)).

### What ready means

| kind | ready when |
|---|---|
| Deployment | `observedGeneration >= generation`, `Available`, `availableReplicas >= replicas`, no `ProgressDeadlineExceeded` (that one is final) |
| StatefulSet | `readyReplicas` and `updatedReplicas` equal `replicas` |
| DaemonSet | `numberReady` equals `desiredNumberScheduled` (none desired counts as ready) |
| Job | `Complete` (`Failed` is final) |
| CronJob | it exists |
| PersistentVolumeClaim | `Bound`, or a pod that mounts it is scheduled and no longer `Pending` (the runner may not read StorageClasses, so the test is the consumer, not the binding mode) |
| bare Pod | `Ready` or `Succeeded` |
| any other kind | its `Ready` condition is `True`; a kind with no `Ready` condition is not waited for and is listed as `unwaited` in the descriptor |

Services, Ingresses, ConfigMaps, Secrets, ServiceAccounts, Roles, RoleBindings and the like are not waited for. Helm's own
`--wait` is not used: its failure does not name the workload, and the reason must.

### What it means for a blueprint

* A blueprint chart may ship `sandbox-values.yaml` at its root. It is the values the sandbox installs with, so a chart
  whose defaults need a real database, a domain or a credential gives the sandbox stand-ins there.
* The chart must create only namespaced objects in the release namespace, and no NetworkPolicy. A blueprint that
  creates a CRD, a ClusterRole or a Namespace cannot pass this test.
* A telemetry adapter reaches the collector at `http://sandbox-collector:4318` (HTTP) or `sandbox-collector:4317` (gRPC).
  Nothing injects that: the chart's own `sandbox-values.yaml` sets it.
* Every image must be pullable anonymously.
* A blueprint metered `host`, which has no adapter and declares no telemetry, is tested for install and readiness only,
  and its pass is recorded as `Passed (install-only)`. That is the telemetry verdict's job, a later layer; the runner has
  no part in it.

### The image

`blueprint-sandbox-runner/` is a Go module that builds one static binary (Helm SDK, go-containerregistry for the
anonymous digest pull) on a distroless non-root base, user 100, with no shell. `ghcr.io/krateo-blueprints/blueprint-sandbox-runner:<X.Y.Z>`
is built by the organisation's shared `component-image-build` workflow, for `linux/amd64` and `linux/arm64`, with the release tag as
its tag. On a pull request the workflow `blueprint-sandbox-runner` runs the unit tests and builds the image without
pushing. On a release tag, the `image` job of `release.yaml` runs before `release-oci` (see [release](./release.md)); the
chart's Job takes its image from `.Chart.Version`, so a chart is always published with the image of its own version.
The pod runs with a read-only root filesystem and an emptyDir at `/tmp`, requests 100m and 128Mi, limits 1 CPU and 512Mi.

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
| the runner Job's script (ConfigMap `sandbox-runner-stub`): sleeps, sets `krateo.io/sandbox-reason` on its own pod, exits; a blueprint named `*-fail` exits 1 with `install:helm-failed`, `*-badreason` exits 1 with a malformed reason, `*-hang` sleeps past the deadline | the runner image: pull at the chart digest, preflight, install into the run namespace, readiness, descriptor. It exists (`runner.mode: real`, see [Runner](#runner)) and is proven live on kind for install-only and adapter-metered runs, a never-Ready failure and a preflight refusal (`hack/kind-l3.sh`); the stub stays the default because real mode needs cluster-specific values |
| the verdict: ConfigMap `sandbox-stub-verdict` (`verdict: pass` or `fail`, value `stubVerdict`), read by the variable **`verdictInput`** of the write-back policy | the platform's telemetry verdict of the run, written by the verdict Job. In `runner.mode: real` the variable reads ConfigMap `sandbox-verdict-<runId>` instead. **That variable, and only it, is the seam.** |
| the default `default-deny` NetworkPolicy alone, and the shared `sandbox-runner` service account | in `runner.mode: real`: the allow rules (DNS, the run's own pods, the telemetry collector), the runner's own NetworkPolicy and a service account per run, see [Isolation in real mode](#isolation-in-real-mode) |

Not in the stub layer, and not claimed: the telemetry path, the `krateo.blueprint` stamp the gateway reads from the
namespace (the annotation is stamped; the gateway reads it once it is installed), the CompositionDefinition conformance
stage. Installing the blueprint, cluster-scoped object classification and `sandbox-values.yaml` are the runner's, see
[Runner](#runner).

### The per-run collector

With `runner.mode: stub` this chart deploys no collector. The real runner installs the per-run `sandbox-collector` (the
otel-collector-daemonset chart in `mode: deployment`); from otel-collector-daemonset 0.1.45 the install must set
`opentelemetry-collector.priorityClassName: ""`, or the render fails naming that value (0.1.44 is retracted). The runner
sets it, see [Runner](#runner).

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
* `go test ./...` in `blueprint-sandbox-runner/` (workflow `blueprint-sandbox-runner`): every runner step and every
  reason, table-driven, against a fake registry (digest never pushed, 401, 403, other bytes served for a digest, other
  layer bytes, a re-pushed tag, a missing tag, transient faults), fake discovery, fake clients and a fake clock; and the
  property test of the token builder.
* `blueprint-sandbox/hack/kyverno-test.sh`: the Kyverno CLI (v1.19.2) against the policies as rendered, one case per
  outcome (the contract stamp on the request and on the run namespace, the guard refusing a forged stamp, `tested-contract` in the write-back patch for a pass, a failure, an unstamped run, and the four transitions of the key: stamped pass and fail, and an unstamped run removing `v2` or `""` or finding the key absent), the denial messages compared byte for byte, the objects generated for a run and the patch the write-back
  makes compared field by field. The CLI cannot express the `jobs/status` trigger, so for the CLI only one line of the
  write-back, `resources: [jobs/status]`, is rendered as `resources: [jobs]` (the script checks that it is the only
  difference); the trigger is proven live.
* `go test` of the verdict client against a fake endpoint (every refusal: status, echo, pending, two rows, a pass with
  reasons, timeouts, a login that never appears in an error or a result) and, in the job `verdict-fixture`, against the
  platform's ClickHouse fixture (`krateo-platformops/observability`, `tests/fixtures/sandbox-verdict-clickhouse`, pinned by commit):
  the real handler answers pending before the deadline, pass after it, fail with reason words for a run with no rows, and
  refuses a wrong password.
* `blueprint-sandbox/hack/kind-l1.sh`: a disposable local kind cluster, Kyverno 3.9.2 and blueprint-rollout 0.2.89 from
  the registry (the contract cases below use the rollout chart of this repository's revision): RBAC, refusals, a concurrent second request, the stamps, forged stamps, forged reasons (refused for every identity but the runner on its own pod), the write-back admitted by the
  rollout guard, failures, the deadline, teardown, the TTL on its own. It creates and deletes the cluster itself. CI runs it as the job `blueprint-sandbox-live` (it is not run on a developer machine).
* `blueprint-sandbox/hack/kind-l2.sh`: the verdict path of real mode on kind, with a stand-in runner image whose `/runner` ends at
  once and the real `/verdict`: the narrow Kyverno grants, the verdict Job, the platform's ClickHouse fixture, the write-back.
  CI job `blueprint-sandbox-verdict-live`.
* `blueprint-sandbox/hack/kind-egress.sh`: the runner's deny list on kind (Kyverno 3.9.2, blueprint-rollout, this chart in real
  mode, no runner image): the generated NetworkPolicy, a LoadBalancer Service whose status is set through the status
  subresource, a second address, a hostname-only ingress, a type change, a delete, a deletion of the
  NetworkPolicy, a change of values, the run gate, and a planted control (policy deleted, address absent). It proves the object,
  not the traffic: kind's default CNI enforces no NetworkPolicy. CI job `blueprint-sandbox-egress-kind`.
* `blueprint-sandbox/hack/kind-typed.sh`: the typed test values, live (written, NOT YET RUN: it is not part of CI until it has been run once).
  Kyverno 3.9.2, `blueprint-rollout` and this chart from the tree, both with `valuesGuard.enabled`, this chart in real mode with no runner image
  pulled (nothing in it needs a verdict). It proves what the Kyverno CLI cannot, with the real `hash.sha256` and `yaml.parse` of the admission
  controller: the 4800-byte boundary, a document that does not parse (the evaluator's own text, no code of ours), the step-up refusal, the names an
  approver may create under the real RBAC, the overwrite of a forged stamp, the generated copy and the run namespace's stamp and that it cannot be
  changed, the reason guard letting the run's own account report the chart hash on its own pod and nothing else, the platform-only keys, rule 18b
  (the platform's identity writes the tested key a verdict would write; an approval after a values change is refused, after the matching pass
  accepted) and the marker (present, undeletable by an approver, gone when the feature is switched off). What it does NOT cover: the runner
  reading the copy (`typed-missing`, `typed-schema`; covered by the runner's own Go tests and by `kind-l3.sh` once that gains a typed run) and the
  write-back of the two keys from a real verdict (proved by the CLI cases of `typed-cases.json`, not live).
* `blueprint-sandbox/hack/kind-l3.sh`: the REAL runner, live.
  Step 14 is the Helm-repository pin shape: an nginx pod serves three repositories over HTTPS on 443 (a certificate signed by a throwaway CA
  generated in the run), `rpass` (a good chart: `Passed (install-only)`, the archive digest verified), `rtamper` (the served `.tgz` altered after
  the index was written: `preflight:digest-moved`, the runner's log names the actual and the pinned digest) and `rbadidx` (the index's digest is
  not the pin: `preflight:digest-moved`, and the repository's access log shows the archive was never requested), plus a record that mixes the
  shapes, refused by the record guard. The runner's trust is not relaxed: the throwaway CA is appended to the CA bundle of a local copy of the
  runner image (never pushed), so there is no runner option, variable or chart value to leave on in production. The runner image is built in CI from
  `blueprint-sandbox-runner/Dockerfile` (loaded into kind, never pushed) and installs real test charts that a `registry:2` pod
  serves by digest, with the per-run collector pulled by its pinned digest from ghcr.io, the ClickHouse fixture and the
  verdict Job. Four runs go at once and each result is read from the rollout ConfigMap: a host-metered chart whose
  Deployment becomes Ready (`Passed (install-only)`), an adapter-metered chart with its rows planted in ClickHouse
  (`Passed`), a chart whose Deployment's image can never be pulled (`Failed;..;install:not-ready:deployment/<name>`) and a chart
  with a ClusterRole (`Failed;..;preflight:cluster-scoped:clusterrole/<name>`, with nothing written to the run namespace).
  Each `tested-digest` is the chart's digest; the descriptor shows the digest pulled, the tag resolving to it and the Deployment
  ready; after every result the run namespace, the runner and verdict Jobs, the runner pod and everything the chart installed are
  gone. CI job `real-runner-live` (workflow `blueprint-sandbox-runner-live`, on changes to `blueprint-sandbox/` or
  `blueprint-sandbox-runner/`). The first adapter-metered case proves the verdict Job's call and the write-back against the real
  handler with planted rows. The second runs the repository's `contract-fixture-metered` chart, whose emitter sends the declared
  usage metric and a health row over OTLP to the per-run collector: the collector forwards to a stand-in gateway (an OpenTelemetry
  Collector named `krateo-otel-gateway` in `krateo-system`, which stamps the blueprint and inserts into the ClickHouse fixture), nothing is
  planted, and the run ends `Passed` with the rows found in ClickHouse under the run id. The platform's own gateway chart is not
  in that cluster. A last case deletes the
  verdict endpoint Secret and shows the behaviour above: an adapter-metered run fails within seconds (`verdict-unavailable`, the log names the
  Secret, never `Passed`), a host-metered run passes install-only with no Secret volume, and both are torn down.
  The same script installs blueprint-rollout and blueprint-contract from the working tree and runs three blueprints that opted in with
  `contract.version: v2`, through the real runner and Kyverno's refusal: a descriptor with no ticketing queue
  (`Failed;..;install:contract:ticketing-queue`, `tested-contract` empty), a conforming descriptor (`Passed (install-only)`,
  `tested-contract: v2`, same write) and a chart that renders no descriptor (`install:contract:descriptor-missing`); a blueprint that
  has not opted in has no `tested-contract`.
