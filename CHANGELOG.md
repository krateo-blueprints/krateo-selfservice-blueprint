# Changelog

## Unreleased

- BREAKING (installer values): platform features no longer belong to the blueprint. New platform chart `child-platform-profile`
  ships the cluster-scoped CRD `selfservice.krateo.io/v1alpha1` `ChildPlatformProfile` and the profile `default`, rendered from its
  values. `selfservice-krateo` reads it with `lookup` and fails to render without it; the platform-wide keys (`vcluster`,
  `nameOverride`, `logShipper`, `etcdSnapshots`, and under `childKrateo` `releaseName`, `namespace`, `installer`, `openstack`,
  `authBasic`, `operators`, `exposure`, `nodes`, `coreProvider`, `snowplow`, `blueprintRollout`, `platformStatus`,
  `telemetryGateway`, `gatedActions`, `agents.registryPull.{repo,username}`, `agents.kagentSettle.image`, `serviceDesk.platform`,
  `ssoFederation.{chart,identityChart,keystoneImage}`) and the 26 `!has` platform-owned CEL rules are gone from its values and
  schema. The composition CRD and the portal form carry tenant inputs only. The rendered child is unchanged
  (proved byte for byte in #130). See docs/child-platform-profile.md.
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
