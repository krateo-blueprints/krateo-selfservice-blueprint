### Added
- **A one-off job points existing tenant namespaces and layouts at the other sign-in trigger.** `relabel.mode` is `off` by default, `report` writes nothing,
  `apply` changes the trigger labels and nothing else, and starts only when the admission policy that comes with it answers. See `docs/sign-in-trigger.md`.
