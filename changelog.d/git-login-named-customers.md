### Breaking
- **The platform's Git login is only handed to the customers named in the platform settings.** Name them in the key
  `git-provider-token-tenants` of `selfservice-platform` (comma separated `<owner>.<instance>`) before upgrading; absent or
  empty, nobody gets it. Adding or removing a name changes no control plane setting.
