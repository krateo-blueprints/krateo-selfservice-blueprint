---
type: Decision
title: Tags as GitHub custom properties, the child side
description: How a child gets the list of tag keys the platform mirrors to GitHub custom properties (host ConfigMap synced from the parent) and the RepoCustomPropertyValue kind on its github-provider-kog, and what turns it on.
tags: [github, tags, custom-properties, github-provider-kog, vcluster]
timestamp: 2026-12-21T00:00:00Z
---

# Tags as GitHub custom properties, the child side

## What turns it on, per child

Two things, both read at render, no manual ordering:

1. The parent keeps ConfigMap `cmp-tag-properties` (key `keys`: the tag keys the platform mirrors, comma separated) in the broker namespace.
2. The child's installer tag is at least the constant `$minInstallerTagProps` in `chart/templates/vcluster.yaml`. A constant, not a value:
   which installer tag pins what is a fact, and an operator-settable floor is one more knob to set wrong. It is empty (closed for every child)
   until an installer tag pins `github-provider-kog-config` 0.26.0 or later and a `github-provider-kog` that serves
   `RepoCustomPropertyValue` on a valid `oasgen-provider` pair: chart 0.23.0 on oasgen [1.8.6, 1.14.0), or 0.24.0 and later on oasgen
   1.14.0 and later (chart before 0.24.0 on oasgen 1.14.0 or later leaves the Collaborator, PullRequest and UserRepository lookups
   Indeterminate). `hack/check-child-tag-properties-pin.sh` unpacks the installer chart at the constant's tag and at the profile's installer
   tag and fails unless they pin that, so the constant cannot drift from the real pins.

When both hold, `templates/vcluster.yaml` does three things for that child, and otherwise none, so a child on an older installer gets
nothing even while the ConfigMap exists:

- A host copy `<cluster>-tag-properties` in the tenant's namespace, plus a static `sync.fromHost.configMaps` mapping to
  `krateo-system/cmp-tag-properties` in the child. The mapping names the object, never its content, so a changed key list does not change
  the vcluster config (the route the trial facts and the credit state take).
- `RepoCustomPropertyValue` added to the child's `github-provider-kog` kinds, next to `Repository` and `PullRequest`.
- `componentValues.github-provider-kog-config.kinds: [Repository, PullRequest, RepoCustomPropertyValue]`, so the existing config release
  renders the kind's `RepoCustomPropertyValueConfiguration` too (the chart's default list, and so the output with the gate closed, is
  `[Repository, PullRequest]`). The installer schema must declare that key at the pinned tag; the 0.26.0 pin is what adds it.

The app-with-repo blueprint reads `cmp-tag-properties` from the child's `krateo-system` and writes one `RepoCustomPropertyValue` per tag.
The child's token must carry the repository custom-properties permission (`git-provider-token` `permissions.repository_custom_properties:
write`) or every value write is refused 403: set it where the parent's git-provider-token is released, together with the switch that
publishes the ConfigMap.

## Removing a tag key

Removing a key from the tag policy removes it from the generated list, so no new value is written, but the GitHub definition is orphaned on
purpose (deleting a definition deletes its values on every repository). An organization owner deletes the definition by hand in the
organization's custom properties settings.

## Tokens

The tenant token stays repository-level (git-provider-token, `permissions.repository_custom_properties: write`). The organization-level
definitions are written by a separate parent-only token (`tenantStore.enabled: false`) that no tenant namespace can read.
