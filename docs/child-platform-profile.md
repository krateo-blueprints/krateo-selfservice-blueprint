---
type: Decision
title: The ChildPlatformProfile (platform-wide child settings, outside the blueprint)
description: Why platform features never belong to a blueprint, the child-platform-profile chart that ships the cluster-scoped ChildPlatformProfile, how selfservice-krateo reads it and fails without it, and which keys moved.
tags: [platform, profile, selfservice, installer, schema]
timestamp: 2026-12-14T00:00:00Z
---
# The ChildPlatformProfile

Platform features never belong to a blueprint. A blueprint's values schema holds only what a tenant may set per
composition; everything that is the platform's, one setting for every child, lives in one cluster-scoped object, the
**ChildPlatformProfile** named `default`, shipped by the `child-platform-profile` chart.

## Why

Before the profile, `selfservice-krateo` carried the platform-wide settings in its own `values.schema.json`, closed to a
tenant by 26 CEL `!has(self.X)` rules. The composition CRD therefore declared keys a tenant must never send, and the
portal builds its create form from that schema: it submitted them (for instance `childKrateo.gatedActions` with empty
lists) and the CRD refused every new child. The schema now holds tenant inputs only; the platform keys are not in the
composition CRD at all, so a form cannot send them and a stale one has them pruned.

## The two charts

| chart | what it ships | who owns its values |
|---|---|---|
| `child-platform-profile` | the CRD `selfservice.krateo.io/v1alpha1` `ChildPlatformProfile` (cluster-scoped) and the CR `default`, rendered from the chart's values | the installer, as `componentValues['child-platform-profile']` |
| `selfservice-krateo` (`chart/`) | the per-tenant composition | the tenant, through the portal form |

The profile chart's values **are** the profile: the CR's `spec` is the values (Helm's injected `global` left out), with
the same names and structure the blueprint values had, plus `childAccess: {enabled, rotationDays}`. The defaults are the
values `selfservice-krateo` shipped, so a child renders as it did. The CRD's spec schema is generated from the chart's
`values.schema.json` (`hack/gen-child-platform-profile-crd.py`; CI checks the template is up to date), so the cluster
refuses what `helm` refuses.

## How the blueprint reads it

`chart/templates/_profile.tpl` reads the profile with an anchored `lookup`:

```
lookup "selfservice.krateo.io/v1alpha1" "ChildPlatformProfile" "" "default"
```

and merges its spec into `.Values` before any template reads a platform key, so every template reads the keys at the
paths it always did. **The render fails when the profile is absent or empty**, with a message naming it, and when a
platform key the chart needs is missing from it, naming the path (`has no spec.childKrateo.installer; this chart has no
default for it`). There are no defaults to fall back to: a chart that guessed would give every child a setting nobody
chose. `lookup` is empty in a plain `helm template` as well, which is refused the same way.

The profile's `childAccess` is not merged into `.Values`. The child access templates ([child-access](./child-access.md))
read `.spec.childAccess` of the same object with their own lookup, guarded by what the cluster serves, so the feature is
off where there is no profile; a template that wants the strict behaviour reads it with
`include "selfservice-krateo.profileSpec"`, which returns the spec as JSON through the same lookup and the failure.

## Which keys moved

Removed from the `selfservice-krateo` values and schema (and from the composition CRD), now the profile's, at the same
path under `spec`:

`vcluster`, `nameOverride`, `logShipper`, `etcdSnapshots`, `childKrateo.releaseName`, `childKrateo.namespace`,
`childKrateo.installer`, `childKrateo.openstack`, `childKrateo.authBasic`, `childKrateo.operators`,
`childKrateo.exposure`, `childKrateo.nodes`, `childKrateo.coreProvider`, `childKrateo.snowplow`,
`childKrateo.blueprintRollout`, `childKrateo.platformStatus`, `childKrateo.telemetryGateway`,
`childKrateo.gatedActions`, `childKrateo.agents.registryPull.repo`, `childKrateo.agents.registryPull.username`,
`childKrateo.agents.kagentSettle.image`, `childKrateo.serviceDesk.platform`, `childKrateo.ssoFederation.chart`,
`childKrateo.ssoFederation.identityChart`, `childKrateo.ssoFederation.keystoneImage`.

`global` stays declared on the composition schema: Helm and the Composition Dynamic Controller inject it at install, and
a closed schema without it refuses the injected values. It is not a tenant input and is not part of the profile.

Every tenant input is unchanged: `instanceName`, `datastore`, `childAdmin`, `openstackScope`, `tenantIsolation`,
`childKrateo.features`, `vertexAI`, `sleep`, `ingress`, `agents` (`enabled`, `budgetAlert`, `builderGate`, the broker and
key settings, `registryPull.secretName` / `.secretNamespace` / `.secretKey`, `kagentSettle.enabled`), `serviceDesk`
(`enabled`, `oauthClientId`, `tokenRotation`, `requesterGroups`) and `ssoFederation` (`enabled`, `username`, `adminGroup`,
`openstackProject`).

## Moving a deployment

In the installer's Installer CR, the `componentValues` keys for the platform-wide settings move from the
`selfservice-krateo` component to the new `child-platform-profile` component, at the same paths (the `child-platform-profile`
values are the whole profile, so the path under it is the `spec` path above, for example
`childKrateo.gatedActions.enabled`). Pin `child-platform-profile` at the same version as `selfservice-krateo` and order it
before it: a `SelfserviceKrateo` created while the profile is absent fails to render. Existing compositions are not affected:
they never carried these keys, and the render reads the profile.

The composition's Composition Dynamic Controller reads the profile through `lookup`, so its service account needs `get` on
`childplatformprofiles.selfservice.krateo.io`.

## Checks

- `helm unittest child-platform-profile`: the CR, the defaults, the schema's refusals, the CRD.
- `bash hack/unittest-chart.sh`: the blueprint's suites with the profile faked in the cluster (`kubernetesProvider`); a test file
  names only what differs from the default in a `profile:` map. `profile: absent` leaves it out.
- `bash hack/render-diff.sh`: the chart before the move (the base branch) and now, with the default profile, rendered byte for
  byte identical for the default, a realistic and a full set of tenant values; planted controls must fail.
- `bash hack/crdgen-live.sh` (CI, kind): the generated composition CRD admits a blank portal form and a stale one with the
  platform keys pruned; the profile CRD admits the default CR whole and refuses invalid ones; a live `lookup` renders the
  blueprint, and fails without the profile.
- Checks that render `chart/` with `helm template` (no cluster) stub only the lookup, with `hack/profile-shim.sh`.
