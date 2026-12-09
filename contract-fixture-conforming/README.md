# contract-fixture-conforming

A test fixture for the blueprint-contract and blueprint-sandbox conformance tests. It is not a blueprint, ships no
CompositionDefinition, is not indexed in the Marketplace and is not for production use.

Expected sandbox result for a blueprint that opted in to the contract (`contract.version: v2` on its record): `Passed (install-only)` and `tested-contract: v2`.

Publish: it is pushed by the release workflow like the other charts of this repository, as the OCI package
`ghcr.io/krateo-blueprints/charts/contract-fixture-conforming`. A sandbox run pulls it anonymously by digest, so the package must be public.
Register it under the blueprint name `contract-fixture-conforming` (the sandbox requires the chart name to equal the registered name).
