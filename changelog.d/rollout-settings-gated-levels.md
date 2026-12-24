### Added
- **The approval levels in the read-only settings.** The ConfigMap `blueprint-rollout-settings` gains the key `gatedActionLevels`: a JSON array, sorted, of the keys of `gatedActions.levels` and nothing else. It is rendered from the same values as the record guard's level check, in the same object the portal already reads (key `approverGroups`), so no new object and no new right.
