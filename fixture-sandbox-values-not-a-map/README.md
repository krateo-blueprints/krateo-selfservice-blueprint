# fixture-sandbox-values-not-a-map

A test fixture for the blueprint sandbox's "sandbox values" preflight. It is not a blueprint and is not
listed in any catalog: it ships no CompositionDefinition.

It renders at its own defaults. Its root `sandbox-values.yaml` is valid YAML but a list at the top level,
so the sandbox must refuse it with `preflight:sandbox-values:not-a-map`. A Go test in
`blueprint-sandbox-runner` keeps the file a non-map.

Counterpart: `fixture-sandbox-values-oversize`.
