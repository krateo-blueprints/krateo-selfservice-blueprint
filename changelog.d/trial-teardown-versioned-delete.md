### Fixed
- **The trial teardown deletes the SelfserviceKrateo CRs through the version they run.** (trial-reaper) A write that names no version goes through the oldest served version and moves an instance back; the delete now names the version in the label `krateo.io/composition-version`, and a CR without a usable label is not deleted (the pass fails and tries again).
