### Fixed
- **The rollout guard no longer refuses every write once the ConfigMap holds about 50 blueprints.** The policy exceeded Kyverno's per-request CEL cost limit as the ConfigMap grew, so even an ordinary key was refused. It now works out only the blueprints a write changes and reads keys by index. Measured on kind with 50 tenants: 500, 1500 and 2800 blueprints admit an ordinary key, one blueprint and a stage raise in under 0.6 s.

### Added
- **`maxChangedBlueprints` (default 200).** A write that changes more blueprints than this is refused with `this write changes N blueprints; at most 200 may change in one write. Split it.`, never by the evaluator's cost limit (320 changed at once passed at 1500 blueprints, 640 did not). The platform's own writers change one blueprint per write. A new CI job (`blueprint-rollout-scale-kind`) runs 500 blueprints and 50 tenants, a write at the limit and one above it. See "Limits and scale" in `docs/blueprint-rollout.md`.
