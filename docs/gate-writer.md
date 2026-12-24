---
type: Configuration
title: Gate writer (critical actions of an approved blueprint)
description: The gate-writer program and chart of the platform-writers module, which turns the approved gate of a blueprint record into admission-policy slots with fixed names.
tags: [blueprint, gate, admission, platform-writers]
timestamp: 2026-12-23T00:00:00Z
---

# gate-writer

A blueprint can declare critical actions (`gate`, see the blueprint contract and [blueprint-rollout](./blueprint-rollout.md), rules 30 to 40).
When an approver approves a version that declares them, the platform has to refuse those writes to a person who has not stepped up, with the
denial text the portal matches: `krateo:step-up-required acr=<acr> capability=<capability>; <label>`. The `gate-writer` chart and the
`gate-writer` command of the `platform-writers` image do that.

## How it works

- The chart creates `slots` pairs of `ValidatingAdmissionPolicy` and binding, named `krateo-bp-gate-slot-01`, `-02`, ... A free slot matches a
  resource that cannot exist and refuses nothing. The binding is fixed (`Deny`, no parameters).
- The program reads every record again on every round (default 30 s; nothing is cached) and only the `approved.*` keys of it:
  `approved.gate`, `approved.groups`, `approved.resource`. A pending submission (`chart.*`) changes nothing.
- It checks the declaration again before writing (the record guard is the first wall, this is the second): the capability name, a level that is a
  key of the platform's level map, a label without `;` or a control character, verbs that an admission policy can gate, no core, RBAC,
  admission or CRD group and no `*`, and every operation either on the blueprint's own kind (`composition.krateo.io`) or on a CRD in
  `approved.groups`. A declaration that fails any check is reported and nothing of that record is written or changed.
- A new gate takes the lowest free slot; the slot carries the annotation `krateo.io/gate-owner: <record>/<capability>`. A gate is rewritten when its
  declaration changes, and a slot that somebody changed by hand is put back (and reported).
- The rule it writes refuses create, update/patch, delete/deletecollection or connect on the named resources unless the caller carries the level's
  group. Service accounts (`system:` users) and `system:masters` are exempt, as in the platform's own gated actions.

## What lifts a gate, and what does not

A gate is lifted in exactly two ways:

1. A later approval of the same record that does not name the capability (or has no `approved.gate` at all). An approval needs a person other than
   the submitter, so this is the four-eyes decision the record guard enforces.
2. An administrator's explicit entry in the ConfigMap `gate-writer-releases` of the writer's namespace: key `<record>.<capability>`, value the reason.

Nothing else lifts a gate: not a deleted record, not a record that cannot be read, not a record whose approval is missing or whose declaration is
invalid, not the program being down, not an uninstall of the chart (the slots are kept). Each of these keeps the gate and is reported (an event on
the record, the ConfigMap `gate-writer-status`).

## When all slots are taken

A new gate is not written and the program reports `SlotsFull` for it (an event and the status ConfigMap). Raise `slots` (the chart creates the new
pairs and extends the program's rights by name) or empty one by decision (above). 

## Rights

The program's ClusterRole grants `get` and `update` on `validatingadmissionpolicies` and `validatingadmissionpolicybindings`, by `resourceNames`,
for the slot names only: it cannot create or delete a policy and cannot touch the platform's own gated entries. In the records namespace it
reads ConfigMaps (read only) and creates Events; in its own namespace it reads `gate-writer-releases`, updates `gate-writer-status` and creates
Events. The lint workflow renders the chart and fails if any rule differs.

## If the program is down

Gates in force keep working: they are policies in the API server. Only changes wait (a new gate, a withdrawal). The program is one replica
with a `Recreate` strategy; the next start reads every record and reconciles.

## Ownership of a slot

Every slot the program fills carries the annotation `blueprints.krateo.io/written-from` with the UID of the record it was filled from. Before every
write and every emptying, the program compares that mark with the UID of the record named by the slot's owner (`record.CheckOwnership`, shared with the
other platform writers). A slot whose mark is missing, empty or another UID (for example the record was deleted and created again under the same name) is
reported as `ForeignObject` and is neither rewritten nor emptied, and its gate is not written a second time into another slot. An explicit release (the
`gate-writer-releases` ConfigMap) is the way to empty such a slot.

## Fingerprint of a slot and the API server's defaults

The program recognises a slot changed by hand by a fingerprint of the whole canonical spec (`Canonical` and `Print` in `platform-writers/internal/gatewriter/build.go`). The API server fills in some fields of an admission policy by itself, so the spec the program builds and the spec it reads back would differ: the first real run showed every free slot as "changed by hand" for that reason. Canonical form fills in the same defaults before hashing, from `pkg/apis/admissionregistration/v1/defaults.go` of Kubernetes v1.37.0:

| Field | Default the server adds | Normalised | Why |
|---|---|---|---|
| `spec.failurePolicy` | `Fail` (SetDefaults_ValidatingAdmissionPolicySpec) | yes | read back as `Fail` when built without |
| `spec.matchConstraints.matchPolicy` | `Equivalent` (SetDefaults_MatchResources) | yes | read back as `Equivalent` |
| `spec.matchConstraints.namespaceSelector` | `{}` | yes | read back as `{}` |
| `spec.matchConstraints.objectSelector` | `{}` | yes | read back as `{}` |
| `resourceRules[].scope` and `excludeResourceRules[].scope` | `*` (SetDefaults_Rule) | yes | the cause of the first failure |
| `resourceNames`, `excludeResourceRules`, `matchConditions`, `variables`, `auditAnnotations` | none; an empty list and a missing list are the same | yes | a list that is empty after a round trip must not change the fingerprint |
| `spec.paramKind`, `validations`, `matchConditions` content | none | no | not defaulted; a change is a change |
| `order` | not a field of ValidatingAdmissionPolicy v1 (it belongs to the mutating policy) | n/a | |

The earlier fingerprint left out `resourceNames`, the selectors, `matchPolicy`, `excludeResourceRules` and `paramKind`: a change by hand in any of them (a narrowed `resourceNames`, a namespace exempted by a selector) would not have been seen. They are in the fingerprint now. The binding is not part of it (it is put back whenever a slot is written).
