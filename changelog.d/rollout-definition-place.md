### Added
- **The blueprints of the rollout can be registered where teams inside a customer's platform can use them.** A new list in the `ChildPlatformProfile`,
  `childKrateo.blueprintRollout.platforms`, sets for one platform the namespace of the blueprints: `krateo-system` (the default, nothing
  changes) or `krateo-catalog`. Write the entry before the platform is ordered; a change on a platform that already has blueprints is
  refused. See `docs/blueprint-rollout.md`.
