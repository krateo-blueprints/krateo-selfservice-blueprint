---
type: Decision
title: GitHub property definitions (the organization side of tags as custom properties)
description: The github-property-definitions platform chart defines one GitHub custom property per tag key, once per organization on the parent, with a token no tenant can read; why each is orphaned, never required, and editable by repository actors.
tags: [github, tags, custom-properties, github-provider-kog, platform-chart]
timestamp: 2026-12-21T00:00:00Z
---

# GitHub property definitions

A PLATFORM singleton, installed once on the parent. It renders, from `files/tag-properties.yaml` (a verbatim copy of the file the tag
governance generator writes from the tag policy, so the policy and the definitions cannot disagree; `files/VENDORED` pins its source
commit and sha256, and CI refuses a copy that differs), one `CustomProperty` per tag key and a `CustomPropertyConfiguration` that reads the
organization token.

- **`values_editable_by: org_and_repo_actors`.** The tenants' token holds only the repository-level custom-properties permission, which
  writes a value only when the property allows repository actors. With `org_actors` every tenant write is refused.
- **`required: false`.** A required property applies to every repository of the organization, not only the ones the platform creates.
- **`krateo.io/deletion-policy: orphan`.** Deleting a `CustomProperty` deletes the definition and the value on every repository of the
  organization, so removing the CR or the chart must leave the definition on GitHub.
- **A separate token.** Writing definitions needs the organization-level permission. Install a second `git-provider-token` release with
  `tenantStore.enabled: false` and `permissions.administration: null`, `permissions.organization_custom_properties: admin`; it has no store,
  so no tenant namespace can read it. Name its Secret in `tokenSecretName`.
- **`publishToChildren`** (default off) also keeps ConfigMap `cmp-tag-properties`, which turns on the child side
  ([child-tag-properties](./child-tag-properties.md)). Turn it on only after the child installer carries github-provider-kog 0.24.0 or later.

Prerequisite: the parent runs github-provider-kog (0.24.0 or later) serving the `CustomProperty` kind and its configuration kind.
