---
type: Decision
title: Blueprint contract (check a blueprint's descriptor and its registration attestation at admission)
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
* `krateo-blueprint-contract-registration` checks that a registered blueprint, a `CompositionDefinition`, carries the
  attestation that its contract passed the pre-flight ([Registration](#registration)).

They complement, and do not replace, the guards in [blueprint-rollout](./blueprint-rollout.md): those decide who may
move a blueprint's record and stage; these decide whether the contract itself is well formed and attested.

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

A blueprint is a `CompositionDefinition` labelled `krateo.io/blueprint-contract: "true"`. The step that registers it
runs the contract pre-flight (the full schema check, which this chart does not repeat) and, on success, records it:

```yaml
metadata:
  labels:
    krateo.io/blueprint-contract: "true"
  annotations:
    krateo.io/blueprint-contract-version: v2
    krateo.io/cmp-contract-version: v2
    krateo.io/cmp-contract-validated: "true"
```

`krateo-blueprint-contract-registration` checks these on CREATE and UPDATE of `compositiondefinitions` in
`core.krateo.io`, and in background scans (so a blueprint registered before the policy is also reported). A
`CompositionDefinition` with neither label is not evaluated.

**Migration window.** The policy matches the label above **and** the legacy label `krateo.io/cmp-service: "true"`
(one selector cannot OR two labels, so the match is a condition), and accepts the attestation of either generation:
v2 as above, or legacy v1 (`krateo.io/service-contract-version: v1`, `krateo.io/cmp-contract-version: v1`,
`krateo.io/cmp-contract-validated: "true"`). One with both labels is matched once and passes if either generation is
complete. Every annotation is tested with `in` before it is read, so an incomplete attestation yields the policy's
message, never a CEL error. The legacy label, the legacy branch and v1 go when the window ends.

The one refusal message (Kyverno prefixes it with `Policy krateo-blueprint-contract-registration failed:`):

```text
A blueprint must carry krateo.io/blueprint-contract-version=v2, krateo.io/cmp-contract-version=v2 and krateo.io/cmp-contract-validated=true (legacy v1 attestation accepted).
```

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

The registration policy evaluates `CompositionDefinition` objects, so Kyverno's admission controller (at admission) and
its reports controller (background scans) must be able to read them. `rbac.aggregateToKyverno` (default `true`)
renders two ClusterRoles carrying Kyverno's aggregation labels, so no service account name is bound and nothing is
added to the Kyverno install values:

* `rbac.kyverno.io/aggregate-to-admission-controller`: `get`, `list`, `watch` on `compositiondefinitions.core.krateo.io`
* `rbac.kyverno.io/aggregate-to-reports-controller`: the same

Read verbs only, never a binding, never to a person or a group. Turn the switch off only when the Kyverno install
values carry the same grants. The descriptor policy reads only the object it is given and needs no grant.

## Tests

* `helm unittest blueprint-contract`: the rendered policies, the Kyverno grants and their switch, and the values schema.
* `blueprint-contract/hack/kyverno-test.sh`: the Kyverno CLI (v1.19.2) against both policies as rendered. Descriptor:
  a valid v2 and a valid legacy v1 descriptor are admitted; a planted violation of each rule is refused with its exact
  message; a ConfigMap without the label, or with another label value, is not evaluated; non-JSON text is an
  evaluation error. Registration: a v2-attested, a legacy-attested and a both-labels blueprint are admitted; an
  unattested one, a v2 label with only the v1 attestation (and the reverse), a missing or false `validated`, a
  contract/instance mismatch and a `v1alpha1` legacy version are refused with the exact message; an unlabelled
  `CompositionDefinition` is not evaluated. The script also checks that neither render reads from the cluster and that
  `Deny` changes each policy's `validationActions` and `failurePolicy` and nothing else.

Not proven by these tests: behaviour on a live cluster (the PolicyReport entries of a background scan, the dry-run
answer a client receives, Kyverno's aggregation of the two ClusterRoles).
