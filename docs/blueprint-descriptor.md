---
type: Decision
title: Blueprint descriptor (check a blueprint's contract document at admission)
description: How the platform checks a blueprint descriptor with one Kyverno ValidatingPolicy: the carrier ConfigMap, the rules, the Audit default, and what the policy does not check.
tags: [descriptor, contract, admission, kyverno, platform, validation]
timestamp: 2026-12-08T00:00:00Z
---

# Blueprint descriptor

A blueprint publishes a **descriptor**: its contract document (identity, role mapping, capabilities, usage metrics,
health, ticketing, ...). This chart, `blueprint-descriptor`, is a **platform singleton**, installed once on the
parent. It renders one Kyverno `ValidatingPolicy`, `krateo-blueprint-descriptor`, that checks a descriptor when it is
written, so a malformed one is reported before the blueprint is registered. There is no controller and no RBAC.

The policy complements, and does not replace, the two guards in [blueprint-rollout](./blueprint-rollout.md): those
decide who may move a blueprint's record and stage; this one decides whether the descriptor itself is well formed.

## The carrier

A descriptor is a ConfigMap labelled `krateo.io/blueprint-descriptor: "true"` (the label key is the value
`descriptorLabel`) whose data key `descriptor.json` holds the descriptor as one JSON object. A ConfigMap without the
label is never evaluated. The policy is namespace-agnostic: where descriptors live is decided by who may write them.

## Rules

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

The messages are listed in `blueprint-descriptor/tests/kyverno/cases.json` and compared byte for byte by the tests.

**What the policy does not check.** The full contract schema (every field's type, pattern and `additionalProperties`)
is the job of the pre-flight that produces the document; CEL states the structural and cross-reference rules above and
no more. A descriptor that passes here can still fail the full schema.

## Audit first

`validationActions` defaults to `[Audit]`: a violation is recorded in a PolicyReport (the policy also evaluates stored
ConfigMaps in background scans) and a dry-run of the write returns it, and nothing is blocked. `[Deny]` blocks the write
and sets `failurePolicy: Fail`; in Audit the policy is `Ignore`, so a policy outage never blocks a write. Moving to
Deny is a separate, deliberate change, made once the reports show no violation.

With `Deny`, a text that is not JSON is refused by the evaluation error. With `Audit` it is admitted and reported as an
error result.

## Install

```console
helm install blueprint-descriptor oci://ghcr.io/krateo-blueprints/charts/blueprint-descriptor --version <version>
```

The chart is a private package, installed in the namespace of the Kyverno install, like `blueprint-rollout`. The
policy reads only the object it is given, so Kyverno's controllers need **no additional permission** for it, and the
chart creates no ClusterRole, Role or binding.

## Tests

* `helm unittest blueprint-descriptor`: the rendered policy and the values schema.
* `blueprint-descriptor/hack/kyverno-test.sh`: the Kyverno CLI (v1.19.2) against the policy as rendered. A valid v2
  and a valid legacy v1 descriptor are admitted; a planted violation of each rule is refused with its exact message; a
  ConfigMap without the label, or with another label value, is not evaluated; non-JSON text is an evaluation error;
  and the render reads nothing from the cluster.

Not proven by these tests: behaviour on a live cluster (the PolicyReport entries of a background scan, the dry-run
answer a client receives).
