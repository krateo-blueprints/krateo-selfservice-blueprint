### Changed
- **Docs: a host Secret that a child pod uses is synced in two directions, so update it in place.** `docs/child-admin-password.md` now records, as an
  observation from vcluster 0.37.9, that a `fromHost`-mapped Secret that a child pod references is also synced back by the toHost secrets syncer, that deleting
  and re-creating it under a running consumer can rarely leave a stale child copy, and the rule: patch in place, or stop the consumer first.
