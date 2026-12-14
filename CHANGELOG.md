# Changelog

## Unreleased

- **BREAKING** blueprint-rollout no longer has the image index feature: the `imageIndex` value (`prefix`, `tenantPrefix`,
  `writers`, `platformName`, `platformAnchor`, `platformAnchorRbac`), the `krateo-blueprint-image-index` policy, the anchor
  Role and RoleBinding, and the reservation of the platform index name by the record guard are removed. Nothing writes or
  reads the image indexes any more. A release whose values still carry `imageIndex` is refused by the closed schema: remove
  `imageIndex` from the values before upgrading. The chart now renders with its defaults, so it ships no `ci/` values.
  Existing `blueprint-images-*` ConfigMaps in the record namespace are left in place (no longer guarded) and can be deleted.
- Pull requests now run the same image gate the release runs (the shared `chart-images.yaml`, pinned by SHA), plus a
  planted control (on child-parent-sso, whose required values have no default) that proves it fails a chart that needs
  values and ships no ci file.
- 0.2.131 is listed in `retracted-versions.yaml`.
