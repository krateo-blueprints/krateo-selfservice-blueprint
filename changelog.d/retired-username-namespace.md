### Added
- **tenant-onboarding marks the namespace of a deleted account.** With `trigger: person` and authn 0.123.0 the namespace of a retired username gets the annotation
  `krateo.io/tenant-retired`, and the account's issuer and id leave it in the same update. Everything else stays. A later person of the same name gets
  nothing until an administrator has deleted the namespace. See `docs/tenant-onboarding.md`.
