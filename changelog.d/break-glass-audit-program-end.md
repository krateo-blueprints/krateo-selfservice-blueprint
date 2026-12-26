### Changed
- **An access the break-glass controller ends early is recorded as a revoke.** When the controller takes a grant away before its time because its scope changed or was removed, the record is `grant.revoke` with no person's name (it was `grant.expire`, which now means only that the time ran out). The records are checked against audit v0.35.0-rc.1.
