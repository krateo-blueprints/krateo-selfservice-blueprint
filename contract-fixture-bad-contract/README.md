# contract-fixture-bad-contract

A test fixture for the blueprint-contract and blueprint-sandbox conformance tests. It is not a blueprint, ships no
CompositionDefinition, is not indexed in the Marketplace and is not for production use.

Expected sandbox result for an opted-in blueprint: `Failed` with the reason `install:contract:ticketing-queue` (the contract policy refuses the descriptor), and an empty `tested-contract`.

Publish: it is pushed by the release workflow like the other charts of this repository, as the OCI package
`ghcr.io/krateo-blueprints/charts/contract-fixture-bad-contract`. A sandbox run pulls it anonymously by digest, so the package must be public.
Register it under the blueprint name `contract-fixture-bad-contract` (the sandbox requires the chart name to equal the registered name).
