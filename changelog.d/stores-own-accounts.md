### Added
- **The log shipper, `git-connection` and `restore-check` grant External Secrets a token for the store's own account.** Each makes a Role and RoleBinding beside the store's account
  (its name plus `-token`) that let External Secrets' controller sign in as that account, and as no other. The controller's ServiceAccount is `external-secrets` in `krateo-system` by
  default. Where External Secrets runs elsewhere, set it once per chart: `externalSecretsController` in the `ChildPlatformProfile` (log shipper) and in the values of `restore-check`,
  and the keys `externalSecretsControllerName` and `externalSecretsControllerNamespace` of the ConfigMap `git-connection-platform` (`git-connection`).
