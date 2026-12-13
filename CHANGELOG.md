# Changelog

## Unreleased

- blueprint-rollout ships `ci/default-values.yaml` (a valid platform anchor) and a `.helmignore` that keeps `ci/` and
  `.helmignore` out of the package. The release image gate renders every chart with default values plus its
  `ci/*-values.yaml`, and the required `imageIndex.platformAnchor` values (no defaults, by design) made it fail on
  blueprint-rollout, so release 0.2.131 stopped at verify-images and was never published.
- Pull requests now run the same image gate the release runs (the shared `chart-images.yaml`, pinned by SHA), plus a
  planted control that proves it fails a chart that needs values and ships no ci file.
- 0.2.131 is listed in `retracted-versions.yaml`.
