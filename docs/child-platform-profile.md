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
**ChildPlatformProfile** named `default`, shipped by the `child-platform-profile` chart; its CRD ships in the sibling `child-platform-profile-crd` chart.

## Why

Before the profile, `selfservice-krateo` carried the platform-wide settings in its own `values.schema.json`, closed to a
tenant by 26 CEL `!has(self.X)` rules. The composition CRD therefore declared keys a tenant must never send, and the
portal builds its create form from that schema: it submitted them (for instance `childKrateo.gatedActions` with empty
lists) and the CRD refused every new child. The schema now holds tenant inputs only; the platform keys are not in the
composition CRD at all, so a form cannot send them and a stale one has them pruned.

## The three charts

| chart | what it ships | who owns its values |
|---|---|---|
| `child-platform-profile-crd` | the CRD `selfservice.krateo.io/v1alpha1` `ChildPlatformProfile` (cluster-scoped), and nothing else | nobody: it has no values; the template is generated from the profile chart's `values.schema.json` |
| `child-platform-profile` | the CR `default` (kind `ChildPlatformProfile`), rendered from the chart's values; no CRD | the installer, as `componentValues['child-platform-profile']` |
| `selfservice-krateo` (`chart/`) | the per-tenant composition | the tenant, through the portal form |

The profile chart's values **are** the profile: the CR's `spec` is the values (Helm's injected `global` left out), with
the same names and structure the blueprint values had, plus `childAccess: {enabled, rotationDays}`. The defaults are the
values `selfservice-krateo` shipped, so a child renders as it did. The CRD's spec schema is generated from the chart's
`values.schema.json` (`hack/gen-child-platform-profile-crd.py` writes `child-platform-profile-crd/templates/crd.yaml`; CI checks it is up to date), so the cluster
refuses what `helm` refuses.

The CRD and the CR are two charts because the installer deploys charts through chart-inspector, which refuses a chart that
references a kind the cluster does not serve yet (`HTTP 422 UnservedKind`): one chart carrying both can never render. This is the
Krateo convention, a sibling `-crd` chart pinned and deployed before the app chart. Install order: `child-platform-profile-crd`,
then `child-platform-profile`, then any `SelfserviceKrateo`. `child-platform-profile` renders no CustomResourceDefinition, and
CI (`hack/check-default-render.sh`, `helm unittest child-platform-profile`, `hack/crdgen-live.sh`) fails if it ever does.

Removing `child-platform-profile-crd` keeps the definition and the profile (`helm.sh/resource-policy: keep`);
installing it again under the same release name takes them over. To install it with Helm under another release name, first
hand the definition over to that release:
`kubectl annotate crd childplatformprofiles.selfservice.krateo.io meta.helm.sh/release-name=<release> meta.helm.sh/release-namespace=<namespace> --overwrite`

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

## `childKrateo.keycloak`

Where a child's Keycloak and its Postgres operator come from: `source: profile` (default; the `operators.cnpg` and `operators.keycloak` init-helm entries) or
`installer` (the child installer's `keycloak` feature, plus a one-shot handover Job). A profile without the key means `profile`. Read in
`docs/child-keycloak-one-source.md`; refused until `installerSource.federationMinVersion` names a child-sso-federation release that skips its own Keycloak.

## Which keys moved

Removed from the `selfservice-krateo` values and schema (and from the composition CRD), now the profile's, at the same
path under `spec`:

`vcluster`, `nameOverride`, `logShipper`, `etcdSnapshots`, `childKrateo.releaseName`, `childKrateo.namespace`,
`childKrateo.installer`, `childKrateo.openstack`, `childKrateo.authBasic`, `childKrateo.operators`,
`childKrateo.exposure`, `childKrateo.nodes`, `childKrateo.coreProvider`, `childKrateo.snowplow`,
`childKrateo.blueprintRollout`, `childKrateo.platformStatus`, `childKrateo.voiceUi`, `childKrateo.telemetryGateway`,
`childKrateo.gatedActions`, `childKrateo.agents.registryPull.repo`, `childKrateo.agents.registryPull.username`,
`childKrateo.agents.kagentSettle.image`, `childKrateo.serviceDesk.platform`, `childKrateo.ssoFederation.chart`, `childKrateo.ssoFederation.openstack.adoptExisting`, `childKrateo.ssoFederation.openstack.auditNotifications`, `childKrateo.ssoFederation.openstack.caBundleRef`,
`childKrateo.ssoFederation.identityChart`, `childKrateo.ssoFederation.keystoneImage`.

`global` stays declared on the composition schema: Helm and the Composition Dynamic Controller inject it at install, and
a closed schema without it refuses the injected values. It is not a tenant input and is not part of the profile.

Every tenant input is unchanged: `instanceName`, `datastore`, `childAdmin`, `openstackScope`, `tenantIsolation`,
`childKrateo.features`, `vertexAI`, `sleep`, `ingress`, `agents` (`enabled`, `budgetAlert`, `builderGate`, the broker and
key settings, `registryPull.secretName` / `.secretNamespace` / `.secretKey`, `kagentSettle.enabled`), `serviceDesk`
(`enabled`, `oauthClientId`, `tokenRotation`, `requesterGroups`) and `ssoFederation` (`enabled`, `username`, `adminGroup`,
`openstackProject`).

## The voice UI node (`childKrateo.voiceUi`)

```
voiceUi: {enabled: false, chartVersion: "0.1.2", provider, routePath, maxSessionSeconds, voice?}
```

`enabled` and `chartVersion` have defaults (`false`, the pinned chart version). `provider` (`vertex-live` | `openai-realtime`), `routePath`
(`^/[A-Za-z0-9._~/-]*$`, no query string) and `maxSessionSeconds` (integer, at least 60) have **none**, `voice` (`^[A-Za-z0-9_.-]{1,64}$`) is optional, and the object is closed.
On, with one of the three missing, the render fails naming it, and a CEL rule on the node refuses the object at the API server. The composition has no input for it:
its schema does not declare the key, so a CR that sets it is refused. What the render does with it, and what it derives, is in
[configuration](./configuration.md#voice-ui-in-the-children-childkrateovoiceui). The node is optional for the chart (a profile written before it renders as before), and
the generated CRD and `chart/ci` follow the schema (`hack/gen-child-platform-profile-crd.py --check`, `hack/gen-chart-ci.sh --check`).

## Step-up gating in the children (`childKrateo.gatedActions`)

The profile's `childKrateo.gatedActions` is passed into each child installer as `componentValues.gatedActions` (ON by default; the
render and the full value table are in [configuration](./configuration.md#step-up-gating-in-the-children-childkrateogatedactions)).
It enforces the way the parent platform does:

- the global `validationActions` is `[Deny]`; the installer's built-in access-request gate and 13 of the 15 entries inherit it and
  carry no mode of their own;
- `admission.vap.write` and `admission.vapbindings.write` carry their own `validationActions: [Audit, Warn]`. They cannot enforce:
  the apiserver never evaluates admission policies against ValidatingAdmissionPolicy or ValidatingAdmissionPolicyBinding objects,
  at any mode. The control over who may write those objects is RBAC. They are left at Audit, Warn by design: do not change them to Deny.

The per-entry key is `actions[].validationActions`, the shape of the installer chart's gated-actions template, which renders an entry's own
mode on its binding and the global one on every entry that omits it. This replaces the chart value `entryValidationActions`, which wrote one
mode on every entry and left the global unset. `hack/check-child-gated-actions-schema.sh` renders the node and validates it against the
installer's schema, and fails if an entry other than the two is not inheriting `[Deny]`.

### On by default, and how to turn it off

Gating is on in every tenant child platform. Child admins therefore need step-up (MFA) for the 13 gated actions that enforce; ServiceAccounts
are unaffected: each policy's `condition` fires only for callers in the group `krateo:principal:human` (a person's own sign-in) or `krateo:principal:delegated` (a credential issued to act for a person), neither of which a ServiceAccount carries. Both kinds of personal credential are asked for the higher sign-in level. `hack/kind-gated-principals.sh` measures this on a real API server. Of the 15 actions, the two on admission policies (`admission.vap.write`, `admission.vapbindings.write`) only audit and warn: Kubernetes does not let an admission policy decide about writes to policies of its own kind, so those two are protected by RBAC, not by the gate.

These actions need authn 0.82.0 or later in the child. The chart refuses a child installer older than the first one that pins it (the constant `selfservice-krateo.minInstallerAuthn` in `chart/templates/_helpers.tpl`). `hack/run-gated-credentials.sh` signs a made-up person in through authn's own Keycloak environment on a disposable cluster and measures all 15 actions per credential, for a published authn.

To turn it off for all children, set `childKrateo.gatedActions.enabled: false` in the `child-platform-profile` values
(`componentValues['child-platform-profile']` of the platform's Installer CR). Off is not "render nothing": each child installer's
componentValues then carries `gatedActions: {enabled: false}`. The child installer applies componentValues as an RFC-7386 merge patch, in
which an omitted key is preserved, so a child that once received `enabled: true` would keep it if the key simply disappeared. The explicit
node reaches existing children on their next reconcile, and the child installer's `templates/gated-actions.yaml` renders nothing when
`enabled` is false, so its ValidatingAdmissionPolicies, bindings, ConfigMap `krateo-gated-actions` and Role go away. The installer's
`componentValuesUnset` is not used: it takes `<component>.<key>` of a pinned component, and `gatedActions` is not one. The installer's schema
node is closed and has no required key, so `{enabled: false}` alone validates (`hack/check-child-gated-actions-schema.sh` renders the off case, validates it and plants controls).

## What a change of the profile does

The profile is read by every render of every existing customer platform, not only by new ones, so **a change of the profile applies to
every existing customer platform at the next pass of its controller** (the composition's resync, three minutes by default), also with
`upgradePolicy: Manual`: that setting only holds back the chart version of the definition, not what the render reads from the profile.

- If the change alters the configuration of the platform's vcluster (its helm list or any other value of the `Vcluster` object), that
  platform's control plane restarts once: the portal kept serving in a rehearsal, the platform's own API is briefly unavailable.
- A changed `childKrateo.installer.version` also makes the installer inside each customer platform update to it.
- Before changing the profile in a live installation, render the `Vcluster` of an existing customer with the new profile and compare it with
  the one that exists; no difference means nothing restarts.

## Moving a deployment

In the installer's Installer CR, the `componentValues` keys for the platform-wide settings move from the
`selfservice-krateo` component to the new `child-platform-profile` component, at the same paths (the `child-platform-profile`
values are the whole profile, so the path under it is the `spec` path above, for example
`childKrateo.gatedActions.enabled`). Add the sibling component `child-platform-profile-crd` too. Pin `child-platform-profile-crd` and `child-platform-profile` at the
same version as `selfservice-krateo` and order them `child-platform-profile-crd`, `child-platform-profile`, `selfservice-krateo`: a `SelfserviceKrateo` created while the profile is absent fails to render. Existing compositions are not affected:
they never carried these keys, and the render reads the profile.

The composition's Composition Dynamic Controller reads the profile through `lookup`, so its service account needs `get` on
`childplatformprofiles.selfservice.krateo.io`.

## The image union (the release image gate)

The shared image gate renders `chart/` with `helm template --dry-run=server` after applying `chart/ci/crds/*.yaml` and
`chart/ci/*-objects.yaml` to a cluster. They live in `chart/ci/` (kept out of the package by `.helmignore`):

| file | what |
|---|---|
| `ci/crds/childplatformprofile.yaml` | the ChildPlatformProfile CRD, byte-identical to the one `child-platform-profile-crd` renders |
| `ci/crds/vcluster.yaml`, `ci/crds/volumesnapshotclass.yaml`, `ci/crds/rendered-kinds.yaml` | stand-in kinds the render maps or lists (the Vcluster composition, the snapshot class, and the kinds it renders that no cluster serves by default: Certificate, Gateway, HTTPRoute, Alert, GroupMembership, the Keycloak kinds, ExternalSecret, SecretStore, the log shipper's composition); some helm versions map every rendered kind against the cluster, others only the ones they must |
| `ci/profile-objects.yaml` | the platform: the profile `default` with the image-gating switches on (gated actions, blueprint rollout, telemetry gateway, platform status), the `selfservice-platform` ConfigMap (agents, SSO federation, tenant edge, etcd snapshots, telemetry gateway), the rollout ConfigMap, a default StorageClass and a VolumeSnapshotClass of the same driver |
| `ci/render-values.yaml` | the tenant side: etcd datastore, agents with the settle CronJob, SSO federation, service desk |

`hack/gen-chart-ci.sh` generates the CRD and the profile document from the profile chart (CI runs `--check`), so they cannot
drift. **One platform reaches every image the chart can emit.** The chart emits two image refs from three places: the settle
image (`childKrateo.agents.kagentSettle.image`, the settle CronJob in the child) and the etcd snapshot image (`etcdSnapshots.image`,
the snapshot CronJob) are both `docker.io/alpine/k8s:1.37.4@sha256:cab28545efcaa712d0493994d01040683f625ee4db65aa43c37d8e666a65a887` by default and are separate profile fields, and the Keystone image
(`childKrateo.ssoFederation.keystoneImage`) is empty by default: the image is the one the pinned `child-sso-federation` chart names (one source,
the image that chart was proven with), and the chart passes no `keystoneImage:` unless the key is set, and then only with a digest.
`hack/check-declared-images.sh` keeps it so (empty default, none rendered in either mode, a digest passed, no digest refused). No two profile
fields are mutually exclusive for images: exposure modes, node modes and the other platform fields change no image, and a
standalone install (no platform ConfigMap) reaches the same refs from the composition. One coupling, not a second set of images: the
telemetry gateway switch needs the platform key `telemetry-gateway-dns-ip`, so the profile in `chart/ci` does not render without the
ConfigMap. `hack/crdgen-live.sh` proves it on a real
API server: the refs the render emits equal `hack/image-refs.py possible` (every image-valued profile key and registry literal in
the templates). What no render can reach: the images inside the charts the child pulls at run time (the installer, the SSO and
status charts, the operators); the chart names them by chart reference, not by image. The voice UI is one of those: its private chart is named by reference and version (`childKrateo.voiceUi.chartVersion`) and carries its own image, so it adds no ref to `hack/image-refs.py` and nothing to the union; the image gate renders with the node off.

## Checks

- `helm unittest child-platform-profile`: the CR, the defaults, the schema's refusals, and that no CustomResourceDefinition is rendered.
- `helm unittest child-platform-profile-crd`: the CRD.
- `bash hack/unittest-chart.sh`: the blueprint's suites with the profile faked in the cluster (`kubernetesProvider`); a test file
  names only what differs from the default in a `profile:` map. `profile: absent` leaves it out.
- Byte identity of the move: the chart before the move and after it, rendered with the default profile, were proven byte for byte
  identical for the default, a realistic and a full set of tenant values (with planted controls that had to fail) when the
  move was made, in pull request #130. That one-time comparison needs the pre-move chart as its base, so it was retired after the
  merge; it is not a standing check.
- `bash hack/crdgen-live.sh` (CI, kind): the generated composition CRD admits a blank portal form and a stale one with the
  platform keys pruned; the profile CRD admits the default CR whole and refuses invalid ones; a live `lookup` renders the
  blueprint, and fails without the profile.
- Checks that render `chart/` with `helm template` (no cluster) stub only the lookup, with `hack/profile-shim.sh`.
