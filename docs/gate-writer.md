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

With `consoleLevels.enabled` and with `report.enabled` it has a few more rights, all listed in "The levels of the consoles" and "The report for approvers" below. Otherwise, the program's ClusterRole grants `get` and `update` on `validatingadmissionpolicies` and `validatingadmissionpolicybindings`, by `resourceNames`,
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

Off by default (`check.enabled`, and `check.alerts.enabled` for the Alerts, which need the Alert kind). A read-only CronJob (every 5 minutes) reads the program's status and releases ConfigMaps, the slots one by one and the records, and prints JSON lines that the Alerts read; it writes nothing. Its rights are in `templates/check-rbac.yaml` and are tested: `get` of the policies by slot name, `get` and `list` of ConfigMaps in the records namespace, `get` of the two ConfigMaps of the program by name, `get` and `list` of ConfigMaps in the namespace of the console reports (`check.consoleNamespace`), and with `consoleReports.writers` `get`, by name, of the policy `krateo-console-reports-writers` and its binding; no Secret, no list of policies, no writing verb, and no right on any other kind.

Every line carries `run`, the id of the run (the Job's pod name). The check prints exactly one `krateo.gate.run` line per run, with the facts of the run in it, and the Alerts count those lines: a count is a count of runs, whatever the number of lines in a run.

| Line (`event`) | Says |
|---|---|
| `krateo.gate.writer` | `result`: `ok`, `abstaining`, `stale`, `absent` or `unreadable`; `ageSeconds` (now minus the status's `at`); `abstainingSeconds`; `allReleased` (the key `all` with a reason is set); `missing` (slots that do not exist: the larger of the program's count and the check's own); `findings`; `badFindings` (a slot or binding changed by hand, a foreign slot, no free slot) |
| `krateo.gate.record` | for every gate an approved record asks for: `placed`, `released` (the administrator's release is in force, by name or for every gate) or `notPlaced`; `state: invalid` for a record whose `approved.gate` cannot be used (not a JSON list of gates that each carry a `capability`, or the program reports `InvalidGate`); `result: unreadable` when a slot or the records could not be read |
| `krateo.gate.console` | for every approved record that carries a console and every report of that console: `state` `ok`, `clientMissing`, `clientAmbiguous`, `clientMismatch`, `levelDiffers` (the written level is not the approved one, whatever it is: the levels have no order), `notConfirmed`, `unknownLevel`, `unreadable`; `customer`; or `unknownConsole` with `console`, once per record, when no report of that blueprint names the approved console (an approved mark for `horizon`, the former name of `keystone`, is read as `keystone` for one version). An approver may approve such a mark, so no Alert counts it; or `notVerified`, instead of `ok`, while the rule for who may write a report is not in force (below), which no Alert counts either; or `unused`, for a listed customer that has the sign-in switched off; or `reportOutdated` with `customer` and no record, for a report that does not say whose console it is (written by an earlier version of the selfservice chart; the customer's next render replaces it), only while a record asks for a console |
| `krateo.gate.run` | `result` `success`, or `unknown` when a part could not be read; and the facts the Alerts count: `stale`, `abstainedTooLong`, `slotsTrouble`, `notPlaced` (how many), `invalid` (how many), `consoleNotOk`, `consoleNotConfirmed`, `consoleUnknown`, `consoleNotVerified` and `levelsNotCurrent` (how many), `allReleased` with `allReleasedReason` (the reason a person wrote, one line of at most 200 characters) and `allReleasedSince` (from the program's status, null while it has not said so), `unreadable` |

A status is `stale`, never `ok`, when its `at` is older than `check.staleAfterSeconds` (300 by default), is missing, is not a time, or is more than a minute ahead of the check's clock (a wrong clock would otherwise read as fresh for as long as it runs ahead): a program that is stopped, crash-looping or hung leaves its last status behind. The limit is refused when it is below the larger of 3 times `interval` and `interval` plus `roundDeadline` plus `clientTimeout` (105 s with the defaults), because a healthy round that is slow can take that long.

| Alert | Fires | When |
|---|---|---|
| `gate-writer-abstaining` | at once | the program has abstained longer than `check.abstainAfterSeconds` (600) |
| `gate-writer-stale` | at once | the status is stale |
| `gate-slots-trouble` | at once | a slot is missing (seen by the check or by the program), or a slot or binding was changed by hand, a foreign slot, no free slot |
| `gate-invalid-declaration` | at once | an approved record's declaration cannot be used |
| `gate-console-not-ok` | at once | a console's sign-in level differs from the approved one: the client is missing, ambiguous, another client, or at another level, or the platform does not know the level |
| `gate-console-not-confirmed` | waits | the level is written but the identity provider has not confirmed it, the state could not be read, or a report is out of date, in at least `waitRuns` runs within the look-back |
| `gate-not-placed` | waits | an approved gate is in no slot, in at least `check.alerts.waitRuns` runs (3) within the look-back of that many runs plus a minute |
| `gate-check-unreadable` | waits | a part could not be read, or the status is absent, in at least `waitRuns` runs within the same look-back |
| `gate-all-released` | at once | every gate is released by the key `all`; it lasts as long as the key, also while the program is off; the Alert's text is fixed, the reason and the time are in the run line and the status |
| `gate-check-silent` | | no success run line in the last `waitRuns` runs |

### The consoles: what the report shows and what it does not

The selfservice chart writes, for each customer with OpenStack sign-in through the platform's Keycloak, one ConfigMap (label `krateo.io/purpose=console-state`) holding six strings: whose console it is (`blueprint`, the name of the blueprint's record, and `console`, the console's name in the blueprint contract) and the state of its client (`clientId`, `found`, `written` and `confirmed`). The check reads those objects and nothing else about a customer.

**Which consoles there are comes from the reports**, not from a list in the check. A report counts only for the record it names as its blueprint, and only for the console it names: two blueprints whose consoles have the same name are each judged by their own reports. The chart that creates the sign-in client writes the report and fixes both names; the selfservice chart always writes `openstack` and `keystone`.

**The namespace.** The reports are in `krateo-system` by default. To give them a namespace of their own, in this order: `consoleReports.create: true` in this chart (it creates `consoleReports.namespace`, `krateo-console-reports`, and keeps it on uninstall); the platform key `console-reports-namespace` of the selfservice chart ([how to set a platform key](configuration.md#platform-settings-selfservice-platform-configmap)); then read the key in the ConfigMap `selfservice-platform`; and, once every customer has been rendered again, `check.consoleNamespace`. With the rule for who may write a report (next), set `consoleReports.writers` in the first step. The check's right to list ConfigMaps then ends in `krateo-system`. Until the last step an approved console shows as `unknownConsole`, never as `ok`.

**Who may write a report.** `consoleReports.writers` lists, for each blueprint, its consoles and the composition controller that writes its reports; the chart then renders the admission policy `krateo-console-reports-writers` for `consoleReports.namespace`. It is empty by default.

```yaml
consoleReports:
  create: true
  writers:
    - blueprint: openstack          # the blueprint's record
      consoles: [keystone]
      namespace: krateo-system      # of the controller's account
      plural: selfservicekrateoes   # of the kind; the account is <plural>-v<version with dashes>, and every version passes
```

- The rule covers every ConfigMap that is created or changed in the namespace, whatever its labels: it has to be a report with its label, by a listed controller, about a console of its own blueprint, and the two names in a report never change. So the namespace holds reports and nothing else. A write that touches neither data nor labels passes, and so does the cluster's own `kube-root-ca.crt`.
- Deletes are not matched. Removing a customer goes on; a report that is gone counts as unreported.
- A pool of controllers (`cdc-pool-...`) cannot be an entry, because its account does not say which blueprint it works for. If a blueprint that writes reports moves to a pool, its writes are refused with a sentence that says so: give it a controller of its own first.
- `namespace` and `plural` are those of the controller's account, as it runs on your platform. The account need not be in the namespace of the CompositionDefinition: with the definition in `krateo-bp-selfservice-krateo` and core-provider in `krateo-system`, the account is in `krateo-system`, as in the example. Read them, one line per version of the controller (`NAMESPACE`, and `ACCOUNT` up to `-v<version>`):

  ```sh
  kubectl get deploy -A -o custom-columns=NAMESPACE:.metadata.namespace,NAME:.metadata.name,ACCOUNT:.spec.template.spec.serviceAccountName | grep '<plural>-v'
  ```

  A wrong entry refuses the customers' next update, so compare before switching on.

The check says `ok` only when the live policy is the one this chart renders, its binding denies, and the report was created more than a minute after both. A policy judges writes and not what is already there, so switch it on before the first report. A report from before stays `notVerified` until it is deleted and written again.

Three limits:

- **The rule is read as it is at each round.** The check and the program compare the policy and its binding with the chart's when they run, and keep no history: a policy that is changed and put back between two rounds counts as in force throughout. Where the cluster keeps an audit log that covers admission policies, the change is recorded there.
- **Age.** The object is as old as the customer's last render and carries no time of its own: it is the state as of the customer's last reconcile of the composition, not the state right now. `ok` means that at the customer's last reconcile the client carried the approved level and the identity provider had confirmed it.
- **A missing object gives no line.** A customer with OpenStack sign-in whose object is missing produces no `krateo.gate.console` line for that customer, and no Alert, as long as other customers have one; only when no customer has one does the check say `unknownConsole`, which never fires. The check has no right to list the customers themselves, so it cannot know who should have an object. The levels (next) do compare with the list of customers.

### The levels of the consoles

With `consoleLevels.enabled` (off by default) the program also writes one ConfigMap, `blueprint-console-levels` in `consoleLevels.namespace` (`krateo-system`), so that a page can say whether this platform shows a console's sign-in level to be in force. It has one key per blueprint record that has a console, and the value is JSON:

```json
{"clientId":"keystone","mark":"gold","version":"1.4.0","digest":"sha256:...","applies":"no","enforced":"yes","checkedAt":"2027-01-15T08:00:00Z"}
```

**How to read it.** `enforced` counts only together with `checkedAt`: a key or a `checkedAt` that is missing, one that is no time, one older than 15 minutes, and one more than a minute ahead of the reader's clock all read as `notVerified`, whatever `enforced` says. So does any value a reader does not know. The program writes the time only in a round that judged the record, and renews it when it is 5 minutes old; a program that is stopped, or cannot read the records, leaves its last answer behind, and the answer ages.

**`mark`, `version` and `digest`** come from the approved record alone. `mark` is the level of the last approved version, with the version and digest it belongs to; `none` means that the approval of exactly that version took the level away; without a level so far the three are missing. They never change because something cannot be read.
A level is set or taken away only by an approval that two people made: the record has to name who submitted the version (`approved.submittedBy`; a record approved before that field existed: `chart.by`, as long as the approved
version is still the submitted one), and it must not be the approver. Otherwise the last mark stays and the answer is `notVerified`, `approval`.

**`applies`** comes from the setting `consoleLevels.apply`. It says nothing about whether a level is in force; only `enforced` does.

| `consoleLevels.apply` | `applies` | What the selfservice chart does |
|---|---|---|
| `always` | `yes` | applies the mark to every customer of the console (below) |
| `never` | `no` | the mark is recorded only; a level an approval had switched on goes |
| empty (the default) | `yes` if it was `yes` before, otherwise `notSet` | nothing new: what is applied stays, and nothing is applied for the first time |

Leaving the setting out is not a decision. Once a level is marked, the program then says `apply: notSet` for this record in its status (`consoles`) and in its log, until it is set to `always` or `never`.

**`enforced`**, the first case that fits:

| Case | `enforced` | `why` |
|---|---|---|
| the approved record carries a mark this platform cannot use (a level it does not know) | `notVerified` | `mark` |
| the approval sets or takes away a level, and the record names no submitter or the approver as submitter | `notVerified` | `approval` |
| the blueprint has several consoles and no mark says which one | `notVerified` | `consoles` |
| no entry in `consoleReports.writers` for this blueprint and console | `no` | `noWriter` |
| the rule for who may write a report is not in force as this chart renders it, or cannot be read | `notVerified` | `rule` |
| the reports cannot be read | `notVerified` | `reports` |
| the list of customers is not set, cannot be read, or has an entry that is not `<owner>.<instance>` | `notVerified` | `customers` |
| a listed customer has no report, or one from before the rule or its first minute | `notVerified` | `missing` |
| a customer's client is missing, there twice, or another one | `notVerified` | `client` |
| no customer has the console | `no` | `noCustomer` |
| a level is approved, and every customer's client is confirmed at one and the same other level; `level` names it | `no` | `platformLevel` |
| a level is approved, and not every customer's client carries it and is confirmed | `pending` | `open` |
| otherwise: every client is confirmed at the approved level, or no level is approved yet and every client is there | `yes` | |

A report counts also when its customer is not on the list, so a customer that was taken off the list and still has the console is judged. A listed customer that has the sign-in switched off reports `found: "unused"`; it is neither a fault nor a customer with the console.

`why` is one word and names no customer and no number, because everybody who submits a blueprint may read the ConfigMap. The customers behind it (at most 20 per case) are in the program's status, `consoles`, for administrators; `consolesError` there says why the levels were not judged or not written.

`platformLevel` is what one sees when the platform's own setting for the console names another level than the approved version: the platform's setting applies. It can also show for a short time after a level was changed, until
the first customer has the new one.

**When an approval switches a level on (`consoleLevels.apply`).** With `apply: always` the selfservice chart reads the key `openstack` of this ConfigMap in `krateo-system` and, if it says `applies: yes` and is about the console
`keystone`, gives the approved level to the OpenStack console of every customer, one after the other, with each customer's next render. A key under another record's name changes nothing at that console.

- **The platform key `openstack-console-requires-acr` wins** whenever it names a level. An approval never goes below it: a later version that asks for no level leaves the platform's one in force.
- **The approval of a later version without a level takes an approved level away**, for every customer.
- **Switching on, off or changing the level restarts the console and ends the open OpenStack sessions once.** The page on which somebody approves has to say so before the click, and that it concerns every customer.
- **The levels count only under their rule.** The selfservice chart uses the ConfigMap while the policy `krateo-console-levels-writer` and its binding are there as this chart installs them, and only an answer written since. Otherwise the
  level is unknown. The selfservice controller reads the cluster's ValidatingAdmissionPolicies and their bindings for this, as lists and read-only.
- **What is unknown changes nothing.** If the ConfigMap or the key is missing, cannot be read or does not count, a console keeps the level an approval gave it. Restore the ConfigMap before creating a customer: a new one gets the approved
  level with its first render after that, and until then the answer is never `yes`.
- **An approval does not stop a customer's update.** If the platform's step-up is off, or the customer's OpenStack or federation release is too old for a level ([docs/openstack-sso.md](openstack-sso.md#a-level-from-an-approved-blueprint-version)), the
  level is not applied and the answer stays `pending`.
- **Before the platform's step-up is switched off, take the approved level away** (the way back below, with `""` in step 1), and wait until no customer's OpenStack client holds a minimum level. With the level still in force, the render of every such
  customer stops with a sentence that says so: the console goes on asking for the code, and the customer gets no update until `parent-sso-step-up` is `"true"` again.
- It needs `consoleLevels.namespace: krateo-system`, and every `acr` in `levels` written with letters, digits, dot, underscore and dash only (at most 64); the chart refuses anything else.

**The way back** while an approved level is in force, in this order:
1. Set the platform key `openstack-console-requires-acr`: to the level if the consoles are to go on asking for it, to `""` if not. Wait until every customer has been rendered again.
2. Set `consoleLevels.apply: never` (leaving it out changes nothing) and wait until the key says `applies: no`. With the key at the level nothing changes at the consoles; with `""` the level goes now, customer by customer.
3. Only then switch the program off or install an older release.

Without step 1 the render of every customer whose console has the level stops with a sentence that names the key. The order shows that sentence when core-provider's `errorTexts` lists this chart's version; otherwise it shows the file
`templates/parent-sso.yaml` and a line. The level stays in force, but those customers get no update until the key is set. Switching the program off without step 2 leaves the last approved level applied.

**The list of customers** comes from a place the reports do not come from. An entry of `consoleReports.writers` names it, one of the two:

```yaml
      customers: {namespace: krateo-system, configMap: selfservice-platform, key: openstack-sso-tenants}   # a comma-separated list of <owner>.<instance>
      reports: [identity-admin]                                                                            # or the names of the reports, for a console that is there once
```

**Who may write it.** The policy `krateo-console-levels-writer` lets only the program's account write the data. Creating the ConfigMap empty (the chart does), changing a label and deleting it pass; a ConfigMap that is gone reads as `notVerified`. It is kept on uninstall and then ages like any other old answer.

**Rights.** The program: `get` and `update` of this ConfigMap and `get` of the list's ConfigMap, by name; `list` of ConfigMaps in the namespace of the reports; `get` of the policy for the reports and its binding, by name. The check: `get` of this ConfigMap, by name. It prints one `krateo.gate.levels` line per key, `state` `current` or `notVerified` by the rule above (or `absent` or `unreadable` for the ConfigMap), and the run line counts those that no longer count (`levelsNotCurrent`). No Alert counts them: a stopped program has an Alert of its own.

An Alert that fires at once looks back two runs; the waiting ones need `waitRuns` run lines with the fault inside their look-back, so a fault the program corrects within a pass does not fire them.

A part that cannot be read is its own result, never "ok" and never "not placed". The check does not compare a slot's rule with the declaration (the program does, every round, and reports `SlotChangedByHand`) and does not compare the installer's own gated entries; both are not built.

## The report for approvers

With `report.enabled` (off by default) the program writes, after every round, which critical actions are in force into one object that approvers may read: `critical-actions` in `krateo-system`, kind `CriticalActionReport`
(`blueprints.krateo.io/v1alpha1`). The program's own status stays for administrators.

```yaml
status:
  startedAt: "2027-01-15T08:00:00Z"
  endedAt: "2027-01-15T08:00:01Z"
  complete: true
  allReleased: false
  records:
    - name: shop
      approvedDigest: sha256:...      # the approval this round judged
      declaration: Usable
      actions:
        - {name: delete-shop, state: InForce}
```

**How to read it.** Only `InForce` means that the platform refuses the action without the confirmation, and it counts only when `complete` is true, `endedAt` is fresh (at most 5 minutes old and at most one minute ahead of the
reader's clock) and `approvedDigest` is the record's `approved.digest`. Everything else reads as not confirmed: no object, no `status`, a read that is refused, a word the reader does not know.

| `state` | Meaning |
|---|---|
| `InForce` | this round read the slot: it holds exactly the rule of `approvedDigest`, with the fixed binding |
| `Pending` | written or put right in this round; the next round reads it |
| `Released` | an administrator released it, alone or with all others (`allReleased`) |
| `SlotsFull` | there is no free slot |
| `ForeignObject` | the slot holds the rule of another record with this name |
| `EarlierRule` | a rule from an earlier approval still applies, and no usable approval stands behind it |
| `Unknown` | everything else |

`declaration` is `Usable`, `Unusable` (approved, and its actions cannot be used), or, only while a slot still holds a rule of the record, `NotApproved` or `RecordGone`. Every approved record is listed, also one without a critical
action (`actions: []`); a submission that waits for its approval is not. An `approvedDigest` that is no `sha256:` digest is left out.

- **A round that could not read or write everything** says `complete: false`, and every action in it is `Unknown`; without the records the list is empty. Nothing of an earlier round is repeated.
- **A program that is stopped** leaves the last report behind, and its `endedAt` ages. A report that could not be written is named in the next `gate-writer-status` (`reportError`) and changes no gate.
- **It holds no text a person typed**, no person, no group, no level and no slot. The kind refuses every other word, and the program writes with strict field validation, so an unknown field is refused and not dropped.

**Two charts.** `gate-writer-crd` ships the kind and the approvers' right, and is installed before `gate-writer`, which creates the object. `approverGroups` of `gate-writer-crd` may `get` the one object by name: no `list`, no
`watch`, nothing else of the gate writer. Empty (the default), nobody may. The right does not depend on `report.enabled`, so with the report switched off a read answers NotFound and not Forbidden.

**The list has to be the one of `blueprint-rollout`** (`approverGroups` there). Neither chart sees the other's, so compare them after every change of one: `hack/check-approver-groups.sh` prints `SAME`, or a line for each
group that is only on one list, and ends with 1.

**Who may write it.** The policy `krateo-critical-action-report` refuses every write of the status but the program's, administrators included. The program may `get` the object and `update` its status, by name.

**The way back.** `report.enabled: false` removes the object, the policy and the program's right; then remove `gate-writer-crd`, which takes the kind and the approvers' right with it. No gate changes, and nothing is kept.

## A released gate

A key `<record>.<capability>` in `gate-writer-releases` lifts that gate. While the key is there the gate is not written again, whether its record still approves it or not; the program reports it as `Released`. Remove the key to have the gate written again from the record.

## A free slot that holds a rule

A slot without an owner that holds a rule is not emptied first. If its content equals a gate that is wanted and not yet placed, the owner is put back on it (one write). Otherwise the missing gates are written first and the slot is emptied after that.

## Measured

On a kind cluster with the platform's composition controller (core-provider 2.13.192), on a machine with 4 CPUs, with the program's client at 20 requests a second: a round took about 0.1 s with 20 slots and about 8 s with 99 slots (`tookMillis` in the status, 24 samples each, 105 ms at most for 20 slots and 8003 ms for 99). With the status of a stopped program (the Deployment scaled to 0) the check reported `stale` 11 seconds after the start of the series with `check.staleAfterSeconds: 15` and `interval: 5s`, until the controller put the program back. A slot deleted while the program was down was reported by the check (`missing` 1, `slotsTrouble`). The Alerts' queries were run on ClickHouse 24.8 with run lines made by `evaluate.jq`: a fault in one run does not fire the waiting Alerts (two gates missing in one run, or two unreadable parts in one run, are one run line), the same fault in three runs does, and the Alerts that fire at once do so with one run line.
