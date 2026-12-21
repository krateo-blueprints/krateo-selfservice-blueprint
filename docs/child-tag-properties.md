---
type: Decision
title: Tags as GitHub custom properties, the child side
description: How a child gets the list of tag keys the platform mirrors to GitHub custom properties (host ConfigMap synced from the parent) and the RepoCustomPropertyValue kind on its github-provider-kog, and what turns it on.
tags: [github, tags, custom-properties, github-provider-kog, vcluster]
timestamp: 2026-12-21T00:00:00Z
---

# Tags as GitHub custom properties, the child side

## What turns it on

The parent keeps a ConfigMap `cmp-tag-properties` (key `keys`: the tag keys the platform mirrors, comma separated) in the broker
namespace. While it exists, `templates/vcluster.yaml` does two things for every child, and when it is absent it does neither (the
rendered output is unchanged):

1. It renders a host copy `<cluster>-tag-properties` in the tenant's namespace and adds a static `sync.fromHost.configMaps` mapping to
   `krateo-system/cmp-tag-properties` in the child. The mapping names the object, never its content, so a changed key list does not change
   the vcluster config. This is the route the trial facts and the credit state already take.
2. It adds `RepoCustomPropertyValue` to the child's `github-provider-kog` kinds, next to `Repository` and `PullRequest`.

The app-with-repo blueprint reads `cmp-tag-properties` from the child's `krateo-system` and writes one `RepoCustomPropertyValue` per tag.

## Order

The child installer's `github-provider-kog` must carry that kind (chart 0.24.0 or later, which needs oasgen-provider 1.14.0 or later) and
its config chart must render a `RepoCustomPropertyValueConfiguration`. Until the installer pins are there, the parent ConfigMap must not
be created: a kind list the provider does not know is not a no-op.

## Tokens

The tenant token stays repository-level (git-provider-token, `permissions.repository_custom_properties: write`). The organization-level
definitions are written by a separate parent-only token (`tenantStore.enabled: false`) that no tenant namespace can read.
