### Changed
- **The Git server of customers' connections is one bare host name.** `serverHost` in `git-connection-platform` with a scheme,
  port, path, list or wildcard is refused when it is written (with `gitConnections.enabled` in `tenant-admission`) and by the
  `git-connection` chart. Leave it out for `github.com`. See `git-connection/README.md`.
