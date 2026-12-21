---
type: Decision
title: Tags as GitHub custom properties, the child side
description: How a child gets the list of tag keys the platform mirrors to GitHub custom properties (host ConfigMap synced from the parent) and the RepoCustomPropertyValue kind on its github-provider-kog, and what turns it on.
tags: [github, tags, custom-properties, github-provider-kog, vcluster]
timestamp: 2026-12-21T00:00:00Z
---

# Tags as GitHub custom properties, the child side

## What turns it on, per child

Three things, all read at render, none a manual ordering:

1. The parent keeps ConfigMap `cmp-tag-properties` (key `keys`: the tag keys the platform mirrors, comma separated) in the broker namespace.
2. The child's installer tag is at least `childKrateo.tagProperties.minInstallerVersion` (ChildPlatformProfile, empty = closed).
3. That floor is a real pin: `hack/check-child-tag-properties-pin.sh` reads the installer chart at the floor tag and at the profile's installer
   tag and refuses unless `github-provider-kog` serves `RepoCustomPropertyValue` on a valid `oasgen-provider` pair: chart 0.23.0 on oasgen
   [1.8.6, 1.14.0), or chart 0.24.0 and later on oasgen 1.14.0 and later. Chart before 0.24.0 on oasgen 1.14.0 or later leaves the
   Collaborator, PullRequest and UserRepository lookups Indeterminate and is refused.

When all three hold, `templates/vcluster.yaml` does three things for that child, and otherwise none, so a child on an older installer
gets nothing even while the ConfigMap exists:

- A host copy `<cluster>-tag-properties` in the tenant's namespace, plus a static `sync.fromHost.configMaps` mapping to
  `krateo-system/cmp-tag-properties` in the child. The mapping names the object, never its content, so a changed key list does not change
  the vcluster config (the route the trial facts and the credit state take).
- `RepoCustomPropertyValue` added to the child's `github-provider-kog` kinds, next to `Repository` and `PullRequest`.
- The `child-tag-properties` chart as its own `helm[]` entry. No chart ships `RepoCustomPropertyValueConfiguration`, and the kind's CRD
  appears only once the provider serves it, so the entry is retried until it does (init manifests apply once, before any CRD). It reads the
  child's `git-provider-credentials` Secret and carries the name the child's other Configurations use, `github-blueprints-config`.

The app-with-repo blueprint reads `cmp-tag-properties` from the child's `krateo-system` and writes one `RepoCustomPropertyValue` per tag.

## Tokens

The tenant token stays repository-level (git-provider-token, `permissions.repository_custom_properties: write`). The organization-level
definitions are written by a separate parent-only token (`tenantStore.enabled: false`) that no tenant namespace can read.
