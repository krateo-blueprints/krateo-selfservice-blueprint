### Added
- **ChildPlatformProfile: `childAccess.readers` names who may read the child access Secret.** A list of `{namespace, name}`, exact
  ServiceAccount names on the parent, empty by default. Each gets `get` on that one Secret of every tenant and nothing else, so a
  reader needs no policy or wider right of its own. `childAccess.collectorServiceAccount` is **deprecated**: it still counts while
  `readers` is empty, and the next version drops it. Apply child-platform-profile-crd before the profile. See `docs/child-access.md`.
