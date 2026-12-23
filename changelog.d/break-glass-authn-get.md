### Fixed
- **Sign-in on a new installation no longer depends on a Role of authn's own in the break-glass credentials namespace.** The Role `authn-credentials` that this chart creates there now also lets authn `get` a Secret (still no list, no watch, no update). This chart owns the namespace and every right in it.
