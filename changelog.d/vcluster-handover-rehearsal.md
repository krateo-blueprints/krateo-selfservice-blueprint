### Added
- **A rehearsal of the child substrate roll on a throw-away cluster.** The new `vcluster-handover-rehearsal-kind` workflow
  runs the real core-provider, the published vcluster charts and the published `selfservice-krateo`, `child-platform-profile` and
  `child-platform-profile-crd` charts through the sequence an operator follows to move a live child from vcluster 0.36.0 to 0.37.9:
  the `vcluster` definition moves with `upgradePolicy: Manual`, the parent composition is paused, the `selfservice-krateo`
  definition and the profile move together, then the parent is unpaused. It checks that the release is upgraded in place (no
  uninstall), that the child's disk and the data written in the child survive, that the control plane restarts once, and that the
  child runs the pinned images. A final step flips the definition to `Automatic` and checks the old version is pruned from the served versions without touching the
  child; whether the old controller Deployment is also removed is only recorded, because of a known core-provider defect (the clean-up
  check for a version that changed under `Manual` runs once and is not retried; harmless, the old version is no longer served and has no
  instances). A second job runs the same sequence with `upgradePolicy: Automatic` as a control and prints what really happens to the child. Both jobs
  end with an evidence block (timestamps, disk and object identities before and after, helm history, the controllers' delete lines).
