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
  (`hack/render-diff.sh`). See docs/child-platform-profile.md.

- blueprint-rollout ships `ci/default-values.yaml` (a valid platform anchor) and a `.helmignore` that keeps `ci/` and
  `.helmignore` out of the package. The release image gate renders every chart with default values plus its
  `ci/*-values.yaml`, and the required `imageIndex.platformAnchor` values (no defaults, by design) made it fail on
  blueprint-rollout, so release 0.2.131 stopped at verify-images and was never published.
- Pull requests now run the same image gate the release runs (the shared `chart-images.yaml`, pinned by SHA), plus a
  planted control that proves it fails a chart that needs values and ships no ci file.
- 0.2.131 is listed in `retracted-versions.yaml`.
