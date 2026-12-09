# contract-fixture-not-ready

A test fixture for the blueprint-contract and blueprint-sandbox conformance tests. It is not a blueprint, ships no
CompositionDefinition, is not indexed in the Marketplace and is not for production use.

Expected sandbox result: `Failed` with the reason `install:not-ready:deployment/contract-fixture-not-ready`, after the installer's readiness timeout (600 s by default).

Publish: it is pushed by the release workflow like the other charts of this repository, as the OCI package
`ghcr.io/krateo-blueprints/charts/contract-fixture-not-ready`. A sandbox run pulls it anonymously by digest, so the package must be public.
Register it under the blueprint name `contract-fixture-not-ready` (the sandbox requires the chart name to equal the registered name).
