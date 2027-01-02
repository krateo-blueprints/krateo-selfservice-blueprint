### Added
- **Approvers can read which critical actions are in force.** With `report.enabled` (off by default) the gate writer writes the object `krateo-system/critical-actions` (kind `CriticalActionReport`) after every round: per
  approved blueprint the digest it judged and, per action, one word (`InForce`, `Pending`, `Released`, `SlotsFull`, `ForeignObject`, `EarlierRule` or `Unknown`). An admission policy lets only the program write it.
- **New chart `gate-writer-crd`**: the kind, and the right of `approverGroups` to read that one object. Install it before `gate-writer`, with the same groups as `approverGroups` of `blueprint-rollout`;
  `hack/check-approver-groups.sh` compares the two lists on a cluster. Removing the chart removes both.
