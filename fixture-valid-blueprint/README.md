# fixture-valid-blueprint

A test fixture for the portal's "Onboard a blueprint" pages (Register and Validate). It is not a
blueprint and is not listed in any catalog: it ships no CompositionDefinition.

Its default values satisfy its closed `values.schema.json` (`message` is required, `replicas` is an
integer of at least 1), so `helm lint --strict` and `helm template` pass. It renders one ConfigMap.

Its counterpart, `fixture-invalid-defaults`, fails its own schema on purpose.
