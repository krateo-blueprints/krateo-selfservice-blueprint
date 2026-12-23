---
type: Decision
title: Blueprint contract (check a blueprint's descriptor, and that a registered blueprint has a valid one)
description: How the platform keeps blueprints honest against the blueprint contract with three Kyverno ValidatingPolicies: a descriptor check in Audit, the same check in Deny inside the sandbox, and a registration check. Carrier, rules and their ids, the sandbox proof, Audit default, Kyverno grants, and what is and is not proven.
tags: [descriptor, contract, registration, admission, kyverno, platform, validation]
timestamp: 2026-12-08T00:00:00Z
---

# Blueprint contract

A blueprint declares a **contract** (identity, role mapping, capabilities, usage metrics, health, ticketing, ...) in
its chart values, and the platform adds its own choices on top: together they are the blueprint's **descriptor**. This
chart, `blueprint-contract`, is a **platform singleton**, installed once on the parent. It renders three Kyverno
`ValidatingPolicy` objects and no controller:

* `krateo-blueprint-descriptor` checks a descriptor when it is written, anywhere except in a sandbox run namespace
  that opted in, and only reports (Audit by default) ([Descriptor](#descriptor)).
* `krateo-blueprint-descriptor-sandbox` is the same check, rendered from the same rules, in **Deny**, in the run
  namespaces of the [blueprint sandbox](./blueprint-sandbox.md) that carry the contract stamp. This is where the contract is
  **proven**, against the descriptor the chart really renders ([Proven in the sandbox](#proven-in-the-sandbox)).
* `krateo-blueprint-contract-registration` checks that a registered blueprint, a `CompositionDefinition`, has a
  record naming the chart it installs ([Registration](#registration)). It asks nothing about the contract.

They complement, and do not replace, the guards in [blueprint-rollout](./blueprint-rollout.md): those decide who may
move a blueprint's record and stage; these decide whether the contract itself is well formed.

## The flow

A blueprint **opts in** by `contract.version: "v2"` on its record (the record key is checked by rule 26 of the
[record guard](./blueprint-rollout.md#the-record-and-its-guard)). A record without the key is not opted in, and nothing
below applies to it.

1. An approver starts the sandbox test. The sandbox's request-stamp policy copies the opt-in to the request, and its run
   policy puts the label `krateo.io/contract-version: v2` on the run namespace. The label is the **stamp**; the sandbox's
   namespace guard makes it platform-only, so nobody can add it to a namespace or take it off a run.
2. The runner installs the blueprint chart into that namespace. The chart renders its descriptor ConfigMap, and
   `krateo-blueprint-descriptor-sandbox` Denies it if it breaks a rule. The runner turns the refusal into the reason
   `install:contract:<rule id>`. After a successful install it also checks that exactly one descriptor exists.
3. When the run ends, the platform writes `<name>.tested-contract` next to `last-test` and `tested-digest` in the rollout
   ConfigMap (see [the key](#the-tested-contract-key)).
4. **Approve is the only place the proof is enforced.** Approving the record of an opted-in blueprint needs
   `tested-contract` `v2` (rule 18 of the record guard). Nothing else refuses on it: the registration policy does not read
   the key.

Nothing outside the sandbox needs to read the descriptor again: the proof is what the sandbox recorded for the digest that
was approved.

### The `tested-contract` key

`<name>.tested-contract` in the rollout ConfigMap means "the contract is proven **for `<name>.tested-digest`**". It is
written only by the platform, in the same patch as `last-test` and `tested-digest`, and only for a run that carried the
stamp; a run without the stamp removes the key if it is there (a real deletion, nothing when it is already absent):

| value | meaning |
|---|---|
| absent | the latest run was not contract-stamped, or the blueprint was never tested |
| `""` (the empty string) | the latest run was stamped and failed, for any reason; the reason is in `last-test`, written by the same run |
| `v2` | the last stamped run passed (`Passed` or `Passed (install-only)`), for `tested-digest` |

The key is not tied to a digest by itself, so a reader (the portal) must treat it as proven only when `tested-digest`
equals the digest it is asking about, normally the approved digest. Rule 18 does exactly that, because it already requires
`tested-digest` to equal `approved.digest`.

**Opting in after an approval.** Setting `contract.version` on an approved record needs no re-approval (rule 26), and no
policy refuses anything for it: the exposed version, and every update of its `CompositionDefinition`, stay as they were.
The proof can be collected either by running the sandbox test again on the same approved digest, which writes
`tested-contract: v2` for that digest with no new approval (the bytes are the same), or at the next version's test and
approval. A failed re-test of an approved version writes `Failed` and sets `tested-contract` to `""`, and does not touch the
current approval or what is exposed: rule 18 applies only when an approval is being written.

## Descriptor

### The carrier

A descriptor is a ConfigMap named `<blueprint name>-blueprint-descriptor`, labelled `krateo.io/blueprint-descriptor: "true"`
(the label key is the value `descriptor.label`), whose data key `blueprintContract.yaml` holds the blueprint's contract
stanza as YAML: `version`, `blueprint`, `identity`, and so on, the document a blueprint chart publishes with
`toYaml .Values.blueprintContract`. A ConfigMap without the label is never evaluated. The policy is namespace-agnostic:
where descriptors live is decided by who may write them. The CEL parses the YAML with `yaml.parse` (Kyverno 1.19.2).

### Rules

Each rule is one validation with one message. Every validation is evaluated, so a write that breaks several reports
several; the first is the one a CLI client shows.

| rule | what it requires |
|---|---|
| parse | `blueprintContract.yaml` is present and is one non-empty YAML mapping. Malformed YAML is an evaluation **error**, not a rule failure (see below). |
| version | the contract `version` is `v2` |
| sections | every section is present: `version`, `blueprint`, `identity`, `roleMapping`, `capabilities`, `sso`, `usage`, `health`, `tagging`, `ticketing` |
| roles | `roleMapping` has an entry; each has a `nativeRole` and a `cmpRole` that is one of the six predefined roles (`org-admin`, `tenant-admin`, `operator`, `read-only`, `auditor`, `tenant-reader`) or the name of a capability the same descriptor declares |
| caps | `capabilities` has an entry; a capability's `aggregateTo` names only predefined roles (any other name renders a label no role selects, so the capability would silently grant nothing) |
| queue | `ticketing.routing.queue` is set, so no ticket lands unrouted |
| usage | `usage.metrics` has a metric; each `name` is lowercase words joined by `.` or `_`, no name twice; each has a `unit`; `kind` is `gauge`, `counter` or `capacity` |
| health | a health source of type `endpoint` names an `https://` endpoint |

### Rule ids

Every message begins `blueprint-contract[<id>]:` with the id of its rule. An id is stable: it is never reused or renamed (a
new rule gets a new id), and the sandbox runner reads it from a Kyverno refusal to name the reason
`install:contract:<id>`. The runner's own list of ids is tested against `templates/_rules.tpl`, so a rule added there and
missing there fails a test.

| id | rule | message |
|---|---|---|
| `parse` | parse | `blueprint-contract[parse]: blueprintContract.yaml must be present and be one YAML mapping (the contract).` |
| `version-v2` | version | `blueprint-contract[version-v2]: the contract version must be v2.` |
| `sections-missing` | sections | `blueprint-contract[sections-missing]: every contract section must be present: version, blueprint, identity, roleMapping, capabilities, sso, usage, health, tagging, ticketing.` |
| `rolemapping` | roles | `blueprint-contract[rolemapping]: roleMapping needs at least one entry, each with a nativeRole and a cmpRole that is a predefined role (org-admin, tenant-admin, operator, read-only, auditor, tenant-reader) or a capability this descriptor declares.` |
| `capabilities` | caps | `blueprint-contract[capabilities]: capabilities needs at least one entry, and a capability's aggregateTo may name only the predefined roles (org-admin, tenant-admin, operator, read-only, auditor, tenant-reader).` |
| `ticketing-queue` | queue | `blueprint-contract[ticketing-queue]: ticketing.routing.queue is required, so that no ticket lands unrouted.` |
| `usage-metrics` | usage | `blueprint-contract[usage-metrics]: usage.metrics needs at least one metric; each has a unique lowercase name (words joined by . or _), a unit, and a kind of gauge, counter or capacity.` |
| `health-https` | health | `blueprint-contract[health-https]: a health source of type endpoint needs an https:// endpoint.` |
| `ticketing-queue-annotation` | queue annotation | `blueprint-contract[ticketing-queue-annotation]: ...` One of four messages: the annotation `krateo.io/ticketing-queue` must equal `ticketing.routing.queue`; is set but the field is not; must be 1 to 63 characters of a-z, 0-9, _ or -; or (only with `descriptor.queueAnnotationRequired: true`) the field is set but the annotation is missing. |

A descriptor that breaks several rules is refused with all their messages; the runner reports the first id in the
message. Malformed YAML is an evaluation error with no id: in the sandbox it becomes `install:contract:unknown`: the contract was refused for a reason the platform could not classify. A platform operator can read the reason in the test run's log.

v1 carriers (`<name>-service-descriptor`, label `krateo.io/service-descriptor`, key `serviceContract.yaml`) are not evaluated: this chart neither admits nor refuses them, so a v1 blueprint stays readable during the migration window.

The messages are listed in `blueprint-contract/tests/kyverno/cases.json` and compared byte for byte by the tests.

**What the policy does not check.** The full contract schema (every field's type, pattern and `additionalProperties`)
is the job of the pre-flight that produces the document; CEL states the structural and cross-reference rules above and
no more. A descriptor that passes here can still fail the full schema.

## Proven in the sandbox

`krateo-blueprint-descriptor-sandbox` is rendered from the same `templates/_rules.tpl` as the Audit policy, with
`validationActions: [Deny]` and `failurePolicy: Fail`, and is on by default (`sandbox.enforce: true`). Its webhook scope is
the labelled descriptor ConfigMaps (`descriptor.label`) in namespaces labelled `krateo.io/contract-version: v2`, so Kyverno
is called for nothing else, and with Kyverno down only a descriptor in a stamped run namespace is refused. It reads nothing
from the cluster, so it needs no grant, and it has no background scan: a run namespace lives for the length of a test. The
Audit policy excludes stamped namespaces (`namespaceSelector` on `krateo.io/contract-version NotIn [v2]`, which still
checks a namespace carrying the label with another value or none), so a descriptor in a run namespace is judged once, by the
sandbox policy. With `sandbox.enforce: false` neither the sandbox policy nor the exclusion is rendered.

The test script fails if the rules of the two renders differ, if the sandbox policy is not Deny with `failurePolicy Fail`,
or if `Deny` changes anything but the action and failure policy.

What the policy cannot see is a descriptor that is not there. The runner covers that after a successful install in a
stamped run: it lists the ConfigMaps of the run namespace labelled `krateo.io/blueprint-descriptor=true`; more than one is
`install:contract:descriptor-count`, and none named `<blueprint>-blueprint-descriptor` (the release is named after the
blueprint) is `install:contract:descriptor-missing`. See [the contract check](./blueprint-sandbox.md#the-contract-check) in
the sandbox doc for the reasons and for `tested-contract`.

## Registration

A blueprint is a `CompositionDefinition` labelled `krateo.io/blueprint-contract: "true"`. A `CompositionDefinition`
without the label is not evaluated. `krateo-blueprint-contract-registration` reads the record itself, on CREATE and
UPDATE of `compositiondefinitions` in `core.krateo.io` and in background scans, so there is no attestation to write or
forge. It no longer reads or checks the descriptor: the descriptor is proven in the sandbox (above), where the chart is
actually rendered, and the proof is enforced at Approve, not here.

The policy checks one thing, the **record**: ConfigMap `<record.prefix><name>` in `record.namespace` (defaults `blueprint-record-` and
   `krateo-blueprint-records`, the [blueprint-rollout](./blueprint-rollout.md) record). The record's `chart.url` and
   `chart.version` must equal the chart the CompositionDefinition installs: `spec.chart.url` (joined with
   `spec.chart.repo` when the CompositionDefinition splits them, a trailing `/` ignored) and `spec.chart.version`. The
   contract names no chart, so the record is what ties a blueprint to one.

Only the record is checked; the opt-in plays no part here. The refusals, each one message:

```text
blueprint-contract: the blueprint record <record namespace>/<prefix><name> does not exist.
blueprint-contract: the record names chart <record chart.url>, not the <installed chart> this CompositionDefinition installs.
blueprint-contract: the record names chart version <record chart.version>, not the <installed version> this CompositionDefinition installs.
```

The record is found by listing the ConfigMaps of one namespace and filtering by name (a plain get fails when the object
is missing, a list does not, so a missing one gets a message above). `descriptorNamespaces` limits the policy to the
listed namespaces; empty means every namespace.

### Where the records live: `record.enabled`

`record.enabled` (default `true`) decides whether the registration policy exists at all. With `false` the policy is **not
rendered**, and neither are the grants it needs (the ClusterRoles for CompositionDefinitions and the ConfigMap Roles): with
no record to read there is nothing left for it to check, because the descriptor is no longer its business. The descriptor
policy and the sandbox policy are unaffected. Use it in a cluster whose records live in another cluster: there the
`CompositionDefinition`s are rendered only from approved records, at their approved version, so the binding between a
blueprint and its chart is guaranteed where the records are, and this cluster has no record to read. Leave it `true`
wherever the records are local.

**What the record check does not prove.** It ties the CompositionDefinition to the chart URL and version the record
holds. It does not compare the descriptor with the chart, and it does not look at the descriptor at all: that is the
sandbox's proof, tied to the digest by `tested-digest`. The record's `chart.digest` is not compared either (a
CompositionDefinition names no digest).

**When an edit is noticed.** At the next write of the `CompositionDefinition`, or at the next background scan of
Kyverno's reports controller, whichever comes first; never at the moment a descriptor or a record changes. The scan
interval is the reports controller's `backgroundScanInterval` in the Kyverno install (its default is one hour, not
verified here), and the chart does not set it.

## Pod identity

The platform records which images a composition really runs by listing the pods whose pod template carries the label
`krateo.io/composition-id` equal to the composition's UID (the `composition-images` RESTAction of the selfservice
blueprint). Krateo's post-renderer stamps that label on every object a composition renders, but not on the pod template
inside a workload, and the release name cannot stand in for it (it is the composition name plus a hash of the UID). So the
blueprint contract has one more requirement, on the chart's templates:

> every workload's pod template carries
> `krateo.io/composition-id: {{ .Values.global.compositionId | default "" | quote }}`,
> `krateo.io/composition-kind: {{ .Values.global.compositionKind | default "" | quote }}` and
> `krateo.io/composition-group: {{ .Values.global.compositionGroup | default "" | quote }}`

The kind and group let a reader that sees only pods (the parent reads the pods vcluster syncs to the host) map them to a blueprint.

`global.compositionId` (the composition's UID), `global.compositionKind` and `global.compositionGroup` are injected into the values of every composition. Two rules for the chart:

* Never `required`. The render that records a chart's images (`status.chartImages`) does not inject `global.*`; a `required`
  stops that render and drops the chart from the image lock. Use `default ""` (and `global.compositionId: ""` in the
  values when the schema closes `global`). `hack/check-pod-identity-required.sh` refuses the `required` form in this
  repository's charts and proves it with a planted file.
* The UID changes when a composition is recreated. That is intended: the label names the composition that ran.

`krateo-blueprint-pod-identity` checks it, Audit by default, id `pod-identity`: a Deployment, StatefulSet, DaemonSet or Job
that carries `krateo.io/composition-id` and `krateo.io/composition-kind` (what a composition rendered) whose Kind is the
`status.kind` of a CompositionDefinition labelled `krateo.io/blueprint-contract=true`, must have the same
`krateo.io/composition-id` in its pod template as on itself. The message for the id is

```text
blueprint-contract[pod-identity]: the pod template of <name> must carry krateo.io/composition-id equal to the composition UID (<uid>), now <absent|value>. Set it in the chart to the value of global.compositionId, defaulting to empty, never required.
```

A second validation of the same rule checks the pod template's `krateo.io/composition-kind` equals the workload's, and its
`krateo.io/composition-group` equals the workload's when the workload has one; its message ends
`Set them in the chart to the values of global.compositionKind and global.compositionGroup, defaulting to empty, never required.`

It reads CompositionDefinitions, which Kyverno already holds for the registration policy, so it is rendered under the same
`record.enabled`, and switched by `podIdentity.enabled` and `podIdentity.validationActions`.

**Known gap.** A pod that a workload controller outside the chart's templates creates (an operator, for example) does not
carry the label and is not listed; its image is then attributed through the global index, or not at all. There is no
namespace-wide fallback on purpose: it would let a tenant claim pods that are not its blueprint's.

## Resource requests

`krateo-blueprint-resource-requests` is a general hygiene check, Audit only, id `resource-requests`: every container
(`spec.template.spec.containers`) of a Deployment, StatefulSet, DaemonSet or Job rendered by a blueprint's composition (the
same workloads the pod identity check judges) should set `resources.requests.cpu` and `resources.requests.memory`. It never
blocks: its action is always Audit and it has no `Deny` value. The message is

```text
blueprint-contract[resource-requests]: <name> has containers without resources.requests.cpu and resources.requests.memory: <container names>. Set both on every container.
```

It is rendered under the same `record.enabled` as the pod identity policy (it uses the same lookup of the blueprint Kinds)
and switched by `resourceRequests.enabled`.

## Webhook scope

Each policy is scoped at the webhook, not only in CEL, so Kyverno is called for nothing else: the descriptor policy has
`matchConstraints.objectSelector` on `krateo.io/blueprint-descriptor: "true"` (the `descriptor.label` value), the sandbox
policy the same `objectSelector` and a `namespaceSelector` on `krateo.io/contract-version: v2`, the
registration policy an `objectSelector` on `krateo.io/blueprint-contract: "true"`. The descriptor policy's
`namespaceSelector` excludes stamped namespaces (see above) and, when `descriptorNamespaces` is set, also selects
`kubernetes.io/metadata.name In <descriptorNamespaces>`; the registration policy carries the latter. Without the selectors a Deny policy
would be fail-closed on every ConfigMap write in the cluster. A ConfigMap without the label is not a descriptor, so the
selector weakens nothing; the CEL conditions stay as a second guard. Measured, not assumed: the live
job `policy-scope-live` (`blueprint-rollout/hack/kind-scope.sh`, Kyverno v1.19.2 on kind, run https://github.com/krateo-blueprints/krateo-selfservice-blueprint/actions/runs/48099103187) read the
webhook configuration Kyverno generated for a probe `ValidatingPolicy` with both selectors and found the `objectSelector`
(`krateo.io/blueprint-descriptor: "true"`) and the `namespaceSelector` copied into the webhook. With the admission
controller down and the webhook configuration still in place, a labelled ConfigMap in the selected namespace was refused,
while an unlabelled ConfigMap in it, and a labelled one in a non-selected namespace, were admitted. In v1.19.2 the
webhook controller (`pkg/controllers/webhook/validating.go`) copies the selectors from `matchConstraints` and carries
only the match conditions that validate; a condition that fails validation is silently dropped, which is why the
generated configuration, not the policy, is the evidence. That run exercised a probe policy, not these two policies
themselves, and none of the three has been run in a live run namespace; this chart's offline tests show that the selectors
render and that the CLI excludes out-of-scope objects (the CLI evaluates a `namespaceSelector` only from the labels the test
file supplies, which is how the stamped and unstamped cases are told apart there).

## Audit first (descriptor and registration)

`descriptor.validationActions` and `registration.validationActions` each default to `[Audit]`: a violation is recorded in a PolicyReport (the policy also evaluates stored
ConfigMaps in background scans) and a dry-run of the write returns it, and nothing is blocked. `[Deny]` blocks the write
and sets `failurePolicy: Fail`; in Audit the policy is `Ignore`, so a policy outage never blocks a write. Moving to
Deny is a separate, deliberate change, made once the reports show no violation. The sandbox policy is not part of this
choice: it is Deny, and only inside a stamped run namespace, where a refusal only fails a test.

With `Deny`, malformed YAML is refused by the evaluation error. With `Audit` it is admitted and reported as an
error result.

## Install

```console
helm install blueprint-contract oci://ghcr.io/krateo-blueprints/charts/blueprint-contract --version <version>
```

The chart is a private package, installed in the namespace of the Kyverno install, like `blueprint-rollout`.

### What Kyverno must be allowed to do (RBAC)

The registration policy evaluates `CompositionDefinition` objects and reads the record ConfigMap, so Kyverno's admission
controller (at admission) and its reports controller (background scans) must read both. `rbac.aggregateToKyverno` (default `true`, and only with `record.enabled`) renders the grants, read
verbs only, never to a person or a group:

* `compositiondefinitions.core.krateo.io` (`get`, `list`, `watch`): two ClusterRoles carrying
  `rbac.kyverno.io/aggregate-to-admission-controller` and `rbac.kyverno.io/aggregate-to-reports-controller`, so no
  service account is named and nothing is added to the Kyverno install values.
* `configmaps` (`get`, `list`, `watch`): a Role and a RoleBinding named `krateo-blueprint-contract-registration` in the
  record namespace, binding the two Kyverno service accounts (`kyverno.admissionController`,
  `kyverno.reportsController`, in `kyverno.namespace`; defaults `kyverno-admission-controller`,
  `kyverno-reports-controller`, `kyverno`). There is **no cluster-wide ConfigMap grant** any more (the descriptor is no
  longer read), and `descriptorNamespaces` grants nothing. The record namespace must exist when the chart is installed (the
  blueprint rollout chart creates it).

Turn the switch off only when the Kyverno install values carry the same grants. The descriptor policy and the sandbox
policy read only the object they are given and need no grant.

## Tests

* `helm unittest blueprint-contract`: the three rendered policies and their webhook selectors (with and without
  `descriptorNamespaces` and `sandbox.enforce`), the registration policy and its switch `record.enabled`, the Kyverno
  grants and their switch, and the values schema.
* `blueprint-contract/hack/kyverno-test.sh`: the Kyverno CLI (v1.19.2) against the policies as rendered, 90 runs of 57 cases.
  Every descriptor case runs twice with the same expected message: against the Audit policy in an ordinary namespace, and
  against the sandbox policy in a stamped one, so the two are shown to judge alike (a valid descriptor, as block YAML and as
  flow YAML, is admitted; a planted violation of each rule is refused with its exact message and id; malformed YAML is an
  evaluation error). Scope cases run against one policy: the sandbox policy denies in a stamped namespace and is out of scope
  in an unstamped one or one stamped with another value; the Audit policy is out of scope in a stamped namespace and still
  checks one stamped with another value. Registration: a matching record is admitted (also with `spec.chart` split into url
  and repo); no record, a record in another namespace, another chart url or version are refused with the exact message; the
  opt-in changes nothing (an opted-in record with no approval, an approval for another version or digest, or a record
  without `contract.version` or with a value other than `v2`, is admitted when the record matches, and an opted-in record
  naming another version is still refused by the record check); an unlabelled
  CompositionDefinition is out of scope. The script also checks that the rules are identical in the Audit and sandbox
  renders, that the descriptor and sandbox policies read nothing from the cluster and the registration policy reads only
  the record namespace (a list), never the rollout ConfigMap, that it contains no descriptor lookup, that
  `record.enabled=false` renders no registration policy and `sandbox.enforce=false` no sandbox policy, and that `Deny`
  changes each policy's `validationActions` and `failurePolicy` and nothing else.
* The rule ids are tested from the other side in `blueprint-sandbox-runner` (`go test ./internal/reason`): the runner's list
  must equal the ids in `templates/_rules.tpl`.
* The stamp, the write-back of `tested-contract` and rule 18 are tested in the sandbox and rollout suites, and live (kind)
  with the stub runner: see [blueprint-sandbox](./blueprint-sandbox.md#tests).

## What is and is not proven

Proven by these tests: the rendered policies and their scope; that the sandbox policy Denies with a stamp and does not
without one; that the Audit and sandbox policies judge a descriptor identically; every registration outcome above (including that the opt-in is not asked for); the
runner mapping of a refusal message to `install:contract:<id>`, the descriptor count and name checks (with fakes), and the
`tested-contract` write-back and rule 18 (Kyverno CLI and, with the stub runner, a live kind run).

Not proven: behaviour with the real runner on a live cluster. In particular, that Kyverno really refuses the descriptor
the runner installs into a stamped run namespace, and that the refusal text reaches the runner as the install failure, has
been shown only with the policy in the Kyverno CLI and the message in the runner's unit tests, not end to end. A live case
for the real runner belongs with the sandbox's real-runner live test. Also not proven live: a background scan, the
PolicyReport entries, the dry-run answer a client receives, Kyverno's aggregation of the ClusterRoles and the Roles taking
effect.
