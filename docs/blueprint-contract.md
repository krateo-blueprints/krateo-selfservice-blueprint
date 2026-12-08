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

A descriptor is a ConfigMap labelled `krateo.io/blueprint-descriptor: "true"` (the label key is the value
`descriptor.label`) whose data key `descriptor.json` holds the descriptor as one JSON object. A ConfigMap without the
label is never evaluated. The policy is namespace-agnostic: where descriptors live is decided by who may write them.

### Rules

Each rule is one validation with one message. Every validation is evaluated, so a write that breaks several reports
several; the first is the one a CLI client shows.

| rule | what it requires |
|---|---|
| parse | `descriptor.json` is present and is one JSON object. Text that is not JSON is an evaluation **error**, not a rule failure (see below). |
| key | exactly one of `blueprintContract` (version `v2`) or `serviceContract` (the legacy `v1`, read-only and deprecated) |
| version | the stanza's `version` matches its key: `v2` under `blueprintContract`, `v1` under `serviceContract` |
| sections | every section is present: `version`, `blueprint` (legacy: `service`), `identity`, `roleMapping`, `capabilities`, `sso`, `usage`, `health`, `tagging`, `ticketing` |
| roles | `roleMapping` has an entry; each has a `nativeRole` and a `cmpRole` that is one of the six predefined roles (`org-admin`, `tenant-admin`, `operator`, `read-only`, `auditor`, `tenant-reader`) or the name of a capability the same descriptor declares |
| caps | `capabilities` has an entry; a capability's `aggregateTo` names only predefined roles (any other name renders a label no role selects, so the capability would silently grant nothing) |
| queue | `ticketing.routing.queue` is set, so no ticket lands unrouted |
| usage | `usage.metrics` has a metric; each `name` is lowercase words joined by `.` or `_`, no name twice; each has a `unit`; `kind` is `gauge`, `counter` or `capacity` |
| health | a health source of type `endpoint` names an `https://` endpoint |

The messages are listed in `blueprint-contract/tests/kyverno/cases.json` and compared byte for byte by the tests.

**What the policy does not check.** The full contract schema (every field's type, pattern and `additionalProperties`)
is the job of the pre-flight that produces the document; CEL states the structural and cross-reference rules above and
no more. A descriptor that passes here can still fail the full schema.

## Registration

A blueprint is a `CompositionDefinition` labelled `krateo.io/blueprint-contract: "true"`. Its descriptor is the
ConfigMap `<name>-descriptor` **in the same namespace**, labelled `krateo.io/blueprint-descriptor: "true"`, with the
contract in `descriptor.json`. There is no attestation to write or forge: `krateo-blueprint-contract-registration`
reads the descriptor itself, on CREATE and UPDATE of `compositiondefinitions` in `core.krateo.io` and in background
scans, and applies the **same rules** as the descriptor policy. The rules are written once (`templates/_rules.tpl`)
and rendered into both policies; the test script fails if the two renders differ.

A `CompositionDefinition` without the label is not evaluated. Before the shared rules, two refusals of its own:

```text
blueprint-contract: the descriptor ConfigMap <namespace>/<name>-descriptor does not exist.
blueprint-contract: the descriptor ConfigMap <namespace>/<name>-descriptor must carry the label krateo.io/blueprint-descriptor=true.
```

Text in `descriptor.json` that does not look like a JSON object fails the first shared rule. Text that looks like one
(starts with `{`, ends with `}`) but is malformed is an evaluation error, as for the descriptor policy.

The descriptor is found by listing the ConfigMaps of that one namespace and filtering by name (a plain get fails when
the object is missing, a list does not, so the missing case gets the message above). `descriptorNamespaces` limits the
policy to the listed namespaces; empty means every namespace.

**Not checked: that the descriptor describes the chart the CompositionDefinition installs.** The contract has no field
that names a chart (its `blueprint` section carries `name`, `displayName`, `description` and `owner`; `version` is the
contract's own version), so there is nothing to compare with the CompositionDefinition's `spec.chart`. A descriptor
that passes can belong to any chart.

**When a descriptor edit is noticed.** At the next write of the `CompositionDefinition`, or at the next background scan of
Kyverno's reports controller, whichever comes first; never at the moment the ConfigMap changes. The scan interval is the
reports controller's `backgroundScanInterval` in the Kyverno install (its default is one hour, not verified here), and
the chart does not set it.

## Audit first (both policies)

`descriptor.validationActions` and `registration.validationActions` each default to `[Audit]`: a violation is recorded in a PolicyReport (the policy also evaluates stored
ConfigMaps in background scans) and a dry-run of the write returns it, and nothing is blocked. `[Deny]` blocks the write
and sets `failurePolicy: Fail`; in Audit the policy is `Ignore`, so a policy outage never blocks a write. Moving to
Deny is a separate, deliberate change, made once the reports show no violation.

With `Deny`, a text that is not JSON is refused by the evaluation error. With `Audit` it is admitted and reported as an
error result.

## Install

```console
helm install blueprint-contract oci://ghcr.io/krateo-blueprints/charts/blueprint-contract --version <version>
```

The chart is a private package, installed in the namespace of the Kyverno install, like `blueprint-rollout`.

### What Kyverno must be allowed to do (RBAC)

The registration policy evaluates `CompositionDefinition` objects and reads the descriptor ConfigMap of each, so
Kyverno's admission controller (at admission) and its reports controller (background scans) must read both.
`rbac.aggregateToKyverno` (default `true`) renders the grants, read verbs only, never to a person or a group:

* `compositiondefinitions.core.krateo.io` (`get`, `list`, `watch`): two ClusterRoles carrying
  `rbac.kyverno.io/aggregate-to-admission-controller` and `rbac.kyverno.io/aggregate-to-reports-controller`, so no
  service account is named and nothing is added to the Kyverno install values.
* `configmaps` (`get`, `list`, `watch`), with `descriptorNamespaces` empty: the same two ClusterRoles carry it too.
  **This widens Kyverno to a cluster-wide ConfigMap read.**
* `configmaps`, with `descriptorNamespaces` set: no cluster-wide grant. A Role and a RoleBinding in each listed
  namespace bind the two Kyverno service accounts (`kyverno.admissionController`, `kyverno.reportsController`, in
  `kyverno.namespace`; defaults `kyverno-admission-controller`, `kyverno-reports-controller`, `kyverno`). The policy is
  limited to the same namespaces, so it reads nothing it was not granted.

Turn the switch off only when the Kyverno install values carry the same grants. The descriptor policy reads only the
object it is given and needs no grant.

## Tests

* `helm unittest blueprint-contract`: the rendered policies, the Kyverno grants (cluster-wide and per namespace) and their switch, and the values schema.
* `blueprint-contract/hack/kyverno-test.sh`: the Kyverno CLI (v1.19.2) against both policies as rendered, 73 cases.
  Descriptor (35): a valid v2 and a valid legacy v1 descriptor are admitted; a planted violation of each rule is refused
  with its exact message; a ConfigMap without the label, or with another label value, is not evaluated; plain text and
  a JSON list fail the first rule; malformed text that looks like JSON is an evaluation error. Registration (38):
  the CompositionDefinition `demo` with its descriptor served as a mocked ConfigMap beside decoys (a good descriptor named
  for another CompositionDefinition, and a `demo-descriptor` in another namespace). A good descriptor is admitted; no
  descriptor, one only in another namespace, an unlabelled one, one without `descriptor.json`, plain text and a JSON
  list are refused with the exact message; every planted descriptor violation from the descriptor cases is refused
  again with the same message; an unlabelled CompositionDefinition is not evaluated. The script also checks that the
  rules are identical in both renders, that the descriptor policy reads nothing from the cluster and the registration
  policy reads only the ConfigMaps of the object's own namespace, and that `Deny` changes each policy's
  `validationActions` and `failurePolicy` and nothing else.

Not proven by these tests: behaviour on a live cluster (a background scan with the ConfigMap lookup, the PolicyReport
entries, the dry-run answer a client receives, Kyverno's aggregation of the ClusterRoles, the Roles and RoleBindings
taking effect).
