# fixture-invalid-defaults

A test fixture for the portal's "Onboard a blueprint" pages (Register and Validate). It is not a
blueprint and is not listed in any catalog: it ships no CompositionDefinition.

Its default values violate its own closed `values.schema.json` in two ways: the required key
`message` is missing, and `replicas` is 0 where the schema requires at least 1. `helm lint` and
`helm template` therefore fail on the schema. The template itself is valid and renders with
`--skip-schema-validation`.

Its counterpart, `fixture-valid-blueprint`, passes its schema.
