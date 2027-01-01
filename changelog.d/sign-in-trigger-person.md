### Added
- **tenant-onboarding and user-layouts can start from authn's Person object.** `trigger: person` needs authn 0.122.0, and the policies then need fewer
  rights; the default stays `secret` and nothing changes by itself. The render checks authn's settings first. `compare.enabled` records what each trigger would do
  without doing it. See `docs/sign-in-trigger.md`.
