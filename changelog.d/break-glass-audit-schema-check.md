### Added
- **The break-glass audit records are checked against the audit library's own check.** The audit suite's records go through `auditschema check -writer controller` (audit v0.32.0) in CI: every record must pass, all five steps (request, approval, denial, revoke, end) must have been checked, and a planted record without its outcome must fail.
