### Added
- **`git-provider-token` grants External Secrets a token for the store's own account.** A Role and RoleBinding `<tokenSecretName>-reader-token` let External Secrets' controller
  sign in as the store's reader account, and as no other. The controller's ServiceAccount is the new value `externalSecretsController` (`name`, `namespace`; default
  `external-secrets` in `krateo-system`): set it where External Secrets runs elsewhere. Nothing is rendered with `tenantStore.enabled: false`. See `git-provider-token/README.md`.
