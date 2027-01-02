### Changed
- **tenant-onboarding: the quota's room for a control plane's rollout is counted from the `Vcluster` compositions, not from Helm
  release Secrets.** The figures stay the same: a Deployment with its `<child>-etcd` StatefulSet counts when a `Vcluster` in the
  namespace carries the label `krateo.io/release-name: <child>`, which the selfservice chart sets on every child. The policy needs
  fewer rights for it: `list` on `vclusters` and `get` on that one CustomResourceDefinition. A pair that no composition names is
  reported on the quota as `not counted (no Vcluster composition)`. See `docs/tenant-onboarding.md`, "Quota for an etcd child's rollout".
