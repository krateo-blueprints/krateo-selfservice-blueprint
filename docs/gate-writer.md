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
  resource that cannot exist and refuses nothing. The binding is fixed (`Deny`, no parameters). The pairs are Helm hook objects (pre-install and
  pre-upgrade), not part of the release manifest: a controller that applies the chart again on every pass compares only the release manifest, so it
  never resets a slot the program has filled, and a hook object is not removed when the chart is uninstalled. On an upgrade only the pairs that do not
  exist yet are rendered (`lookup`), which is how `slots` is raised.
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

The program recognises a slot changed by hand by a fingerprint of the whole canonical spec (`Canonical` and `Print` in `platform-writers/internal/gatewriter/build.go`). The API server fills in some fields of an admission policy by itself, so the canonical form fills in the same defaults before hashing, from `pkg/apis/admissionregistration/v1/defaults.go` of Kubernetes v1.37.0, and treats an empty list as a missing one:

| Field | Default the server adds | Normalised | Why |
|---|---|---|---|
| `spec.failurePolicy` | `Fail` | yes | read back as `Fail` |
| `spec.matchConstraints.matchPolicy` | `Equivalent` | yes | read back as `Equivalent` |
| `spec.matchConstraints.namespaceSelector` | `{}` | yes | read back as `{}` |
| `spec.matchConstraints.objectSelector` | `{}` | yes | read back as `{}` |
| `resourceRules[].scope`, `excludeResourceRules[].scope` | `*` | yes | read back as `*` |
| `resourceNames`, `excludeResourceRules`, `matchConditions`, `variables`, `auditAnnotations` | none; empty and missing are the same | yes | a list that is empty after a round trip must not change the fingerprint |
| `spec.paramKind`, `validations`, the content of `matchConditions` | none | no | not defaulted; a change is a change |
| `order` | not a field of a ValidatingAdmissionPolicy v1 | n/a | |

Everything in the spec is in the fingerprint, so a narrowed `resourceNames`, a selector, an excluded rule or a changed `matchPolicy` is seen and put back. The binding of a slot is compared every round (Deny only, this policy, no parameters, no selector) and put back and reported (`BindingChangedByHand`) when it differs.

## What the program does when it cannot read, and the status

When anything it needs cannot be read (a slot, a binding, the records, the releases) the round changes nothing. The ConfigMap `gate-writer-status` is written on every round, also then: `abstained` names the reason and `abstainingSince` the time the rounds began to abstain (it survives a restart of the program and is empty while rounds succeed). The program stays ready while abstaining, because existing gates keep working in the API server; a check must therefore alert when `abstainingSince` is set for more than ten minutes.

## A slot deleted by hand

A slot whose policy or binding does not exist is a known fact, not an unreadable one: the program reports it (`SlotMissing`, and `missing` in the status), never writes to it, and carries on with the others. A gate that was in the deleted slot is written into a free slot in the next round (measured on a real core-provider: the gate was back in force 4 seconds after the deletion, 3 seconds without it, with a 5 second interval). A slot that is merely unreadable (a forbidden or failing read) still stops the round, as above.

The program has no right to create the slot, and nothing else brings it back by itself: the chart controller runs a Helm upgrade only when something it renders changes, so a deleted slot stayed missing for the whole 150 seconds watched. Any change of the composition's values (a roll, or `slots`) runs the upgrade, whose pre-upgrade hook creates exactly the objects that do not exist (measured: back 2 seconds after a change of `interval`). Every missing slot is capacity lost until then; `status.missing` counts them, and a gate is refused (`SlotsFull`) only when no free slot remains.

A slot that has a policy but no binding does not enforce anything, so it is treated like a missing slot: its gate is written elsewhere. If the binding comes back later the same gate is in two slots; both enforce the same rule and neither is removed.

## Install, uninstall, and the way back

The slots are hook objects, so an uninstall leaves them (and any gate in force), and `gate-writer-releases`, and a fresh install over them creates only what is missing (measured on a real core-provider: the Deployment, ServiceAccount and Role went with the composition; the gate stayed in its slot with the slot's resourceVersion unchanged; the new install was ready 6 seconds later and the program found the gate in place). They carry the release's Helm ownership marks, so installing the previous chart (slots in the release manifest) over them is not refused; it brings the old behaviour back, in which the chart controller resets a filled slot on each of its passes (seen as "drift detected and self-healed" in the controller's log) and the program fills it again within one interval.

## The check and its Alerts

Off by default (`check.enabled`, and `check.alerts.enabled` for the Alerts, which need the Alert kind). A read-only CronJob (every 5 minutes) reads the program's status and releases ConfigMaps, the slots one by one and the records, and prints JSON lines that the Alerts read; it writes nothing. Its rights are in `templates/check-rbac.yaml` and are tested: `get` of the policies by slot name, `get` and `list` of ConfigMaps in the records namespace, `get` of the two ConfigMaps of the program by name; no Secret, no list of policies, no writing verb.

| Line (`event`) | Says | Alert |
|---|---|---|
| `krateo.gate.writer` | `result` ok, abstaining, absent or unreadable; `abstainingSeconds`; `abstainedTooLong` (longer than `check.abstainAfterSeconds`, 600 by default); `missing` (slots that do not exist); `findings`; `badFindings` (a slot or binding changed by hand, a foreign slot, no free slot) | `gate-writer-abstaining` (too long, at once), `gate-slots-trouble` (a missing slot or a bad finding, at once), `gate-check-unreadable` (absent or unreadable, in more than one run) |
| `krateo.gate.record` | for every gate an approved record asks for: `placed`, `released` (the administrator's release is in force) or `notPlaced`; `result: unreadable` when a slot or the records could not be read | `gate-not-placed` (in more than one run: the program writes a gate within one interval) |
| `krateo.gate.run` | `success`, or `unknown` when a part could not be read | `gate-check-silent` (no success in the last runs) |

A part that cannot be read is its own result, never "ok" and never "not placed". The check does not compare a slot's rule with the declaration (the program does, every round, and reports `SlotChangedByHand`) and does not compare the installer's own gated entries; both are not built.

## A released gate

A key `<record>.<capability>` in `gate-writer-releases` lifts that gate. While the key is there the gate is not written again, whether its record still approves it or not; the program reports it as `Released`. Remove the key to have the gate written again from the record.

## A free slot that holds a rule

A slot without an owner that holds a rule is not emptied first. If its content equals a gate that is wanted and not yet placed, the owner is put back on it (one write). Otherwise the missing gates are written first and the slot is emptied after that.
