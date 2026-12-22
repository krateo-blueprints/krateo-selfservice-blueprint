### Added
- **`blueprint-sandbox`: the capability marker `blueprint-sandbox-capabilities` (`sandboxValues: v1`) tells the portal the typed test values are on.** Rendered in the sandbox namespace only when `valuesGuard.enabled`, `runner.typedValues` and the real runner are all on; absent otherwise, which the page reads as "offer nothing". Tests: `capabilities_test.yaml`.
