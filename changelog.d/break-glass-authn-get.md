### Changed
- **The break-glass credentials namespace Role for authn grants `get` and `create` on Secrets.** `delete` is no longer part of it; there is still no list, watch or update. The controller keeps its own Role for deleting.
