### Added
- **A new chart, `git-connection`: one customer's own Git organization**, connected after proof of ownership, with a short-lived token only that customer's namespace can read. See `git-connection/README.md`.
- **`tenant-admission` can keep a Git connection from being deleted by hand** (`gitConnections.enabled`, off by default). Switch it on together with `git-connection`.
