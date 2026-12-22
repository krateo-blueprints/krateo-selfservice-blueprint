### Fixed
- **The consent to end trial tenants is also asked for when the render cannot see the cluster.** `trial.acceptEndingAtHours` was only demanded when the
  render could list the tenant namespaces. A render that lists none (`helm template`, a GitOps renderer without the right to list Namespaces) counted zero
  tenants and let a first length with `dryRun: false` through, so the reaper would have ended every trial tenant older than the length at its next pass.
  Such a render now treats the tenants as unknown and asks for the same consent; the message says it could not see the cluster.

  **Before you upgrade.** `dryRun` is `true` by default; set it to `false` only after reading the reaper's "would tear down" lines, together with
  `trial.acceptEndingAtHours` equal to `trial.durationHours`.
