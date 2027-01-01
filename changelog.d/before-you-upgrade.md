- **Before you upgrade.** From a version before 0.2.177: name every customer who has the platform's Git login in the platform key
  `git-provider-token-tenants` first, on the `Installer` object; check that the ConfigMap `selfservice-platform` shows the names, then
  raise the version. `hack/check-git-login.py` lists the customers who are missing. Before going back to a version before 0.2.178,
  empty `childKrateo.installer.platforms`. The platform installer must carry this release's component entry, which has one more status field.
