# github-property-definitions

Platform singleton, installed once on the parent. One `CustomProperty` per tag key (from `files/tag-properties.yaml`), orphaned on delete,
`values_editable_by: org_and_repo_actors`, `required: false`, through the CustomPropertyConfiguration the parent's github-provider-kog-config release renders (kinds [CustomProperty], the parent-only token). See `docs/github-property-definitions.md`.

Required values (no defaults): `org`, `configurationName`. Optional: `publishToChildren` (default `false`).

The token is the second `definitions` instance of the `git-provider-token` component (`tenantStore.enabled: false`), kept in Secret
`github-property-definitions-token` (key `token`) in `krateo-system`. Only the parent's `github-provider-kog-config` release with
`kinds: [CustomProperty]` reads it.
