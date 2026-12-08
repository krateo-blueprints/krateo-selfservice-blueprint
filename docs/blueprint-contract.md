---
type: Decision
title: Blueprint contract (check a blueprint's descriptor, and that a registered blueprint has a valid one)
description: How the platform keeps blueprints honest against the blueprint contract with two Kyverno ValidatingPolicies: a descriptor check and a registration check. Carrier, rules, Audit default, Kyverno grants, and what is not checked.
tags: [descriptor, contract, registration, admission, kyverno, platform, validation]
timestamp: 2026-12-08T00:00:00Z
---

# Blueprint contract

A blueprint declares a **contract** (identity, role mapping, capabilities, usage metrics, health, ticketing, ...) in
its chart values, and the platform adds its own choices on top: together they are the blueprint's **descriptor**. This
chart, `blueprint-contract`, is a **platform singleton**, installed once on the parent. It renders two Kyverno
`ValidatingPolicy` objects, both in Audit by default, and no controller:

* `krateo-blueprint-descriptor` checks a descriptor when it is written, so a malformed one is reported before the
  blueprint is registered ([Descriptor](#descriptor)).
* `krateo-blueprint-contract-registration` checks that a registered blueprint, a `CompositionDefinition`, has a
  descriptor and that the descriptor passes the same rules ([Registration](#registration)).

They complement, and do not replace, the guards in [blueprint-rollout](./blueprint-rollout.md): those decide who may
move a blueprint's record and stage; these decide whether the contract itself is well formed, for every registered blueprint.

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

v1 carriers (`<name>-service-descriptor`, label `krateo.io/service-descriptor`, key `serviceContract.yaml`) are not evaluated: this chart neither admits nor refuses them, so a v1 blueprint stays readable during the migration window.

The messages are listed in `blueprint-contract/tests/kyverno/cases.json` and compared byte for byte by the tests.

**What the policy does not check.** The full contract schema (every field's type, pattern and `additionalProperties`)
is the job of the pre-flight that produces the document; CEL states the structural and cross-reference rules above and
no more. A descriptor that passes here can still fail the full schema.

## Registration

A blueprint is a `CompositionDefinition` labelled `krateo.io/blueprint-contract: "true"`.
`krateo-blueprint-contract-registration` reads two things itself, on CREATE and UPDATE of `compositiondefinitions` in
`core.krateo.io` and in background scans, so there is no attestation to write or forge:

1. **Its descriptor**: ConfigMap `<name>-blueprint-descriptor` in the CompositionDefinition's own namespace, labelled
   `krateo.io/blueprint-descriptor: "true"`, with the contract in `blueprintContract.yaml`. The **same rules** as the
   descriptor policy apply. They are written once (`templates/_rules.tpl`) and rendered into both policies; the test
   script fails if the two renders differ.
2. **Its record**: ConfigMap `<record.prefix><name>` in `record.namespace` (defaults `blueprint-record-` and
   `krateo-blueprint-records`, the [blueprint-rollout](./blueprint-rollout.md) record). The record's `chart.url` and
   `chart.version` must equal the chart the CompositionDefinition installs: `spec.chart.url` (joined with
   `spec.chart.repo` when the CompositionDefinition splits them, a trailing `/` ignored) and `spec.chart.version`. The
   contract names no chart, so the record is what ties a blueprint to one.

A `CompositionDefinition` without the label is not evaluated. The policy's own refusals come before the shared rules:

```text
blueprint-contract: the descriptor ConfigMap <namespace>/<name>-blueprint-descriptor does not exist.
blueprint-contract: the descriptor ConfigMap <namespace>/<name>-blueprint-descriptor must carry the label krateo.io/blueprint-descriptor=true.
blueprint-contract: the blueprint record <record namespace>/<prefix><name> does not exist.
blueprint-contract: the record names chart <record chart.url>, not the <installed chart> this CompositionDefinition installs.
blueprint-contract: the record names chart version <record chart.version>, not the <installed version> this CompositionDefinition installs.
```

Both ConfigMaps are found by listing the ConfigMaps of one namespace and filtering by name (a plain get fails when the
object is missing, a list does not, so a missing one gets a message above). `descriptorNamespaces` limits the policy to
the listed namespaces; empty means every namespace.

### Where the records live: `record.enabled`

`record.enabled` (default `true`) decides whether the registration policy reads the record at all. With `false` it
skips the record lookup and the three record checks (record missing, `chart.url`, `chart.version`), still evaluates the
descriptor with the same rules, and the chart grants no read on the record namespace. Use it in a cluster whose
records live in another cluster: there the `CompositionDefinition`s are rendered only from approved records, at their
approved version, so the binding between a blueprint and its chart is guaranteed where the records are, and this
cluster has no record to read. Leave it `true` wherever the records are local. The two policies' shared rules render
identically in both modes.

**What the record check does not prove.** It ties the CompositionDefinition to the chart URL and version the record
holds. It does not compare the descriptor with the chart: the contract has no field that names a chart, so a descriptor
that passes can still belong to another one. The record's `chart.digest` is not compared either (a CompositionDefinition
names no digest).

**When an edit is noticed.** At the next write of the `CompositionDefinition`, or at the next background scan of
Kyverno's reports controller, whichever comes first; never at the moment a descriptor or a record changes. The scan
interval is the reports controller's `backgroundScanInterval` in the Kyverno install (its default is one hour, not
verified here), and the chart does not set it.

## Webhook scope (both policies)

Each policy is scoped at the webhook, not only in CEL, so Kyverno is called for nothing else: the descriptor policy has
`matchConstraints.objectSelector` on `krateo.io/blueprint-descriptor: "true"` (the `descriptor.label` value), the
registration policy on `krateo.io/blueprint-contract: "true"`. When `descriptorNamespaces` is set, both also carry a
`namespaceSelector` on `kubernetes.io/metadata.name In <descriptorNamespaces>`. Without the selectors a Deny policy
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
themselves; this chart's offline tests show that the selectors render and that the CLI excludes out-of-scope objects.

## Audit first (both policies)

`descriptor.validationActions` and `registration.validationActions` each default to `[Audit]`: a violation is recorded in a PolicyReport (the policy also evaluates stored
ConfigMaps in background scans) and a dry-run of the write returns it, and nothing is blocked. `[Deny]` blocks the write
and sets `failurePolicy: Fail`; in Audit the policy is `Ignore`, so a policy outage never blocks a write. Moving to
Deny is a separate, deliberate change, made once the reports show no violation.

With `Deny`, malformed YAML is refused by the evaluation error. With `Audit` it is admitted and reported as an
error result.

## Install

```console
helm install blueprint-contract oci://ghcr.io/krateo-blueprints/charts/blueprint-contract --version <version>
```

The chart is a private package, installed in the namespace of the Kyverno install, like `blueprint-rollout`.

### What Kyverno must be allowed to do (RBAC)

The registration policy evaluates `CompositionDefinition` objects and reads the descriptor and record ConfigMaps of each, so
Kyverno's admission controller (at admission) and its reports controller (background scans) must read both.
`rbac.aggregateToKyverno` (default `true`) renders the grants, read verbs only, never to a person or a group:

* `compositiondefinitions.core.krateo.io` (`get`, `list`, `watch`): two ClusterRoles carrying
  `rbac.kyverno.io/aggregate-to-admission-controller` and `rbac.kyverno.io/aggregate-to-reports-controller`, so no
  service account is named and nothing is added to the Kyverno install values.
* `configmaps` (`get`, `list`, `watch`), with `descriptorNamespaces` empty: the same two ClusterRoles carry it too.
  **This widens Kyverno to a cluster-wide ConfigMap read.**
* `configmaps`, with `descriptorNamespaces` set: no cluster-wide grant. A Role and a RoleBinding in each listed
  namespace, and, unless `record.enabled` is `false`, in the record namespace, bind the two Kyverno service accounts (`kyverno.admissionController`, `kyverno.reportsController`, in
  `kyverno.namespace`; defaults `kyverno-admission-controller`, `kyverno-reports-controller`, `kyverno`). The policy is
  limited to the same namespaces, so it reads nothing it was not granted. The record namespace must exist when the chart is installed (the blueprint rollout chart creates it).

Turn the switch off only when the Kyverno install values carry the same grants. The descriptor policy reads only the
object it is given and needs no grant.

## Tests

* `helm unittest blueprint-contract`: the rendered policies and their webhook selectors (with and without `descriptorNamespaces`), the Kyverno grants (cluster-wide and per namespace) and their switch, and the values schema.
* `blueprint-contract/hack/kyverno-test.sh`: the Kyverno CLI (v1.19.2) against both policies as rendered, 80 cases.
  Descriptor (33): a valid descriptor, as block YAML and as flow YAML, is admitted; a planted violation of each rule is
  refused with its exact message; a ConfigMap without the label, or with another label value, is out of scope (excluded by the selector); empty
  text, plain text and a YAML list fail the first rule; a descriptor wrapped under a `blueprintContract` key (a values
  document) fails the version rule; malformed YAML is an evaluation error. Registration (47): the CompositionDefinition
  `demo`, with its descriptor and record served as mocked ConfigMaps beside decoys (another blueprint's, and same-named
  ones in another namespace). A good CompositionDefinition with a good descriptor and a matching record is admitted
  (also with `spec.chart` split into url and repo); no descriptor, one only in another namespace, an unlabelled one,
  no `blueprintContract.yaml`, plain text, a YAML list, no record, a record only in another namespace, a record naming
  another chart url or another version are refused with the exact message; malformed YAML is an error; every planted
  descriptor violation is refused again with the same message; an unlabelled CompositionDefinition is out of scope (the CLI reports it as excluded by the selector).
  With `record.enabled=false` (against that render): a good descriptor with no record, or with a record naming another
  chart, is admitted; a bad descriptor and a missing descriptor are still refused with their exact messages; an
  unlabelled CompositionDefinition is out of scope; and a control with the default render shows a missing record is still refused.
  The script also checks that the rules are identical in both renders, that the descriptor policy reads nothing from the
  cluster and the registration policy reads only the two namespaces above, and that `Deny` changes each policy's
  `validationActions` and `failurePolicy` and nothing else.

Not proven by these tests: behaviour on a live cluster (a background scan with the ConfigMap lookups, the PolicyReport
entries, the dry-run answer a client receives, Kyverno's aggregation of the ClusterRoles, the Roles taking effect).
