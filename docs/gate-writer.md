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
  resource that cannot exist and refuses nothing. The binding is fixed (`Deny`, no parameters). The pairs are created once and kept: an uninstall leaves them (and any gate in force), and an upgrade creates only the pairs that do not
  exist yet, which is how `slots` is raised.
- The program reads every record again on every round (default 30 s; nothing is cached) and only the `approved.*` keys of it:
  `approved.gate`, `approved.groups`, `approved.resource`. A pending submission (`chart.*`) changes nothing.
- It checks the declaration again before writing (the record guard is the first wall, this is the second): the capability name, a level that is a
  key of the platform's level map, a label without `;` or a control character, verbs that an admission policy can gate, no core, RBAC,
  admission or CRD group and no `*`, and every operation either on the blueprint's own kind (`composition.krateo.io`) or on a CRD in
  `approved.groups`. A declaration that fails any check is reported and nothing of that record is written or changed.
- A new gate takes the lowest free slot; the slot carries the annotation `krateo.io/gate-owner: <record>/<capability>`. A gate is rewritten when its
  declaration changes, and a slot that somebody changed by hand is put back (and reported).
- The rule it writes refuses create, update/patch, delete/deletecollection or connect on the named resources unless the caller carries the level's
  group. Users whose name starts with `system:` (service accounts and other machines) and members of the groups in the chart value `exemptGroups` are exempt; the default is `system:masters`. Every group in the list passes every gate without the confirmation, so the list names the groups for which that is acceptable; an explicit empty list (`[]`) exempts no group and only the `system:` users pass. It is a different list from those that decide who owns or administers something. The list is read at start (`GATE_EXEMPT_GROUPS`, a JSON array); changing it rewrites the rule of every gate in the next round. The platform's own gated actions (installer chart) have no such exemption: they ask every caller for the level group.

## What lifts a gate, and what does not

The program lifts a gate in exactly these ways:

1. A later approval of the same record that does not name the capability (an `approved.gate` of `[]` names none). An approval needs a person other than
   the submitter, so this is the four-eyes decision the record guard enforces.
2. An administrator's explicit entry in the ConfigMap `gate-writer-releases` of the writer's namespace: key `<record>.<capability>`, value the reason.
3. The key `all` in the same ConfigMap, with a reason: every gate is lifted and none is written for as long as the key is there (see [Lifting](#lifting-one-gate-every-gate-and-switching-off)).

Nothing else lifts a gate: not a deleted record, not a record that cannot be read, not a record whose approval is missing or whose declaration is
invalid, not the program being down, not an uninstall of the chart (the slots are kept). Each of these keeps the gate and is reported (an event on
the record, the ConfigMap `gate-writer-status`).

## Lifting: one gate, every gate, and switching off

`NS` is the namespace of the gate-writer release. The refusal a person sees names the slot (`krateo-bp-gate-slot-03`), and the slot names the gate:

```sh
kubectl get validatingadmissionpolicy krateo-bp-gate-slot-03 -o jsonpath='{.metadata.annotations.krateo\.io/gate-owner}'   # <record>/<capability>
```

Every gate in force, with what it covers (a slot without a gate shows `<none>`):

```sh
kubectl get validatingadmissionpolicies -o custom-columns='SLOT:.metadata.name,GATE:.metadata.annotations.krateo\.io/gate-owner,ON:.spec.matchConstraints.resourceRules[*].resources'
```

**One gate.** The ordinary way is a new version of the blueprint whose declaration no longer names the action (`[]` when it names none), approved like any
other. When that cannot wait, release the gate by name. It is lifted within one `interval` and stays lifted until the key is removed:

```sh
kubectl -n NS patch configmap gate-writer-releases --type=merge -p '{"data":{"<record>.<capability>":"<reason>"}}'
kubectl -n NS patch configmap gate-writer-releases --type=merge -p '{"data":{"<record>.<capability>":null}}'      # the gate is written again
```

**Every gate.** The key `all` with a reason empties every slot, also while the records cannot be read, and no gate is written while it is there. Without a
reason nothing is lifted and the program reports `ReleaseAllWithoutReason`. While it is in force the status carries the reason (`allReleased`, one line of at most 200 characters) and the time it began (`allReleasedSince`), the program
reports `AllReleased` and the Alert `gate-all-released` fires. Remove the key and every approved gate is written again.

```sh
kubectl -n NS patch configmap gate-writer-releases --type=merge -p '{"data":{"all":"<reason>"}}'
kubectl -n NS get configmap gate-writer-status -o jsonpath='{.data.status}'                                        # allReleased, and used 0
```

**Who may write a release.** One entry lifts a gate, so writing it is a critical action itself: the policy `krateo-gate-releases-level` refuses every create, update
and delete of `gate-writer-releases` to a person who does not carry the group of `releaseLevel` (a key of `levels`; it may stay empty while `levels` has one entry),
with `krateo:step-up-required acr=<acr> capability=gate-writer.release; ...`. The callers every gate lets through (above) pass here too. No other ConfigMap is
concerned, and the policy is part of the release: it is there while `enabled` is true. The chart refuses to render in the namespace of the records.

The API server's audit log, where the cluster keeps one that covers ConfigMaps, records each of these writes with the person, the time and the object's name.

**While the program is not running.** Gates in force are policies in the API server, so a release alone changes nothing. Write the release first (it keeps the
program from writing the gate again when it is back), then empty the slot. Whoever may update that admission policy can empty the slot directly.

```sh
kubectl patch validatingadmissionpolicy krateo-bp-gate-slot-03 --type=json -p '[{"op":"replace","path":"/spec/matchConstraints/resourceRules","value":[{"apiGroups":["gate-slot.invalid"],"apiVersions":["v1"],"operations":["CREATE"],"resources":["nothing"]}]}]'
```

For every slot, run the same patch over `kubectl get validatingadmissionpolicies -o name | grep /krateo-bp-gate-slot-`. If the release cannot be written because
a rule refuses it, empty the slot first and write the release after that. When the program runs again it clears the owner of a released slot; a slot that was
emptied without a release is filled again from its record. Do not delete a slot: the program cannot create it again, and its gate goes to another one.

**Switching off.** `enabled: false` removes the program and leaves the gates in force. To switch the gates off too, in this order:

1. set the key `all` with a reason;
2. wait until the status shows `allReleased` with that reason and `used: 0`;
3. set `enabled: false`.

The slots stay, empty. The key stays too, so switching on again writes no gate until the key is removed. A version before the key `all` existed does not read
it: after a way back to such a version the approved gates are written again.

## When all slots are taken

A new gate is not written and the program reports `SlotsFull` for it (an event and the status ConfigMap). Raise `slots` (the chart creates the new
pairs and extends the program's rights by name) or empty one by decision (above). 

## Rights

The program's ClusterRole grants `get` and `update` on `validatingadmissionpolicies` and `validatingadmissionpolicybindings`, by `resourceNames`,
for the slot names only: it cannot create or delete a policy and cannot touch the platform's own gated entries. In the records namespace it
reads ConfigMaps (read only) and creates Events; in its own namespace it reads `gate-writer-releases`, updates `gate-writer-status` and creates
Events. `gate-writer/hack/check-rights.py` holds every role, its holder and the names of the admission objects the chart renders to an exact list; the lint
workflow runs it.

The composition controller that installs the chart creates the slots, so its derived role (`<release>-krateo-rbac`) carries `create` on both kinds, which Kubernetes
cannot limit to names, and the other verbs on the slot names and on `krateo-gate-releases-level` only. `hack/kind-gate-writer.sh` installs the chart with the real controller and compares that role
with the exact list.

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

When anything it needs cannot be read (a slot, a binding, the records, the releases) the round changes nothing. The ConfigMap `gate-writer-status` is written on every round, also then: `at` is the time of the round, `tookMillis` how long its reads and writes took, `abstained` names the reason and `abstainingSince` the time the rounds began to abstain (it survives a restart of the program and is empty while rounds succeed). The program stays ready while abstaining, because existing gates keep working in the API server; the check therefore alerts when `abstainingSince` is older than `check.abstainAfterSeconds`, and when `at` itself is old (see the check below).

A server that accepts a connection and never answers must not hang the program: one call takes at most `clientTimeout` (15 s) and one round at most `roundDeadline` (60 s). A round that runs into its deadline stops, abstains with that reason, writes its status (with a time limit of its own) and the next round starts after the interval. When the deadline strikes in the middle of the writes, `wrote` and `cleared` count the slots that were really updated, and the next round writes the rest. The client sends 20 requests a second: a round reads two objects per slot (policy and binding) and a few more, so 99 slots are about 200 reads.

## A slot deleted by hand

A slot whose policy or binding does not exist is a known fact, not an unreadable one: the program reports it (`SlotMissing`, and `missing` in the status), never writes to it, and carries on with the others. A gate that was in the deleted slot is written into a free slot in the next round. A slot that is merely unreadable (a forbidden or failing read) still stops the round, as above.

The program has no right to create the slot, and nothing brings it back by itself: the chart creates the slots that do not exist on its next upgrade (any change of the composition's values, such as a roll or `slots`). Every missing slot is capacity lost until then; `status.missing` counts them, and a gate is refused (`SlotsFull`) only when no free slot remains. The check reads every slot itself, so a missing slot is seen also while the program is down.

A slot that has a policy but no binding does not enforce anything, so it is treated like a missing slot: its gate is written elsewhere. If the binding comes back later the same gate is in two slots; both enforce the same rule and neither is removed.

## Install and uninstall

An uninstall removes the Deployment, the ServiceAccount and the Role, and leaves the slots (and any gate in force) and `gate-writer-releases`. A fresh install over them creates only what is missing, and the program finds the gate in place.

## The check and its Alerts

Off by default (`check.enabled`, and `check.alerts.enabled` for the Alerts, which need the Alert kind). A read-only CronJob (every 5 minutes) reads the program's status and releases ConfigMaps, the slots one by one and the records, and prints JSON lines that the Alerts read; it writes nothing. Its rights are in `templates/check-rbac.yaml` and are tested: `get` of the policies by slot name, `get` and `list` of ConfigMaps in the records namespace, `get` of the two ConfigMaps of the program by name, `get` and `list` of ConfigMaps in the console namespace (`check.consoleNamespace`, the platform's broker namespace); no Secret, no list of policies, no writing verb, and no right on any other kind.

Every line carries `run`, the id of the run (the Job's pod name). The check prints exactly one `krateo.gate.run` line per run, with the facts of the run in it, and the Alerts count those lines: a count is a count of runs, whatever the number of lines in a run.

| Line (`event`) | Says |
|---|---|
| `krateo.gate.writer` | `result`: `ok`, `abstaining`, `stale`, `absent` or `unreadable`; `ageSeconds` (now minus the status's `at`); `abstainingSeconds`; `allReleased` (the key `all` with a reason is set); `missing` (slots that do not exist: the larger of the program's count and the check's own); `findings`; `badFindings` (a slot or binding changed by hand, a foreign slot, no free slot) |
| `krateo.gate.record` | for every gate an approved record asks for: `placed`, `released` (the administrator's release is in force, by name or for every gate) or `notPlaced`; `state: invalid` for a record whose `approved.gate` cannot be used (not a JSON list of gates that each carry a `capability`, or the program reports `InvalidGate`); `result: unreadable` when a slot or the records could not be read |
| `krateo.gate.console` | for every approved record that carries a console and every customer with a console-state object: `state` `ok`, `clientMissing`, `clientAmbiguous`, `clientMismatch`, `levelDiffers` (the written level is not the approved one, whatever it is: the levels have no order), `notConfirmed`, `unknownLevel`, `unreadable`, or `notVisible` (no object at all); `customer`; or `unknownConsole` with `console`, once per record, when the approved console is not the one the platform has: `keystone` (`horizon`, its former name, is accepted for one version). An approver may approve such a mark, so no Alert counts it |
| `krateo.gate.run` | `result` `success`, or `unknown` when a part could not be read; and the facts the Alerts count: `stale`, `abstainedTooLong`, `slotsTrouble`, `notPlaced` (how many), `invalid` (how many), `consoleNotOk`, `consoleNotConfirmed` and `consoleUnknown` (how many), `allReleased` with `allReleasedReason` (the reason a person wrote, one line of at most 200 characters) and `allReleasedSince` (from the program's status, null while it has not said so), `unreadable` |

A status is `stale`, never `ok`, when its `at` is older than `check.staleAfterSeconds` (300 by default), is missing, is not a time, or is more than a minute ahead of the check's clock (a wrong clock would otherwise read as fresh for as long as it runs ahead): a program that is stopped, crash-looping or hung leaves its last status behind. The limit is refused when it is below the larger of 3 times `interval` and `interval` plus `roundDeadline` plus `clientTimeout` (105 s with the defaults), because a healthy round that is slow can take that long.

| Alert | Fires | When |
|---|---|---|
| `gate-writer-abstaining` | at once | the program has abstained longer than `check.abstainAfterSeconds` (600) |
| `gate-writer-stale` | at once | the status is stale |
| `gate-slots-trouble` | at once | a slot is missing (seen by the check or by the program), or a slot or binding was changed by hand, a foreign slot, no free slot |
| `gate-invalid-declaration` | at once | an approved record's declaration cannot be used |
| `gate-console-not-ok` | at once | a console's sign-in level differs from the approved one: the client is missing, ambiguous, another client, or at another level, or the platform does not know the level |
| `gate-console-not-confirmed` | waits | the level is written but the identity provider has not confirmed it, or the state could not be read, in at least `waitRuns` runs within the look-back |
| `gate-not-placed` | waits | an approved gate is in no slot, in at least `check.alerts.waitRuns` runs (3) within the look-back of that many runs plus a minute |
| `gate-check-unreadable` | waits | a part could not be read, or the status is absent, in at least `waitRuns` runs within the same look-back |
| `gate-all-released` | at once | every gate is released by the key `all`; it lasts as long as the key, also while the program is off; the Alert's text is fixed, the reason and the time are in the run line and the status |
| `gate-check-silent` | | no success run line in the last `waitRuns` runs |

### The consoles: what the report shows and what it does not

The selfservice chart writes, for each customer with OpenStack sign-in through the platform's Keycloak, one ConfigMap in the broker namespace (label `krateo.io/purpose=console-state`) holding four strings: `clientId`, `found`, `written` and `confirmed`. The check reads those objects and nothing else about a customer. Two limits:

- **Age.** The object is as old as the customer's last render and carries no time of its own: it is the state as of the customer's last reconcile of the composition, not the state right now. `ok` means that at the customer's last reconcile the client carried the approved level and the identity provider had confirmed it.
- **A missing object gives no line.** A customer with OpenStack sign-in whose object is missing produces no `krateo.gate.console` line for that customer, and no Alert, as long as other customers have one; only when no customer has an object does the report say `notVisible`, and `notVisible` never fires. The check has no right to list the customers themselves, so it cannot know who should have an object.

An Alert that fires at once looks back two runs; the waiting ones need `waitRuns` run lines with the fault inside their look-back, so a fault the program corrects within a pass does not fire them.

A part that cannot be read is its own result, never "ok" and never "not placed". The check does not compare a slot's rule with the declaration (the program does, every round, and reports `SlotChangedByHand`) and does not compare the installer's own gated entries; both are not built.

## A released gate

A key `<record>.<capability>` in `gate-writer-releases` lifts that gate. While the key is there the gate is not written again, whether its record still approves it or not; the program reports it as `Released`. Remove the key to have the gate written again from the record.

## A free slot that holds a rule

A slot without an owner that holds a rule is not emptied first. If its content equals a gate that is wanted and not yet placed, the owner is put back on it (one write). Otherwise the missing gates are written first and the slot is emptied after that.

## Measured

On a kind cluster with the platform's composition controller (core-provider 2.13.192), on a machine with 4 CPUs, with the program's client at 20 requests a second: a round took about 0.1 s with 20 slots and about 8 s with 99 slots (`tookMillis` in the status, 24 samples each, 105 ms at most for 20 slots and 8003 ms for 99). With the status of a stopped program (the Deployment scaled to 0) the check reported `stale` 11 seconds after the start of the series with `check.staleAfterSeconds: 15` and `interval: 5s`, until the controller put the program back. A slot deleted while the program was down was reported by the check (`missing` 1, `slotsTrouble`). The Alerts' queries were run on ClickHouse 24.8 with run lines made by `evaluate.jq`: a fault in one run does not fire the waiting Alerts (two gates missing in one run, or two unreadable parts in one run, are one run line), the same fault in three runs does, and the Alerts that fire at once do so with one run line.
