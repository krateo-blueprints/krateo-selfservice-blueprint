### Added
- **A daily light check of the ClickHouse backup sets.** `restore-check-probe` runs every day with the same read-only key, finds the newest complete backup of each enabled set with the same rule as the weekly restore, reads its `metadata.json` and checks its age, without restoring anything. It raises an alert when no backup can be listed or read, or the newest one is too old, so backups hidden by a holder of the backup writer's key are noticed in a day, not at the next weekly restore. `probe.enabled` (default true) only matters while a ClickHouse set is on; installs without one render unchanged.

### Changed
- **restore-check uses the same `alpine/k8s` tools image as the other charts** (1.37.4, pinned by version and digest), instead of 1.36.5.
