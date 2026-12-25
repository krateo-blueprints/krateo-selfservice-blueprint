---
type: Decision
title: GitHub property definitions (the organization side of tags as custom properties)
description: The github-property-definitions platform chart defines one GitHub custom property per tag key, once per organization on the parent, with a token no tenant can read; why each is orphaned, never required, and editable by repository actors.
tags: [github, tags, custom-properties, github-provider-kog, platform-chart]
timestamp: 2026-12-21T00:00:00Z
---

# GitHub property definitions

A PLATFORM singleton, installed once on the parent. It renders, from `files/tag-properties.yaml` (a verbatim copy of the file the tag
governance generator writes from the tag policy, so the policy and the definitions cannot disagree; `files/VENDORED` holds its sha256: the vendored file is checked by its content, and CI refuses a copy that differs), one `CustomProperty` per tag key and a `CustomPropertyConfiguration` that reads the
organization token.

- **`values_editable_by: org_and_repo_actors`.** The tenants' token holds only the repository-level custom-properties permission, which
  writes a value only when the property allows repository actors. With `org_actors` every tenant write is refused.
- **`required: false`.** A required property applies to every repository of the organization, not only the ones the platform creates.
- **`krateo.io/deletion-policy: orphan`.** Deleting a `CustomProperty` deletes the definition and the value on every repository of the
  organization, so removing the CR or the chart must leave the definition on GitHub.
- **A separate token, and the config chart.** Writing definitions needs the organization-level permission, so the parent has a second
  instance of the `git-provider-token` component, named `definitions`, with `tenantStore.enabled: false` and exactly the permissions
  `permissions.metadata: read` and `permissions.organization_custom_properties: admin` (a parent-only token has no default permission, and a
  `null` does not remove one: the API server drops it; no `tokenStoreName` is needed). It has no store, so no tenant namespace can read it, and it keeps its token in
  Secret `github-property-definitions-token` (key `token`) in `krateo-system`. A second release of `github-provider-kog-config` (0.26.0 or
  later) on the parent renders the `CustomPropertyConfiguration` (this chart renders none):
  `kinds: [CustomProperty]`, `secretName: github-property-definitions-token`, `secretKey: token`, and `configurationName` equal to this
  chart's. That release only renders when the parent's `github-provider-kog` also serves `CustomProperty` in its `kinds`; both are the
  installer's to configure on the parent, not this chart's.
- **`publishToChildren`** (default off) also keeps ConfigMap `cmp-tag-properties`, the key list each child at or above the installer floor
  receives as a host ConfigMap (see [child-tag-properties.md](./child-tag-properties.md)). The child's kind and its mapping do not depend on it: they
  are rendered for every child installer at or above the floor, so turning `publishToChildren` on or off never changes a tenant's vcluster
  configuration and restarts nothing. The installer floor already requires github-provider-kog 0.24.0 or later.

- **`githubDefinitions`** (default on). Off, the chart renders no GitHub definition and `org` and `configurationName` are not required: it is then
  only the writer of ConfigMap `cmp-tag-properties` (with `publishToChildren` on), for a platform without GitHub. Existing settings render as before.
- **Display names.** The vendored file may carry `names`: key to `{en, it}` (`en` required, `it` optional, 1 to 40 characters of plain text; a name for
  a key that is not in `keys` is refused when the chart renders). The ConfigMap then holds the entry `names` (JSON text) next to `keys`, and nothing
  else: a test fails if a template writes another entry, because everybody signed in may be given read access to this one object. A key accepts
  letters, digits, `-` and `_` only (no dot, so one key fits GitHub properties and OpenStack volume metadata), 63 characters at most. The selfservice chart copies `names` to the customer's platform with `keys`; it is data
  only and changes no vcluster configuration.

- **`readForSignedIn`** (default off, needs `publishToChildren`). A switch lets every signed-in person read this one ConfigMap (`get` on `cmp-tag-properties` only, through a namespaced Role and RoleBinding for the group `system:authenticated`: no list, no watch, no other object).

Prerequisite: the parent runs github-provider-kog (0.24.0 or later on oasgen 1.14.0 or later) serving `CustomProperty`, and the config release above.
