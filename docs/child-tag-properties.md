---
type: Decision
title: Tags as GitHub custom properties, the child side
description: How a child gets the list of tag keys the platform mirrors to GitHub custom properties (host ConfigMap synced from the parent) and the RepoCustomPropertyValue kind on its github-provider-kog, and what turns it on.
tags: [github, tags, custom-properties, github-provider-kog, vcluster]
timestamp: 2026-12-21T00:00:00Z
---

# Tags as GitHub custom properties, the child side

## What turns it on, per child

The wiring is part of the vcluster configuration and depends on one thing; the data depends on a second.

**The wiring: the child's installer tag.** It is at least the constant `$minInstallerTagProps` in `chart/templates/vcluster.yaml`. A constant,
not a value: which installer tag pins what is a fact, and an operator-settable floor is one more knob to set wrong. It is `0.3.927`, the first
installer tag that pins `github-provider-kog-config` 0.26.0 or later and a `github-provider-kog` that serves
`RepoCustomPropertyValue` on a valid `oasgen-provider` pair: chart 0.23.0 on oasgen [1.8.6, 1.14.0), or 0.24.0 and later on oasgen
1.14.0 and later (chart before 0.24.0 on oasgen 1.14.0 or later leaves the Collaborator, PullRequest and UserRepository lookups
Indeterminate). `hack/check-child-tag-properties-pin.sh` unpacks the installer chart at the constant's tag and at the profile's installer
tag and fails unless they pin that, so the constant cannot drift from the real pins. From that tag on, `templates/vcluster.yaml` renders
three things for the child, whether or not the parent has published a list:

- A static `sync.fromHost.configMaps` mapping of the host ConfigMap `<cluster>-tag-properties` to `krateo-system/cmp-tag-properties` in the
  child. The mapping names the object, never its content, and a mapping whose host ConfigMap does not exist syncs nothing (the route the
  trial facts and the credit state take, `<cluster>-trial-info` and `tenant-credit`).
- `RepoCustomPropertyValue` added to the child's `github-provider-kog` kinds, next to `Repository` and `PullRequest`. This adds one controller
  per tenant, which counts against the tenant's pod quota.
- `componentValues.github-provider-kog-config.kinds: [Repository, PullRequest, RepoCustomPropertyValue]`, so the existing config release
  renders the kind's `RepoCustomPropertyValueConfiguration` too (the chart's default list, and so the output below the constant, is
  `[Repository, PullRequest]`). The installer schema must declare that key at the pinned tag; the 0.26.0 pin is what adds it.

A child on an older installer gets none of this, even while the parent publishes the list.

**The data: the parent's list.** The parent keeps ConfigMap `cmp-tag-properties` (key `keys`: the tag keys the platform mirrors, comma
separated) in the broker namespace. While it exists, a child at or above the constant also gets the host copy `<cluster>-tag-properties` in
the tenant's namespace, which the mapping above carries into the child. The ConfigMap and its content are outside the vcluster
configuration.

## Publishing or taking back the list does not touch the vcluster configuration

vcluster hashes its configuration, and a changed hash restarts the tenant's control plane. The wiring above is rendered for the installer
version alone, so publishing the list, changing the keys, or taking the list back changes only the host ConfigMap and never the
configuration: no tenant restarts. The change that introduced the wiring did change the configuration, once, for each tenant whose installer is
at or above the constant, when that tenant moved to this chart version (each such tenant's control plane restarts once then, with or without a
published list). `hack/vcluster-config-determinism.sh` proves the rest: it renders the Vcluster spec for the same tenant and installer with
and without the published list (sides a and e of `chart/tests/vcluster_config_determinism_*_test.yaml`) and fails unless the two are
byte-identical, and it carries a control that puts the old, list-dependent rendering back and must see the two differ.

The host copy carries the parent's entries `keys` and, when the parent publishes display names, `names` (JSON text, key to `{en, it}`), and nothing else of the parent's ConfigMap. `names` is data only: it never enters the vcluster configuration, so publishing, changing or taking back names restarts no tenant (`hack/vcluster-config-determinism.sh`, side f).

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
