### Fixed
- **A break-glass grant is usable the moment it is Active.** The controller now creates the binding before it writes phase `Active`, so a person who connects right after approval no longer gets "Forbidden" for up to one pass interval. If the binding cannot be created the grant stays `Approved` and the next pass retries; the expiry is still `now + duration` taken at activation.
