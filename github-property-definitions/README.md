# github-property-definitions

Platform singleton, installed once on the parent. One `CustomProperty` per tag key (from `files/tag-properties.yaml`), orphaned on delete,
`values_editable_by: org_and_repo_actors`, `required: false`, read through a parent-only token. See `docs/github-property-definitions.md`.

Required values (no defaults): `org`, `tokenSecretName`. Optional: `configurationName`, `tokenSecretKey`, `publishToChildren` (default `false`).
