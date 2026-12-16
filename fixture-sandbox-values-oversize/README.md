# fixture-sandbox-values-oversize

A test fixture for the blueprint sandbox's "sandbox values" preflight. It is not a blueprint and is not
listed in any catalog: it ships no CompositionDefinition.

It renders at its own defaults. Its root `sandbox-values.yaml` is a valid YAML map of 1040 repeated keys,
66560 bytes: 1 KiB over the runner's 64 KiB cap (`MaxSandboxValuesBytes`), so the sandbox must refuse it
with `preflight:sandbox-values:oversize`. A Go test in `blueprint-sandbox-runner` keeps the file above the cap.

Counterpart: `fixture-sandbox-values-not-a-map`.
