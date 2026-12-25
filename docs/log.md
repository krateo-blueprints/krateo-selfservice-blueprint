---
type: Log
title: krateo-selfservice-blueprint — log
description: Curated chronological history of krateo-selfservice-blueprint — the k3k → vcluster substrate migration, the SSO federation and per-tenant ingress additions, and the design decisions worth keeping.
resource: oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo
tags: [log, history, vcluster, k3k]
timestamp: 2026-11-15T00:00:00Z
---

# Log

Curated history; release notes live in GitHub Releases.

## 2026-12-22 — a tenant's status says why its platform has not come up

- Finding of the installer rehearsal (0.2.168): a child whose name resolution did not work could not fetch the installer chart, and the tenant
  saw only "frontend, authn, snowplow have no pod yet" while `childPlatform` said 5 of 5 ready. The cause lives only inside the child. Decision:
  one small reporter Deployment in the child writes the Ready condition of the installer into a ConfigMap that vcluster's force-sync copies to
  the host (the child access token's way), the host RESTAction reads it as one more namespaced list and `health` appends it, masked and capped
  on the host because the child's administrator can write that ConfigMap. Rejected: a CronJob every 2 minutes (a pod per run), reading the child
  from the host (the host holds no credential for it), a new component. See [child-cause](./child-cause.md).

## 2026-12-20 — service desk conversation, reply and history on by default

- `childKrateo.serviceDesk.conversation`, `.reply` and `.history` now default to `true` (they were `false`). A child whose desk is on
  lets the tenant read a request's reply thread, its status and times, and post a reply, with no further setting; they still render
  nothing while the desk is off, and each can be set to `false`. The wiring was already there (zendesk-kog `restDefinitions.*.enabled`,
  the organisation's per-kind Configuration and its Role for `requesterGroups`), so no template changed. The child installer in use
  (0.3.902) pins zendesk-kog and zendesk-organisations at 0.5.0, above the history floor.

## 2026-12-17 — trial facts as data, installer floor 0.3.854

- A change of a tenant's trial length or plan no longer rolls the child's control plane: the trial's end and plan travel as the host ConfigMap `<cluster>-trial-info`, mapped by a static `sync.fromHost` entry to `krateo-system/tenant-trial-info`, instead of an init-manifest ConfigMap (hashed into `vClusterConfigHash`). The child portal must read the new name: from the installers' `files/component-pins.yaml` at their tags, installer 0.3.853 pins portal 1.8.305 and 0.3.854 pins portal 1.8.306, the first to read `tenant-trial-info` (falling back to `tenant-trial`). The chart therefore fails the render below `childKrateo.installer.version` 0.3.854 (`trial_info_installer_floor`); the profile's 0.3.858 satisfies it. Tests that used older pins moved to 0.3.854.

## 2026-12-20 — restore-check reads a recovery-only copy store

- The `restore-check` chart (weekly restore test of the Keycloak backup) restores from its own recovery-only ObjectStore for the protected backup copy, never the live ObjectStore: the live one carries a writer credential and a retention policy, and a misconfigured scratch Cluster could archive into the live folder. The scratch Cluster has no archive or backup stanza and runs the source's PostgreSQL image (read from the source Cluster's status at run time, so no value to keep in step); a major mismatch fails the run with a clear message. Enabled is off by default, and the bucket, prefix and credential names are values with no defaults.

## 2026-12-20 — child Keycloak from the installer: designed, behind a flag

- `childKrateo.keycloak.source` (profile key, default `profile`) chooses where a child's Keycloak and its Postgres operator come from: the profile's init-helm entries (as before) or the child installer's `keycloak` feature. `installer` is refused until a `child-sso-federation` release that skips its own Keycloak exists (`installerSource.federationMinVersion`). The design, the handover Job for an existing child and its open questions: `docs/child-keycloak-one-source.md`; the proof on kind: `hack/kind-child-keycloak-source.sh`.

## 2026-12-20 — child installer 0.3.902

- The child installer moves 0.3.861 -> 0.3.902 (`childKrateo.installer.version`), for oasgen-provider 1.17.0: child-sso-federation 0.1.25 declares its Keystone objects as oasgen-generated resources and needs
  oasgen-provider >= 1.17.0 in the child. 0.3.902 pins oasgen-provider, oasgen-provider-crd and controller-render-service at 1.17.0 (0.3.861: 1.11.0) and its chart default is `features.oasgenProvider: true`. This chart
  also sets that feature explicitly and values-owned. Measured on the two `files/component-pins.yaml` (read at each tag): 57 pins move (external-secrets 2.14.0 -> 2.15.0 among them: `childKrateo.operators.eso` follows it), 2 are added (otel-collector-export, plugin-barman-cloud), none removed
  (118 -> 120 components).

## 2026-12-17 — child installer 0.3.861

- The child installer moves 0.3.858 -> 0.3.861 (`childKrateo.installer.version`), to be merged once 0.3.861 has settled on the parent platform (it rolled on the demo parent first). Measured on the two
  `files/component-pins.yaml`, `Chart.yaml` and values.schema.json files (read from the installer repository at each tag): 6 pins move and none is added or removed (118 components both sides); the two chart
  dependencies core-provider and core-provider-crds move 2.13.177 -> 2.13.179. The root `required` list is unchanged and no path is removed or retyped. Added, all optional: root `adminsGroups`, `groupsFullPath`,
  `groupsFullPathTransition`; `exposure.additionalRealmHosts` and `exposure.keycloakPlatformRealmOnly`; `componentValues.kagent.openapi`, `agentgateway-policies.kagent.openapi`,
  `agentgateway-policies.certReplayHop.audiences`, `krateo-keycloak-realm.groupsFullPath`; `selfservicePlatform.groups-full-path`. The only newly required keys sit inside those optional blocks
  (`kagent.openapi.serve.imagePullSecrets[]` and `networkPolicy.allowedFrom[]`, `exposure.additionalRealmHosts[]`); this chart writes none of them.
- Pins that move: frontend, frontend-crd 1.8.220 -> 1.8.221 (active in a child); builder-gate 1.8.220 -> 1.8.221, kagent 0.1.30 -> 0.1.31 and agentgateway-policies 0.8.18 -> 0.8.19 (only with agents on);
  showback 0.12.6 -> 0.12.7 (feature off in a child). The portal line stays 1.8.306.
- Floors: every floor this chart asserts (installer 0.3.854 for the tenant-trial path, 0.3.800, 0.3.751, 0.3.738, 0.3.786) is met.
- From the children's actual baseline, 0.3.834 (neither the 0.3.844 nor the 0.3.858 bump had reached them), the move is 45 pin entries (43 moved, 2 new: blueprint-onboarding-page, git-provider-token) and
  core-provider and core-provider-crds 2.13.175 -> 2.13.179. Each existing child's composition controllers therefore roll once (the cdc image follows the core-provider chart appVersion), on top of the one
  control-plane restart; see the 0.3.844 entry for the quota headroom that needs. The upgrade of an installer release interrupted by that restart recovers by rollback and a second upgrade (`hack/kind-vcluster-helm-upgrade-kill.sh`).

## 2026-12-17 — child installer 0.3.858

- The child installer moves 0.3.844 -> 0.3.858 (`childKrateo.installer.version`), to be merged once 0.3.858 has settled on the parent platform (it has: 89 of 89 definitions Ready). Measured on the two
  values.schema.json files and the two `files/component-pins.yaml` (read from the installer repository at each tag): the root `required` list is unchanged, no path is removed or retyped, and the two chart
  dependencies (core-provider, core-provider-crds 2.13.177) do not move. Added: `features.accessRequests` (opt-in, off), `componentValues.authn.{oauthClients,publicURL}`,
  `componentValues.agentgateway-policies.{realtimeRelayHop,kagent.enabled}`, `componentValues.alert-provider.config.tenantAnalysisTools`, `componentValues.{compositions-page,settings-page}.marketplace`,
  `componentValues.portal.nav`, `componentValues.demo-pricing.priceListRevisions`, `componentValues.tenant-onboarding.resourceQuota.overrides` and the per-component `components[].upgradePolicy` and
  `upgradeToVersion`. Every newly required key sits inside one of those optional new blocks (`realtimeRelayHop.routes[]`, `authn.oauthClients.clients[]`, `demo-pricing.priceListRevisions[]`); this chart writes none of them.
- Pins that move: 35, none added or removed (components stay 118). In a child (features portal, githubProviderKogConfig and the defaults; agents on adds coreAgents, specialistAgents, agentGateway):
  frontend, frontend-crd 1.8.218 -> 1.8.220; portal, portal-agents and the pages (alerts, audit, blueprint-onboarding, blueprints, builders, clusters, compositions, dashboard, incidents, marketplace,
  observability, resources, reviews, search, settings) 1.8.305 -> 1.8.306; authn, authn-crd 0.69.0 -> 0.70.0; alert-provider(-crd) 0.2.94 -> 0.2.95; incident-provider(-crd) 0.19.0 -> 0.20.0;
  blueprint-render-service 0.8.0 -> 0.9.0. Only with agents on: builder-gate 1.8.218 -> 1.8.220 (feature coreAgents), agentgateway-policies 0.8.16 -> 0.8.18 (feature agentGateway).
  Moved but not deployed in a child (features off): showback 0.12.3 -> 0.12.6, cmp-usage-collector 0.8.2 -> 0.8.3, demo-pricing 0.1.3 -> 0.1.4 (all showback), openstack-capabilities 0.3.48 -> 0.3.76 (openstack),
  access-requests-page, public-pages and service-desk-page 1.8.305 -> 1.8.306 (identityLifecycle, publicPages, serviceDesk).
- `componentValues.agentgateway-policies.kagent.enabled` is new; the child's agent gateway is set only together with the agent fleet, so kagent is installed beside it. `realtimeRelayHop` renders nothing unless enabled and needs llm.enabled, which the child's gateway does not set.
- Floors: every floor this chart asserts (installer 0.3.800, 0.3.751, 0.3.738, 0.3.786; otel-collector-daemonset 0.1.44; authn 0.36.0) is met (0.3.858 pins authn 0.70.0, otel-collector-daemonset unchanged).
- Every shape `hack/check-child-installer-schema.sh` renders (default, agents, agents with edge, edge, no SSO, rollout, service desk) validates against the 0.3.858 schema with 0 violations.
- The version is part of the vcluster Helm deploy entry, so each existing child's control plane restarts once when this selfservice rolls, and its installer then moves to 0.3.858.
- From the children's actual baseline, 0.3.834 (the 0.3.844 bump had not reached them), the move is 44 pin entries (42 moved, 2 new: blueprint-onboarding-page, git-provider-token) and core-provider and core-provider-crds 2.13.175 -> 2.13.177. Each existing child's composition controllers therefore also roll once (the cdc image follows the core-provider chart appVersion), on top of the one control-plane restart; see the 0.3.844 entry for the quota headroom that needs.

## 2026-12-16 — child installer 0.3.844

- The child installer moves 0.3.834 -> 0.3.844 (`childKrateo.installer.version`), to be merged once 0.3.844 has settled on the parent platform. Measured on the two
  values.schema.json files (published charts, pulled anonymously): the root `required` list is unchanged, no path is removed and none is retyped. Added: `features.gitProviderToken`
  (an opt-in feature, off), `componentValues.git-provider-token`, `componentValues.blueprint-onboarding-page`, `componentValues.keycloak-config-kog.admission`,
  `componentValues.search-page.destinationPages`, `componentValues.portal.{adminReadDenyGroups,adminReadDenyCoreResources,licence}`, `componentValues.tenant-onboarding.tenantRole`,
  `componentValues.showback.tenantView.exportJwtEndpoints`, `componentValues.cmp-usage-collector.childReader.platformNamespaces`, `componentValues.audit-page.serviceDeskNamespace`,
  `componentValues.reviews-page.docsNamespace`, `selfservicePlatform.git-provider-token-{store,secret}`. The only newly required keys sit inside optional new blocks
  (`search-page.destinationPages.*` needs namespace and root; `keycloak-config-kog.admission.namespaceSelector.matchExpressions[]` needs key and operator). This chart writes none of them.
- Every shape `hack/check-child-installer-schema.sh` renders (default, agents, agents with edge, edge, no SSO, rollout, service desk) validates against the 0.3.844 schema with 0 violations,
  and `hack/check-child-installer-render.sh` renders the installer chart at 0.3.844 with the child's values in all four agents x edge shapes (both the child's own install and the composition render).
- Components whose pin moves (`files/component-pins.min.yaml`, 0.3.834 -> 0.3.844). In a child (features portal, githubProviderKogConfig and the defaults; this chart sets no other feature):
  core-provider and core-provider-crds 2.13.175 -> 2.13.177 (the installer's own dependency, not a pin); portal and its 15 page charts 1.8.303 -> 1.8.305; frontend, frontend-crd and builder-gate 1.8.215 -> 1.8.218 (0.3.844 over 0.3.843: only these three pins move, the schema is identical); new page chart blueprint-onboarding-page 1.8.305
  (pool `pages`, creates its own namespace, no object outside it); blueprint-render-service 0.5.0 -> 0.8.0 (the chart differs only in the image tag; no values change). Moved but not deployed in a child
  (their features are off): showback 0.12.3, cmp-usage-collector 0.8.2, keycloak-config-kog 0.21.1, identity-lifecycle(-crd) 0.11.0, krateo-tag-governance 0.7.16, tenant-onboarding, selfservice-status and
  child-platform-profile(-crd) 0.2.145, and the new git-provider-token 0.2.144 (behind `features.gitProviderToken`, off). Unchanged: authn 0.69.0, snowplow 1.12.93,
  krateo-observability 0.1.107, otel-collector-daemonset 0.1.52, github-provider-kog 0.22.1, git-provider 0.17.0, incident-provider 0.19.0, alert-provider 0.2.94.
- Floors: every floor this chart asserts (installer 0.3.800, 0.3.751, 0.3.738, 0.3.786; otel-collector-daemonset 0.1.44; authn 0.36.0) is met. The `krateo.io/requires-*` annotations of the 1.8.305 charts
  that a child deploys are met by the 0.3.844 pins (frontend and frontend-crd >= 1.8.215 (pinned 1.8.218), snowplow and snowplow-crd >= 1.12.92 (1.12.93), krateo-observability >= 0.1.57 (0.1.107),
  blueprint-render-service >= 0.7.0 (0.8.0), core-provider >= 2.13.156 (2.13.177)).
- The portal 1.8.305 admins-read role is now computed by a Kyverno ClusterPolicy, but only when `componentValues.portal.adminGroupReadAccess` is true. That key defaults false in the portal chart and
  in the installer, this chart never sets it, and nothing of it is rendered by this chart in a child (the child does run Kyverno, installed by the installer's `kyverno` pin when the portal or identityLifecycle feature is on). The installer's `features.adminAuditRead` is off by default and is not set either.
  The portal's `rbac.admins-write` ClusterRole and the new `portal-docs-links` ConfigMap, Role and RoleBinding are plain RBAC and ConfigMap kinds, which every cluster serves.
- What the core-provider move means for an EXISTING child (read from the chart and from the core-provider 2.13.175...2.13.177 comparison, not run): the installer helm release changes version, so the child's
  control plane restarts once, then core-provider and its chart inspector roll to 2.13.177, then every composition controller (the cdc image follows the chart appVersion) rolls once.
  2.13.176 derives the composition controllers' RBAC with `resourceNames` for named objects (create stays unscoped); the new removal of rules a derived role no longer needs is behind two switches that
  both default off (`rbacGranter.prune`, the controller's `COMPOSITION_CONTROLLER_RBAC_PRUNE`), and the RBAC granter itself is off (`rbacGranter.mode: "off"`), so existing grants are only added to, never pruned.
  The generated composition CRDs gain three status fields (`firstInstallStartedTime`, `firstInstalledTime`, `rbacDeployedDigest`), so each composition CRD is updated once.
- Quota: the pins that matter for requests are identical in both versions (portal 50m/96Mi, the child's own core-provider and chart-inspector 250m, the pages pool memory 832Mi, the chart defaults of
  blueprint-render-service), so the steady-state requests do not change. The new page joins the existing `pages` pool, which adds no pod. Pool membership in a child is now 15 against `workers: 16`
  (service-desk-page would make it 16); the next page added to the pool needs that value looked at.
- Headroom a tenant needs for this upgrade. Measured on two running children: 48 pods run the composition-dynamic-controller image (41 x 128Mi, 2 x 144Mi, 2 x 160Mi, 1 x 224Mi, 1 x 96Mi and the pages pool 832Mi: 7008Mi in all; CPU 47 x 50m and the pool 500m: 2.85 CPU). Each Deployment has no strategy (one replica, maxSurge 1, maxUnavailable 0), so the new pod starts beside the old one and the new image rolls all of them. If every controller rolled at once the upgrade would need about 6.8 GiB of requests.memory, 2.85 CPU and 48 pods above steady state (with the blueprint-render-service, whose image also changes: about 7.0 GiB, 2.95 CPU, 49 pods). A tenant whose quota is mostly in use does not have that room.
- What this means in practice: the quota may refuse some of the surge pods, and the roll then goes in waves. core-provider handles 5 definitions at a time and means to wait for each rollout, but the wait is satisfied by the old pod, so on an image change it ends at once (a paced roll is proposed in krateo-platformops/core-provider#949), a new pod is Ready in about 10 to 20 s, and the old pod then drains (up to 45 s) while it still counts against the quota. How many controllers really overlap is not measured. No roll waits for another, so a refused pod waits until finished rolls return what they borrowed and cannot deadlock the roll; a tenant needs at least about 0.85 GiB of requests.memory free for it to finish at all (the pages pool's 832Mi pod is the largest). The first upgrade is measured on a throwaway tenant before any other, and a roll paced by core-provider itself (a few controllers at a time, stopping when one does not become ready) is proposed in core-provider#949.
- The version is part of the vcluster Helm deploy entry, so each child's control plane restarts once.

## 2026-12-16 — child installer 0.3.834

- The child installer moves 0.3.832 -> 0.3.834 (`childKrateo.installer.version`), to be merged once 0.3.834 has settled on the demo parent. Measured on the two
  values.schema.json files: the root `required` list is unchanged and no path is removed. Added: `componentValues.dashboard-page.marketplace` (3 leaves) and a `componentValues.demo-pricing` node
  (a new component behind `features.showback`, which this chart does not set).
- Floors: every floor this chart asserts (installer 0.3.800, 0.3.751, 0.3.738, 0.3.786; otel-collector-daemonset 0.1.44; authn 0.36.0) is met (0.3.834 pins otel-collector-daemonset 0.1.52, authn 0.69.0).
  The portal 1.8.303 charts' `requires-*` annotations are met by the pins in 0.3.834: dashboard-page needs frontend and frontend-crd >= 1.8.202 (pinned 1.8.215), snowplow and snowplow-crd >= 1.12.92 (1.12.93),
  krateo-observability >= 0.1.57 (0.1.107), core-provider >= 2.13.156 (2.13.175); the other portal charts need frontend >= 1.8.214.
- The installer's `componentValues.otel-collector-daemonset.opentelemetry-collector.priorityClassName` is still a string, so the blank value the child writes is accepted.
- The version is part of the vcluster Helm deploy entry, so each child's control plane restarts once.

## 2026-12-16 — child installer 0.3.832

- The child installer moves 0.3.822 -> 0.3.832 (`childKrateo.installer.version`), after 0.3.832 rolled on the demo parent. Measured on the two
  values.schema.json files: the root `required` list is unchanged; the only removals are `cdcPool.pages` as a named node (it is now an
  `additionalProperties` map, `pages` still accepted) and `gatedActions.entryValidationActions`, neither of which this chart sets. Everything else is additive.
- Floors: every floor this chart asserts (installer 0.3.800, 0.3.751, 0.3.738, 0.3.786; otel-collector-daemonset 0.1.44; authn 0.36.0) was met at 0.3.822 and still is.
  otel-collector-daemonset 0.1.49 -> 0.1.52, model-configs 0.1.5 -> 0.1.6 (`flashLow.reasoningEffort: ""` by default), authn 0.67.0 -> 0.69.0, frontend 1.8.213 -> 1.8.215.
- The installer's `componentValues.otel-collector-daemonset.opentelemetry-collector.priorityClassName` is still a string, so the blank value the child writes is accepted.
- The version is part of the vcluster Helm deploy entry, so each child's control plane restarts once.

## 2026-12-14 — child installer 0.3.822

- The child installer moves 0.3.806 -> 0.3.822, the parent installer tag, which children follow (`childKrateo.installer.version` in the
  child-platform-profile values). Measured on the two values.schema.json files: nothing this chart writes is removed or retyped, and the root
  `required` list is unchanged. The only keys 0.3.822 drops are under `componentValues.cmp-usage-collector.hostMeter` (`indexWriter`, `rollout`,
  `platformBlueprint`, `platformFootprint`), which this chart does not set. `check-child-installer-schema.sh`, `check-child-installer-render.sh`
  and `check-child-gated-actions-schema.sh` pass against it (gated actions on and off, the pages `cdcPool` override).
- core-provider and core-provider-crds move 2.13.172 -> 2.13.173; the cdc image tracks the chart appVersion, so each child's cdc moves too.
  This fixes core-provider#900 (cdc CPU grows with process uptime; the pages pool measured 1.1 cores after about 39 hours on demo children).
- From 0.3.808 the installer gates `access-requests-page` on `features.identityLifecycle` (`requiresFeatures`). Children do not run
  identity-lifecycle, so their pages pool no longer fails every ~15 s on `namespaces "krateo-access-requests" not found`.
- It ships in the same release as child gating, so each child restarts once.
- Intended removal (product owner's decision). On children, installer 0.3.822 no longer emits `access-requests-page` (pin 1.8.302,
  `requiresFeatures: [identityLifecycle]`). The installer then prunes its CompositionDefinition, core-provider uninstalls the
  AccessRequestsPage instance, and the CRD is deleted. This is safe by derivation, not by measurement: this chart's child feature list
  (`chart/templates/vcluster.yaml`) never sets `identityLifecycle`, so it takes the installer default `false`; the page's RBAC never applied in
  children (`namespaces "krateo-access-requests" not found`), so no data and no PVC are lost. Nothing was read from a child; the staged
  rollout is the measurement, and a child whose AccessRequestsPage instance had RBAC applied would contradict it. Nothing is added to the
  installer's `files/allowed-component-removals.yaml`, which does not govern pinned components.

## 2026-12-14 — children enforce gated actions like the parent (profile key change)

- The ChildPlatformProfile's `childKrateo.gatedActions` now has the global `validationActions: [Deny]` and a per-entry `validationActions` on
  `actions[]`. 13 of the 15 entries inherit `[Deny]`; `admission.vap.write` and `admission.vapbindings.write` carry `[Audit, Warn]` by
  design (the apiserver never evaluates admission policies against admission-policy objects, so they cannot enforce; RBAC is the control).
  `entryValidationActions` (all entries at `[Audit, Warn]`, global unset) is gone: **BREAKING** for a profile that sets it, the closed
  schema refuses the key.

## 2026-12-14 — blueprint-rollout: the image index is removed (BREAKING values change)

- Nothing writes or reads the blueprint image index any more, so blueprint-rollout drops it: the `imageIndex` value, the
  `krateo-blueprint-image-index` ValidatingPolicy, the platform anchor Role and RoleBinding, and their tests and docs.
  The record guard no longer reserves the platform index name (`platform`); `reservedNames` alone decides.
- **BREAKING** a release whose values carry `imageIndex` (any key under it) fails the closed schema: remove `imageIndex`
  before upgrading. The chart renders with its defaults, so `ci/default-values.yaml` is gone. Existing
  `blueprint-images-*` ConfigMaps are no longer guarded and can be deleted by hand.

## 2026-12-14 — child access (off by default)

- `childAccess` (a platform setting read from the `ChildPlatformProfile` `default`, off when absent) gives each child a read-only identity `showback-reader` (ServiceAccount, ClusterRole,
  ClusterRoleBinding and a long-lived token Secret in the child's `krateo-system`), a parent Secret `<instance>-child-access` with key
  `kubeconfig` readable only by the collector's ServiceAccount, and `status.childAccess` on the composition. The ClusterRole's extra
  `(group, kind)` grants are rendered from a `lookup` of the MeterDefinitions on the parent. Rotation is `rotationDays` (default 90)
  or a raised `rotationEpoch`. With it off the render is byte-identical to before. See [child-access](./child-access.md).

## 2026-12-14 — blueprint contract: resource requests check (Audit only)

- New `krateo-blueprint-resource-requests` policy in the blueprint-contract chart: every container of a blueprint's workload
  should set `resources.requests.cpu` and `resources.requests.memory`. Audit only, with no Deny value; switched by
  `resourceRequests.enabled`.

## 2026-12-13 — platform image index follows the platform's running images (BREAKING values change)

- The platform entry of the image index guard is no longer checked against `status.chartImages.chartDigest` of a
  CompositionDefinition (rendered at chart defaults, so installed overrides never reached it). It is checked against
  `status.platformImages.digests` of the platform's own composition, a list the platform projects from its running pods:
  rule 12 refuses every write while that list is missing or empty; rule 08 refuses an added key whose image digests are
  not all in it. The key is no longer compared (CEL cannot recompute sha256); rule 03 still requires `sha256-<64 hex>`.
  Keys already in the index stay (append-only, rules 06 and 07 unchanged).
- **BREAKING** `imageIndex.platformAnchor`: `apiVersion` and `kind` are replaced by `group`, `version`, `resource`.
  Defaults are now `group: composition.krateo.io`, `resource: installers`; `version`, `namespace` and `name` have no
  default and are required, so the chart renders only when they are set (the version changes with every platform
  release). The path `status.platformImages.digests` is fixed, not a value. `platformAnchorRbac` follows the new
  group and resource (Role and RoleBinding in the anchor namespace, never a ClusterRole).

## 2026-12-13 — schema defaults no longer trip platform-owned CEL rules

0.2.129 declared `childKrateo.platformStatus.enabled` with `default: true`. The API server applies structural defaults before CEL, and the generated CRD gives the parent a default too, so every write of a SelfserviceKrateo with `spec.childKrateo` was refused by `!has(self.platformStatus)` and migration from 0.2.128 failed. The default is removed from the schema; the effective default stays `childKrateo.platformStatus.enabled: true` in values.yaml, merged by Helm, so the status page is still on by default. The same audit over the whole schema found no other default under a forbidden property.

`childKrateo.gatedActions.entryValidationActions` carried a typed `anyOf` that the CRD generator cannot express (the platform reported SchemaFullyEnforced=False and dropped it). It is now `maxItems: 2`, the item enum, and a CEL rule on the array accepting exactly the same set: empty, [Deny], [Audit], [Warn], [Audit, Warn]. The template also refuses any other combination, because Helm does not evaluate CEL.

`hack/check-schema-crd-safe.sh` (lint workflow) now fails on both classes, with planted controls. The repository has no CRD generator, so there is no live admission check; the static check is what guards this.

## 2026-12-13 — per-tenant keys for child-sso-federation

- child-sso-federation now requires `mfa.username`, `mfa.adminGroup` and `openstack.project` and has no defaults (the old defaults were one fixed persona that every tenant child received).
  The chart derives them per tenant, so an existing composition needs no edit: `mfa.username` from `childKrateo.ssoFederation.username`, else the `krateo.io/tenant-username` annotation on the
  composition's namespace, else `childAdmin.username`; if none resolves the render fails and never turns the step-up off. `mfa.adminGroup` from the instance's parent SSO group (without parent SSO:
  `ssoFederation.adminGroup`, else `<instanceName>-admins`). `openstack.project` from `ssoFederation.openstackProject`, else `instanceName` (each child runs its own Keystone).
- `childKrateo.ssoFederation.demoUser` is renamed `username` (no CR set it).
- The pin moves to 0.1.22 (federation and identity charts). That release reads `tenantUser.username`, `mfa.username` and `openstack.project`, and its schema refuses `demoUser`, `demoUserAvatarURL` and `demoUserPassword`, so the old names `demoUser` and `demoProject` are no longer passed. No password key is passed: the chart generates the tenant password and keeps it across renders in Secret `<username>-password`, so no `tenantUser.passwordSecretRef` is set.
- Public comments and the schema example no longer name tenants or internal hosts.

## 2026-12-13 — a child is just another composition: no parent read into the child

- Removed the read-only child reader: the ServiceAccount `composition-reader`, the ClusterRole and binding `krateo-composition-reader`, the
  vcluster `exportKubeConfig.additionalSecrets` entry that wrote host Secret `composition-images-reader`, and the `controlPlane.proxy.extraSANs`
  entry that existed only for that Secret's server host. The check `hack/check-composition-reader.sh` and its lint step go with them. Nothing on
  the parent reads into a child any more: no child credential and no cross-cluster call. The log entry below about the SAN describes a change that no longer exists.
- Kept: the in-child `composition-images` RESTAction and the apiRef on catalog blueprints. They give each composition inside the child its own
  `status.runningImages`, which the tenant and the child's own page read inside the child.
- The SelfserviceKrateo composition now carries `status.runningImages`, `status.runningImagesByComposition` and `status.childPlatform`
  (total, ready, notReady, a sorted list of not-Ready pods by inner namespace and app name with the reason, and the component versions of the child's
  `krateo-system`), all from the pods vcluster syncs into the composition's own namespace. One new stage `childFleet` in `selfservice-status`
  (same path as `childPods`, always selected by `managed-by`); the three `statusDataTemplate` entries are the installer's to declare.
  The pod read is granted by core-provider as a Role in the composition's namespace; nothing is rendered here for it. Child-etcd-only facts (the child
  Installer's version and conditions, compositions with healthy pods and a CR that is not Ready) are not visible from the host and stay in the in-child
  page. See [child-composition-status](./child-composition-status.md).
- `runningImagesByComposition` entries are `{compositionId, group, kind, namespace, images}`: the blueprint contract's pod-template labels grow
  `krateo.io/composition-kind` and `krateo.io/composition-group` (from Krateo's injected `global.compositionKind` and `global.compositionGroup`, `| default ""`, never
  `required`), checked by a second `pod-identity` validation and by `hack/check-pod-identity-required.sh`. A consumer maps a claim to a blueprint by kind.

## 2026-12-13 — child platform status page on by default

- `childKrateo.platformStatus.enabled` now defaults to true: every child gets the page. `enabled: false` still renders byte-identical to a render
  without the feature. Existing children get it on their next roll; the init-helm list grows by one entry, which changes the vcluster config hash
  and so rolls the child control plane (vcluster 0.36.4: `_vclusterconfighash.tpl:1-4`, `statefulset.yaml:49`; see
  [child-platform-status](./child-platform-status.md)). `childKrateo.blueprintRollout.enabled` is unchanged (false). The page needs no snowplow
  restart: new grants apply within about a second; a user whose token predates the group mapping signs in again.

## 2026-12-13 — child platform status page (draft)

- New chart `child-platform-status`, delivered as the child's last init-helm entry when `childKrateo.platformStatus.enabled` is true (platform-owned,
  later made the default, so the `Vcluster` CR is unchanged otherwise): a portal page inside each child that shows the child installer's chart version and Ready
  condition and the compositions that are not Ready, sorted, with counts. A Flex page reads one RESTAction, which lists the child's compositions under the
  caller's own RBAC; nothing leaves the child. The child's top-level Installer CompositionDefinition takes no `apiRef` in installer 0.3.806 (it is built
  from the chart's own template and no value reaches it), so the version and the verdict come from the composition's standard
  `status.helmChartVersion` and `status.conditions`. See [child-platform-status](./child-platform-status.md).

## 2026-12-13 — the exported reader's host is a certificate SAN

- The reader kubeconfig's server is `https://<name>.<host-ns>.svc:443` and the parent verifies TLS against that host. vcluster 0.36.4's
  serving certificate (the one the Service's 443 reaches, via 8443) carries `kubernetes.default*`, `localhost`, `127.0.0.1`, the Service
  name, `<name>.<host-ns>`, the Service ClusterIP, pod IPs and `controlPlane.proxy.extraSANs` (`pkg/server/cert/cert.go` @v0.36.4,
  lines 54-60, 224, 242), but not the `.svc` forms. `controlPlane.proxy.extraSANs` now lists that host, built from the same value as the server.
- Existing children get the SAN when their vcluster rolls: the new value changes the StatefulSet's config and the syncer restarts. The
  certificate is regenerated on start and every 2s thereafter whenever a wanted SAN is missing (`sansChanged`, cert.go:107, 367;
  `Run`, syncer.go), so no manual restart is needed beyond the roll.

## 2026-12-13 — child installer 0.3.806

- The child installer moves 0.3.804 -> 0.3.806, the parent installer tag. Measured on the two values.schema.json files: nothing this
  chart writes is removed, retyped or newly required, and the root `required` list is unchanged. 0.3.806 declares
  `componentValues.gatedActions.actions[].validationActions` (per-entry rollout mode), which `childKrateo.gatedActions` needs: 0.3.804
  prunes it silently. It also relaxes `gatedActions.actions[].match` (verbs may include `connect`, `group` may be empty) and adds
  optional blocks only (`blueprint-rollout` platform image index, `cmp-usage-collector` platform footprint, `snowplow.rbac`,
  `exposure.edge.infrastructure`). The step-up feature stays off by default.

## 2026-12-13 — step-up gating in every child (draft until the installer ships it)

- `childKrateo.gatedActions` (platform-owned, off by default) renders `componentValues.gatedActions` in each child's Installer CR: `enabled`,
  `readerGroup` and 15 gated entries appended to the installer's built-ins, each carrying its own `validationActions` (then the chart value
  `entryValidationActions`, superseded 2026-12-14 by the global `validationActions` and the per-entry key). Off renders nothing. The schema mirrors the installer's: the mode is one of `[Deny]`, `[Audit]`, `[Warn]`, `[Audit, Warn]`; verbs include `connect`;
  `group` may be `""`. It only works against a child installer that declares the key, so it stays off until the pin carries it.

## 2026-12-13 — the platform image index entry has an anchor, not a record

- `blueprint-rollout`: the image index guard has one new rule set for the entry named `imageIndex.platformName` (default `platform`). It has no
  record; a digest key is admitted only when it equals `status.chartImages.chartDigest` of `imageIndex.platformAnchor` (default the
  `CompositionDefinition` `krateo-system/installer`), `:` written as `-`. A missing anchor or one with no chartDigest refuses the write; `metering`
  must be `host`. Writer-only, no delete, shape and append-only are unchanged, and every other entry still follows its record. The anchor
  is looked up with `resource.List` for a clear refusal, so a Role and RoleBinding give Kyverno's admission controller `get` and `list` on it
  (`imageIndex.platformAnchorRbac`), in the anchor's namespace, never a ClusterRole.
- The record guard now also refuses to register a blueprint named `imageIndex.platformName`, so no blueprint can launder images into the
  platform entry. This is the one change to the record guard.

## 2026-12-12 — the chart can be rendered for image recording

- The root chart's `Chart.yaml` carries the annotation `krateo.io/render-values: render-values.yaml`, and the package carries that file (preview
  `instanceName`, placeholder child admin, no secret). core-provider can render the chart with it as user values to record its images;
  `instanceName` stays required with no default. The render contains no container image reference: the only image fields are
  `etcdSnapshots.image` and the agent settle image, both off unless enabled, and the preview file sets neither.
  `hack/check-render-values.sh` (lint workflow) fails if the annotation points to a file missing from the package or one that does not render.

## 2026-12-12 — step-up sign-in for the child's parent SSO

- The `child-parent-sso` chart has a new `stepUp` value (`enabled`, `acrValues`, `maxAge`, `sendMaxAge`, `ttl`; the fields of authn's
  `OIDCStepUp`), closed and typed in its schema. Enabled by default (`[gold]`, 5m, true, 15m), it renders `spec.stepUp` on the child's
  `OIDCConfig` `parent-sso`; disabled, the output is byte-identical to before. The main chart passes only `stepUp.enabled: false`,
  when the platform key `parent-sso-step-up` (optional, default `"true"`) is `"false"`; tenants cannot choose it.

## 2026-12-12 — step-up flow bound to each child's sign-in client

- With parent SSO on, each child now also gets a `KeycloakClientFlowBinding` `child-<owner>.<instance>-stepup` next to its `KeycloakClient`
  (same configuration, realm and clientId; `type: browser`), binding the parent realm's step-up flow so a child user asking for `acr=gold`
  gets the OTP level. The flow alias is the optional platform key `parent-sso-step-up-flow-alias`, default `krateo-portal-stepup`; like every
  parent-SSO setting it is platform-owned, so the closed schema takes no CR value for it. It needs keycloak-config-kog 0.19.0 or later.
  The client sets neither `authenticationFlowBindingOverrides` nor `defaultClientScopes`. Deletion mirrors the client: the binding carries no deletion policy of its own and
  goes with the instance's namespace.

## 2026-12-12 — the agent gateway's write tools go to the child's members

- With agents and parent SSO on, the child installer gets `agentgateway-policies.toolWriters.groups` set to the child's member group
  (`child:<owner>.<instance>:member`), the group its tokens carry. The key needs installer 0.3.800+ and agentgateway-policies 0.8.14+:
  an installer pin below 0.3.800 now fails the render instead of being pruned silently. The installer pin is not moved here; the
  grant renders once the pin is 0.3.800 or later. With agents off or parent SSO off the output is unchanged.

## 2026-12-12 — child installer 0.3.804

- The child installer moves 0.3.803 -> 0.3.804, the parent installer tag. Measured on the two values.schema.json files: they are
  identical, so no `componentValues` key this chart renders is removed or narrowed.
- The tag moves core-provider and core-provider-crds 2.13.171 -> 2.13.172 (honours the chart's `krateo.io/render-values`
  annotation) and frontend, frontend-crd and builder-gate 1.8.204 -> 1.8.205. portal stays 1.8.299 and keycloak-config-kog 0.20.0.

## 2026-12-12 — child installer 0.3.803

- The child installer moves 0.3.802 -> 0.3.803, the parent installer tag. Measured on the two values.schema.json files: 0.3.803 is a
  superset (12 key paths added, none removed or retyped: `componentValues.authn.basic.listed`, `components[].unlessFeatures`, and the
  `exposure.edge` enabled, gatewayClassName and certificate block). The values this chart renders for the child installer, in seven
  shapes, validate against both schemas; a planted unknown key is refused by both.
- The tag moves authn and authn-crd 0.65.0 -> 0.67.0, which adds the group `krateo:principal:human` to each person's sign-in
  credential (the marker step-up gating in the child needs; a credential issued earlier lacks it until the person signs in again).
- gateway-api-crds gains `unlessFeatures: [agentGateway]`. A child is unaffected: this chart never sets `features.ingress`, so a child
  has no gateway-api-crds component, with or without `features.agentGateway`, and the new `exposure.edge` block is off by default
  and not set here.

## 2026-12-12 — child installer 0.3.802 (children catch-up)

- The child installer moves 0.3.792 -> 0.3.802, the parent installer tag, so children catch up with the parent in one release together
  with the pages CDC pool override. Measured on the two values.schema.json files: 0.3.802 is a superset, adding keys only (see the
  schema diff in the pull request); nothing removed or retyped. Per tag: 0.3.793 portal and frontend pins, 0.3.794 keycloak-config-kog,
  0.3.795 observability 0.1.102, 0.3.796 keycloak theme, 0.3.797-0.3.801 further component pins, 0.3.802 agentgateway-controller and
  agentgateway-policies 0.8.14 plus core-provider and core-provider-crds 2.13.171.

## 2026-12-12 — child installer 0.3.792

- The child installer moves 0.3.791 -> 0.3.792, the parent installer tag. values.yaml and values.schema.json are identical; only the
  frontend, frontend-crd and builder-gate component pins move (1.8.201 -> 1.8.202). Nothing this chart writes is affected.

## 2026-12-12 — LLM budget alerts follow the broker's access-log contract

- `llm-budget-<instanceName>` and `llm-unpriced-<instanceName>` now read the LLM broker's final access-log rows: `ServiceName`
  `krateo-gateway`, `ScopeName` `agentgateway.access`, selected by `LogAttributes['tenant']` (the key's `metadata.tenant`, the instance
  name). They used to select by `LogAttributes['owner']`, which put a user's whole spend into every one of that user's instances' alerts.
  The budget sums `toFloat64OrNull(cost_usd)` over rows with `cost_status = 'priced'`; the unpriced alert counts rows whose `cost_status`
  is not `priced` and that carry input tokens. The default service-name list is now `krateo-gateway` only. A namespace without the
  `krateo.io/tenant-user` label no longer blocks the render, since the alerts no longer read the owner. Limits still fail closed. The
  alerts stay quiet until the broker's access-log export is on the deployment.

## 2026-12-12 — child installer 0.3.791

- The child installer moves 0.3.790 -> 0.3.791, the parent installer tag. The installer's values.schema.json differs only by an
  added optional `priorTrial` block; nothing this chart writes is removed, retyped or newly required. The rest of the release is
  identity-lifecycle pin bumps and a step-up condition change.

## 2026-12-12 — child installer 0.3.790

- The child installer moves 0.3.787 -> 0.3.790, the parent installer tag, so every child runs the installer the parent runs. The
  installer's values.schema.json differs only by an added optional keycloak `emailActionsClient` block; nothing this chart writes
  is removed, retyped or newly required. The rest of the release is component pin bumps.

## 2026-12-12 — child installer 0.3.787 and a smaller child core-provider CPU request

- The child installer moves 0.3.784 -> 0.3.787. Releases 0.3.787+ declare `spec.core-provider.resources` and
  `spec.core-provider.chartInspector.resources`; 0.3.784 prunes them silently. 0.3.787 is the version the demo parent runs.
- The child's installer values now carry a top-level `core-provider` block (core-provider is a dependency of the installer, so it is
  not under `componentValues`) with `requests.cpu` for the controller and for the chart inspector, each
  `childKrateo.coreProvider.requests.cpu` / `childKrateo.coreProvider.chartInspector.requests.cpu` (default 250m). The tenant
  quota counts requests.cpu only; the chart defaults are 500m for the controller and 1 CPU for each of two inspector replicas, so
  this saves about 1.75 CPU per child. Memory and limits keep the chart defaults. Platform-owned: a CR that sets it is refused.

## 2026-12-11 — registry credential no longer stored in the composition spec

- The private-registry pull token was written into the nested `Vcluster` composition's spec (an init-manifest Secret
  `agentiko-registry-pull`), which a tenant can `get`. The chart now renders the token only as a Secret
  `<clusterName>-registry-pull` in the tenant's host namespace (a tenant has no Secret verbs there) and has vcluster sync that
  one Secret into the child as `krateo-system/agentiko-registry-credential` (`sync.fromHost.secrets.mappings.byName`, loft/vcluster
  0.36). The spec holds only the two names; the child installer's `registryAuth` `passwordRef` points at the synced Secret.
  On upgrade the old init-manifest Secret leaves the manifests and vcluster deletes it from the child, so the token disappears
  from the spec and the new Secret takes over under a new name. The old token was readable, so rotate it. Still carried in specs
  and not changed here: the child admin password (parent SSO off) and a generated or supplied LLM client key.

## 2026-12-11 — child installer 0.3.784 and a smaller child snowplow CPU request

- The child installer moves 0.3.754 -> 0.3.784, which lowers the installer's default CPU requests (core-provider chartInspector
  1 CPU -> 500m, clickhouse-server 1 CPU -> 400m, mongodb-kubernetes-operator 500m -> 100m). Between the two installer
  values.schema.json files, no key this chart writes is removed or retyped. The merge waits until 0.3.784 has run on a parent.
- The child's snowplow now requests `childKrateo.snowplow.requests.cpu` (default 250m, was 500m): it measured 0.04 to 0.08 CPU in
  use. The field is platform-owned, so a resource that sets `childKrateo.snowplow` is refused at admission. Memory and limits
  are unchanged, and the parent's snowplow is not touched.
- Installer 0.3.784 refuses a feature whose value differs from its default unless it is listed in `valuesOwnedFeatures` (a fresh
  install would apply it and an upgrade never would). The child installer values now list every feature the chart sets (portal,
  coreAgents, specialistAgents, agentGateway, githubProviderKogConfig, and serviceDesk when on). The render check caught this.

## 2026-12-11 — the child's parent sign-in button says what it is

- The child portal's button for the parent Keycloak showed authn's default "Login with OIDC". The `parent-sso` OIDCConfig now sets
  `spec.graphics.displayName` to "Sign in with your Krateo account", a `child-parent-sso` value (`displayName`) whose default applies:
  `chart/templates/vcluster.yaml` passes nothing and tenants have no knob. authn's CRD requires all four `graphics` fields once
  the object exists, so `icon`, `backgroundColor` and `textColor` render as empty strings.

## 2026-12-11 — the unmetered plan gets no budget alert

- Once the platform configured any `llm-budget-daily-usd-*` key, a tenant on the plan `unmetered` failed to render
  (`plan "unmetered" has no daily LLM budget`), although that plan is deliberate and the trial-reaper never meters or reaps it.
  The plan `unmetered` now renders neither `llm-budget-<instanceName>` nor `llm-unpriced-<instanceName>` and is not refused.
  Every other plan without a limit still fails closed. The name lives in one helper, `selfservice-krateo.unmeteredPlan`.

## 2026-12-09 — each child with agents runs its own agent gateway

- The Autopilot rail in a child portal posted to `/autopilot/` on the portal host and got a 404: the frontend default
  `AUTOPILOT_API_BASE_URL` is served by nothing in a child. With agents on, the child installer now gets
  `features.agentGateway`, `agentgateway-policies` with `llm.enabled: false` (model calls still go to the parent broker) and a
  CORS origin of the portal, and the frontend gets `AUTOPILOT_API_BASE_URL: https://agent.<tenant>.<domain>`. The tenant edge
  gains a fifth host, `agent.<tenant>.<domain>`, an alias Service plus HTTPRoute to the child's synced gateway pods on 8080,
  covered by the existing wildcard certificate. The gateway's proxy Service is ClusterIP (no extra LoadBalancer) and guardrails are off, as its LLM route is. Agents off renders none of it. See [child-agent-gateway](./child-agent-gateway.md).

## 2026-12-09 — no schema construct a structural CRD cannot enforce

- `tenantIsolation.parentGateway.name` was `oneOf` a string or a list of strings. The CRD generated from `values.schema.json` is
  structural and cannot express two shapes for one field, so the generator degraded the field to preserve-unknown and the
  CompositionDefinition reported `SchemaFullyEnforced=False`. It is now one shape: a list of non-empty strings, at least one item
  (`values.yaml` already used a list). The network policy template only ranges over the list; a bare string is refused by the schema.
  Rendered output for the default values and the CI values is byte-identical before and after.
- `hack/check-platform-chart-schemas.py` gained a rule for every chart, `chart/` included: no `oneOf`/`anyOf` whose branches have
  different `type`s and no array-valued `type`. A same-type `oneOf` (enum variants) passes. The self-test plants each violation and
  a clean case, in the lint workflow. The existing `not` guards (forbidden verbs, `*`, `secrets`, `:latest`) stay: they constrain
  values without a type, which a structural CRD can carry.

## 2026-12-09 — platform charts accept an empty composition spec

- `tenant-capacity` and `selfservice-status` declared a root `required` in `values.schema.json`. A chart installed as a platform
  component gets `global` injected and its composition CR can be empty, and the generated CRD took the `required` literally, so the
  empty CR was invalid even though `values.yaml` had a default. The root `required` is gone; `platformConfig` and
  `vclusterCompositionVersion` now carry a schema `default` equal to their `values.yaml` value, so the CRD defaults them.
  `hack/check-platform-chart-schemas.py` keeps it that way for every top-level chart except `chart/` and the fixtures (no root
  `required`; a closed root declares `global`), with a planted-control self-test, in the lint workflow.

## 2026-12-09 — tenant quota raised to 120 pods and 16 CPU

- `tenant-onboarding` now generates `tenant-quota` with `pods` 120 (was 100) and `requests.cpu` 16 (was 14); `requests.memory`
  stays 24Gi. A child with the agent fleet used 94 pods and 12795m; the child agent gateway adds 9 pods and 510m, and a roll
  needs one more pod of 1000m, which the old quota refused. Uniform for all tenants. Tenants still on the legacy policy keep the
  old quota until the hand-over regenerates it. See [tenant-onboarding](./tenant-onboarding.md#base-quota-size).

## 2026-12-09 — the tenant edge is the only public entry to a child

- With `childKrateo.ingress.domain` set, the child installer now gets `exposure.type: Gateway` (`childKrateo.exposure.edgeType`),
  so a child's authn, frontend, snowplow and sse-proxy Services stay `ClusterIP` instead of each being synced to the host as
  a public `LoadBalancer` reachable over plain HTTP, bypassing the edge. Without an edge, `exposure.type` is unchanged. See
  [Edge-only exposure](./configuration.md#edge-only-exposure).

## 2026-12-09 — tenant-capacity ships its platform-key contract

- `tenant-capacity/files/platform-keys.yaml` declares the one key the chart reads from `krateo-system/selfservice-platform`
  (`max-children`), in the format of the composition chart's contract. The chart refuses to render if `platformConfig.key` is not
  declared there, so the file cannot fall behind the policy. Relocating the key now needs the new name declared first; the
  namespace and name stay free. No consumer reads the file yet. See [tenant-capacity](./tenant-capacity.md#platform-contract).

## 2026-12-09 — the kind tests wait for Kyverno's policy webhook, not just its rollout

- A rolled-out Kyverno Deployment is not a serving webhook: in CI the verdict test installed blueprint-rollout 0.45 s after
  the four controllers rolled out and its first ValidatingPolicy was refused by `validate-policy.kyverno.svc`. Every kind
  script that installs Kyverno and then applies Kyverno policies now polls a server-side dry run of a minimal valid
  ValidatingPolicy (bounded at 180 s) and passes "Kyverno policy webhook answers" before the install. `kind-l1.sh` and
  `kind-scope.sh` already did; added to `kind-l2.sh`, `kind-l3.sh`, `blueprint-rollout/hack/kind-test.sh`,
  `tenant-capacity/hack/capacity-proof.sh` and `instance-name-proof.sh`.

## 2026-12-09 — selfservice-status takes the Vcluster version from one value

- The `vcluster` stage hardcoded `composition.krateo.io/v0-37-9` in its path, a second literal beside the one
  `chart/templates/vcluster.yaml` emits, so a bump of one silently broke the readiness stage. The version is now the
  value `vclusterCompositionVersion` (schema-checked), and `hack/check-vcluster-version.sh` in lint fails when it
  differs from the emitted apiVersion or when the template regains a literal. It stays static because core-provider
  enumerates the read set before any composition exists. See `child-readiness.md`.

## 2026-12-09 — child-readiness live test waits for converging state

- The kind test asserted "every synced pod has a Ready condition" once, right after the three pods
  appeared; a freshly synced pod may not have reported its conditions yet, so the check raced. It now
  polls until every synced pod carries a Ready condition (any status), then asserts as before. The
  one-shot check that the portal stage returns one HTTPRoute, made right after the "not ready" poll,
  had the same shape and now polls first too. Checks on stable state are unchanged.

## 2026-12-09 — tenants read the core events of their own namespace

- `tenant-access` adds `events` (core group only, not `events.k8s.io`; get/list/watch) to its capability, so a
  tenant can see why a pod or route of its composition is not ready. Same mechanism: a namespaced RoleBinding
  per tenant namespace, no ClusterRoleBinding.

## 2026-12-09 — tenants read the pods of their own namespace

- `tenant-access` adds `pods` (core group, get/list/watch) to its capability. The portal evaluates
  `selfservice-status` with the viewing user's own permissions, and its `childPods` stage lists the
  child cluster's synced pods in the tenant namespace; a tenant could not, so child readiness showed
  as unknown. Same mechanism as before: a namespaced RoleBinding per tenant namespace, no
  ClusterRoleBinding. `pods/log`, `pods/exec` and Secrets stay ungranted.

## 2026-12-08 — user-layouts and tenant-onboarding render their objects at defaults

- Both charts defaulted to `enabled: false` and then rendered nothing and exited 0. The installer installs a chart only when its
  feature flag is on and never sets `enabled`, and its CI gate refuses a render with no objects, so neither chart could be pinned at
  a new version. `enabled` now defaults to true (6 objects for user-layouts, 3 for tenant-onboarding), and `enabled: false` fails
  the render with a template `fail` that says to disable the feature instead. The key stays, so existing values remain valid.
- Turning either chart on is now only the installer's feature flag. tenant-onboarding still refuses to install while the legacy
  ClusterPolicy exists; the migration e2e still proves that, now at the chart's defaults.

## 2026-12-08 — child installer 0.3.754, shipped default clears the blueprint-rollout floor

- The child installer moves 0.3.738 -> 0.3.754 (the version the demo parent runs). The blueprint-rollout switch needs a child
  installer of 0.3.751 or later and refused to render with the shipped 0.3.738; every rollout test overrode the version, so none
  noticed. A new test renders the switch on with the shipped default. 94 components against 93 (agentiko-mcp-server added,
  feature-gated); 36 pins move version only.
- A new CI step checks the child installer values the chart renders (default, agents, ingress, no SSO federation, rollout)
  against the pinned installer's values.schema.json: no violations at 0.3.754, and the same check at 0.3.734 fails on
  `defaultAlerts.containerLogs`, so it does detect a refused key.
- It also showed that `childKrateo.telemetryGateway.enabled` cannot work with any released installer yet (the key it sets
  is declared only on the installer's main branch). The switch stays off by default and is documented as such.

## 2026-12-06 — tenant-onboarding: the hand-over from tenant-namespace-on-login is proven on kind in CI

- New runbook `docs/tenant-onboarding-migration.md`. A workflow runs its command blocks on kind with Kyverno chart 3.9.2, with data in the
  tenants, and a planted control that deletes the legacy policy without the orphan flag and must lose the namespaces.
- The chart itself is unchanged: it deliberately never adopts an existing namespace, so a legacy tenant needs its
  `krateo.io/tenant-username` annotation before its four objects are regenerated (step 4 of the runbook).

## 2026-12-05 — blueprint-rollout: approverRbac.pageNamespace removed (breaking)

- The approver RBAC no longer renders a Role and RoleBindings in `approverRbac.pageNamespace`. That namespace is not
  created by this chart or by any other on a real cluster, so a first install of 0.2.94 failed. A chart grants RBAC
  only in namespaces it creates or the platform guarantees; page read access (widgets, RESTActions) belongs to the page
  chart that owns the page namespace.
- Breaking value removal: `approverRbac.pageNamespace` is gone from `values.yaml` and the closed schema, so a values file
  that still sets it now fails validation. Delete the key.
- Rendered RBAC is now 2 Roles and 2 RoleBindings per approver group (record namespace, `krateo-system`). A whole-chart
  test and the kind test assert that nothing renders outside the record, settings and rollout namespaces.

## 2026-12-01 — instanceName has no default

- `instanceName` is removed from `values.yaml`. Its default `""` violated the schema's own pattern, so the
  chart's defaults were invalid against its own schema (a defaults-render preview reported "the chart's
  default values are not valid"). It stays in the schema's root `required` with the pattern unchanged, so
  the generated CRD and the portal form still require it. Rendering without it now fails with the schema's
  "missing property 'instanceName'" instead of a pattern error on `''`. Rendered output with the value set
  is byte-identical; a new unit test pins the failure.

## 2026-11-30 — child installer 0.3.738, container-log alerts off in every child

- The child installer moves 0.3.734 -> 0.3.738 (frontend and builder-gate 1.8.132 -> 1.8.137, snowplow
  1.12.78 -> 1.12.87, the portal pages 1.8.239 -> 1.8.245, krateo-observability 0.1.66 -> 0.1.69;
  alerts-page, audit-page and reviews-page gain `pool: pages`). 93 components at both, none added or
  removed.
- Every child now gets `componentValues.krateo-observability.defaultAlerts.containerLogs: false`,
  hardcoded in the template next to the collector's child-mode values (they move together; not a tenant
  key), with or without Autopilot. The child's collector is OTLP-only (no container-log collection), so
  the alert rules that read container logs can never fire there. Installer 0.3.734's schema refuses the
  key; 0.3.738 accepts it and pins krateo-observability 0.1.69, so it is effective.

## 2026-11-30 — regression in 0.2.79: portal creates refused (builder-gate instances)

- 0.2.79 put `minItems: 1` on `childKrateo.agents.builderGate.instances`. The CRD generated from the
  schema carries that constraint but not the `values.yaml` default, and the portal form submits the
  array as `[]`, so every portal create failed with HTTP 422 ("should have at least 1 items").
  Fix: the schema drops `minItems` on the list (entries given still need `name` and a non-empty
  `builders`) and carries the three defaults as a schema `default`; the template renders those defaults
  whenever the list is empty or absent and the fleet is on, so an empty list never reaches builder-gate.

## 2026-11-30 — builder-gate instances for a child with Autopilot

- A child created with `agents.enabled` failed to install builder-gate: its chart (1.8.132, pinned
  by installer 0.3.734) refuses an empty `instances` ("would render NOTHING and report success"),
  where 1.8.97 silently rendered nothing, and the installer reported the child unhealthy. The
  installer's schema default for `instances` is not applied to componentValues, so the chart now
  writes `componentValues.builder-gate.instances` itself whenever coreAgents is on: `portal-builder`,
  `blueprint-builder` and `controller-builder`, overridable under `childKrateo.agents.builderGate.instances`
  (schema: non-empty array, each entry with `name` and a non-empty `builders` list). With agents off
  nothing is rendered and the output is unchanged.

## 2026-11-30 — child installer 0.3.734

- The child installer moves 0.3.721 -> 0.3.734, so every child runs frontend 1.8.132 and portal
  1.8.239. Diffing `chart/files/component-pins.yaml` at the two tags, 93 components at both, none
  added or removed, and 37 change version only (no chart or registry change). The installer's values
  schema accepts the child values this chart renders.

## 2026-11-29 — per-tenant log shipper (draft)

- New optional feature, off by default: ship each child's pod logs from the host nodes into that child's
  own ClickHouse. For every child the chart creates an `OtelCollectorDaemonset` composition in the shared
  namespace `krateo-tenant-logs` (its spec derived from the release, so the tenant's resource carries
  nothing), and adds a pods-only Role, an alias Service for the child's ClickHouse, a NetworkPolicy that
  admits only that child's shipper pods on 9000, and an External Secrets copy of the child's
  `chlog-writer` credential. The platform switch is the key `tenant-log-shipper` in
  `krateo-system/selfservice-platform`; with it off the render is byte-identical (snapshots recorded
  before the change). Details: [per-tenant log shipper](log-shipper.md).
- Why a composition and not a chart dependency: Helm fixes a subchart's values before any template
  renders, so a dependency's per-child inputs could not be derived here and would have had to ride in the
  tenant's resource.

## 2026-11-28 — hostPath floor in tenant host namespaces

- New `tenant-admission` platform chart: a native `ValidatingAdmissionPolicy` and binding that deny a
  Pod with a `hostPath` volume in any namespace labelled `krateo.io/tenant=true`. It is a separate
  chart, with no Kyverno dependency, so it applies on a platform whose tenant namespaces still come
  from the legacy onboarding policy as well as on one using `tenant-onboarding`. Details and the live
  proof: [hostile-tenant review](hostile-tenant-review.md#host-side-hostpath-floor-tenant-admission).
- Doc accuracy: the review now states the child PSS relabel result as observed (the label did not
  persist, mechanism not established), gives the vcluster hostPath checks as dated measurements
  (an etcd-datastore child not measured), and records the tenant label as confirmed on 13 tenant
  namespaces of the live platform.

## 2026-11-28 — the `health` entry declares an exact schema

An untyped `statusDataTemplate` entry is typed `string` (since core-provider 2.12.0), so the composition failed with `health in body must be of type string` (live proof on earlier PR 139). docs/child-readiness.md now shows the entry with
`schema: {type: object, properties: {ready: boolean, reason: string, message: string}}`, so the apiserver
rejects a mistyped `ready` at write time, which `preserveUnknownFields: true` would not. The projected
values (`{}` or `{ready: false, reason, message}`) are checked against it in `tests/filters.sh`.

## 2026-11-28 — the status RESTAction reports the child portal's pods

`Ready` on a `SelfserviceKrateo` came from the vcluster's control plane, about 6 minutes before the
child portal served (issue [#5](https://github.com/krateo-blueprints/krateo-selfservice-blueprint/issues/5)). `selfservice-status` gains
two stages (the Vcluster found by composition id, then its synced pods) that say whether the child's
frontend, authn and snowplow pods are all Ready, and docs/child-readiness.md carries the `health`
statusDataTemplate entry the installer declares to hold the composition at `Creating` until they are.
Nothing changes until that entry is declared. The entry reports live health on every resync, with no latch, so a child that goes NotReady after it was Ready is visible on the parent.

The reads are granted as a Role and RoleBinding in the composition's namespace (core-provider 2.13.138 and later), not cluster-wide: every path takes its namespace from the composition's extras, and a test fails on a cluster-scoped path or a namespace taken from a stage.

## 2026-11-28 — etcd surge report sorted

- The `krateo.io/etcd-surge` annotation on `tenant-quota` listed its entries in the order the engine
  returned them, which is not fixed (7 of 60 runs of the Kyverno CLI suite failed on the order alone),
  so the quota could rewrite itself on every scan. The entries are now sorted by text.

## 2026-11-28 — tenant quota leaves room for an etcd child's control-plane surge

- vcluster 0.36 rolls an etcd child's control-plane Deployment with maxSurge 1 and maxUnavailable 0, so
  an upgrade needs a second 2-CPU pod beside the old one, and the `tenant-quota` ResourceQuota refused
  it. The `tenant-onboarding` policy now adds one control-plane pod to `requests.cpu`, `requests.memory`
  and `pods` for each etcd child it finds in the tenant namespace (Deployment `<child>` plus StatefulSet
  `<child>-etcd`). The size is read from that Deployment's own pod template, so it follows the chart
  value that sets the control plane; embedded (SQLite) tenants render the quota unchanged. It shrinks
  back at the next scan after the child is deleted. `resourceQuota.etcdSurge.enabled: false` turns it
  off. A child counts only when a Helm release Secret named for it backs the Deployment pair (a tenant
  cannot write Secrets), and each child adds at most `resourceQuota.etcdSurge.max` (2250m, 320Mi); the quota carries an annotation per counted child recording read versus granted.
  Takes effect where this chart generates the quota (see docs/tenant-onboarding.md).

## 2026-11-28 — child installer 0.3.719

- The child's installer moves 0.3.711 -> 0.3.719, so every child's composition controllers move onto
  core-provider 2.13.136 (new ownership-Lease timing default 30s/20s/5s) and roll once. The keys
  0.3.719 made required (`core-provider.cdc.ownershipLease`, and the `agentgateway-policies`
  `toolTokenExchange` block when enabled) are not set by the child values this chart renders.

## 2026-11-28 — child service-account tokens kept in Secrets

- `chart/templates/vcluster.yaml` sets `sync.toHost.pods.useSecretsForSATokens: true` as a floor,
  after `.Values.vcluster` is merged and into any existing `sync.toHost.pods` map, next to the
  pod-security floor. Without it vcluster writes each child pod's service-account token as a
  `vcluster.loft.sh/token-*` annotation on the host pod, readable by anything with pod read in the
  tenant's host namespace. Tests: `chart/tests/sa_tokens_floor_test.yaml`.

## 2026-11-28 — a child runs its own collector

- The child installer lists `otel-collector-daemonset` as an installed component instead of
  `registerOnly`, with `componentValues.otel-collector-daemonset.opentelemetry-collector` set to
  `mode: deployment`, the logsCollection, hostMetrics and kubeletMetrics presets off, and
  `clusterRole.rules: []`. That is the no-host-access mode of otel-collector-daemonset 0.1.40: a
  Deployment with no hostPath, hostPort or hostNetwork, admitted under the child's baseline
  pod-security floor. A child previously had no collector, so no `krateo_audit` table and false
  "telemetry stalled" and disk alerts. Only OTLP is collected; container logs of the child's pods
  are not.
- The child installer moves 0.3.719 -> 0.3.721. Diffing `chart/files/component-pins.yaml` at the two
  tags, the only change is otel-collector-daemonset 0.1.36 -> 0.1.40 (93 components at both). 0.1.40
  supersedes 0.1.40 and has the same child mode. The installer's schema already declares these keys,
  so nothing is pruned. With the old pin (0.1.36) the same values render a Deployment whose collector
  exits at start-up (`receivers::hostmetrics: must specify at least one scraper`) and crash-loops,
  while the child's composition stays Ready; a child moved to 0.3.721 in place recovers.

## 2026-11-28 — datastore marked required on create

- `datastore` carries `x-krateo-required-on-create: true` in `chart/values.schema.json`. A portal
  release that understands the marker shows the field up front on the create form and requires it;
  the edit form ignores it. Until that portal release, the field stays under Advanced as before. The
  generated CRD is unchanged: core-provider drops every `x-` key that is not `x-kubernetes-*`.

## 2026-11-28 — tenants read their own audit records

- `tenant-access` adds `auditrecords.audit.krateo.io` (get/list/watch) to its capability, so the
  portal's "Recent changes" panel lists a tenant's own namespace instead of reporting that the audit
  trail is not shared. It rides the existing mechanism: the capability joins the tenant reader and
  `krateo-capability-roles` binds it with a namespaced RoleBinding per tenant namespace. No
  ClusterRoleBinding, no change to `tenant-namespace-on-login`.

## 2026-11-28 — child installer 0.3.711

- The child's installer moves 0.3.670 -> 0.3.711, so every child gets frontend 1.8.97 (with
  frontend-crd and builder-gate), portal 1.8.187 and core-provider 2.13.130, the versions the parent
  platform runs. The keys 0.3.711 made conditionally required (`core-provider.cdc.pool`,
  `components[].targetRef`, `components[].internalPeerUrls`) are not set by the child values this
  chart renders. Rolling this on a parent upgrades existing children.

## 2026-11-16 — trusted tenants see their own pool's nodes; child installer 0.3.670

- A trusted tenant's child (boundary proven: designated, pool node, both admission policies) now
  syncs the REAL nodes of its own pool, selected by `krateo.io/trusted-tenant=<ns>` with `all: false`,
  instead of fake nodes. Fake nodes carry no labels, so OpenStack's node-selected DaemonSets
  (openvswitch, libvirt, nova-compute) desired 0 pods in a child. Every other tenant keeps fake nodes.
  The pool taint is copied onto the virtual nodes by vcluster, so those DaemonSets also need the
  pool toleration: a blueprint value, measured in the trusted-tenant placement run (docs/trusted-tenant-placement.md).
- The child's installer moves 0.3.525 -> 0.3.670 (core-provider 2.13.105): OpenStack 0.3.65+ needs
  core-provider >= 2.13.103 in the child. Rolling this on a parent upgrades existing children.

## 2026-11-15 — trial-reaper never reaps a machine identity

The demo had a `tenant-onboarding` default (168 h trial) since 2026-11-05, and every machine
identity's namespace (core-provider, CDC, snowplow-seed) fell to the trial plan because none is in
`tenant-plans`. `tenant-installer-core-provider` expired and was torn down, then regenerated and torn
down again an hour later. A trial is a person's: the reaper now skips a tenant namespace whose
clientconfig carries authn's strategy `serviceaccount` or `self`, read as metadata only, and skips
for that pass any namespace whose clientconfig it cannot read. Adding machines to `tenant-plans`
would only move the problem to the next CDC identity a new composition version creates.

## 2026-11-08 — no child admin password with parent SSO (gate 0)

With parent SSO on, a tenant is just `instanceName`: `childAdmin` is no longer schema-required,
and the template refuses a `childAdmin.password` (a password in the CR is readable by anything
that reads the CR). The blueprint seeds no `admin-password` Secret: the child portal's built-in `admin` stays as
break-glass, its password generated inside the child by the portal chart and never synced to the
host. The owner signs in through the
parent Keycloak and is admin of the child through a `ClusterRoleBinding` of
`child:<owner>.<instance>:member` to `cluster-admin`, inside the child only, shipped by
`child-parent-sso` with the OIDCConfig. Parent SSO off: unchanged, same errors, byte-identical
render. See [configuration](./configuration.md#tenants-with-parent-sso).

## 2026-12-02 — blueprint rollout

New platform singleton `blueprint-rollout`. A Kyverno ValidatingPolicy guards the admin ConfigMap
`krateo-system/blueprint-rollout`, which records for each blueprint how far it is rolled out (`platform`,
`selected` tenants, `all`). The stage only moves forward, only after a passing test of the blueprint's
current record, and only by a rollout approver; the test keys are written by Kyverno's background
controller alone. Withdrawing a blueprint is deliberately refused for now. See
[blueprint-rollout](./blueprint-rollout.md).

## 2026-11-07 — parent SSO (gate 1)

A platform switch (`parent-sso-enabled` in `krateo-system/selfservice-platform`) lets a
child's portal sign its owner in through the parent Keycloak as a public PKCE client: the
parent gets a KeycloakGroup, a KeycloakClient and a GroupMembership per instance, the child an
OIDCConfig with no secret from the new `child-parent-sso` chart. The OIDCConfig is an
init-helm entry, not an init manifest: vcluster applies manifests before any chart, when
authn's CRD does not exist. Owner and instance are joined by `.` (`child:acme.dev:member`):
neither can contain one, so two tenants can never produce the same names. Off, the render is byte-identical (snapshot from 0.2.57). See
[configuration](./configuration.md#parent-sso-sign-in-to-a-child-through-the-parent-keycloak).

## 2026-11-04 — tenant capacity

New platform singleton `tenant-capacity`. A Kyverno ValidatingPolicy refuses a new
SelfserviceKrateo once the platform runs `max-children` instances (admin ConfigMap
`krateo-system/selfservice-platform`). Before, tenant N+1 got a child whose pods sat
`Pending` (`Insufficient cpu`) and never finished, with no error. No key means no cap;
an invalid value fails closed. See [tenant-capacity](./tenant-capacity.md).

## 2026-10-29 — tenant access

New platform singleton `tenant-access`. A tenant reads, in its own namespace only, the
resources its SelfserviceKrateo manages: services, certificates, gateways, httproutes,
networkpolicies and alerts. Secrets are never readable. It is an unbound capability
ClusterRole that joins the `krateo-capability-roles` tenant reader, which binds it per
tenant namespace. The portal Relations graph renders for tenants (saas#8). See
[tenant-access](./tenant-access.md).

## 2026-08-11 — Documentation Standard adoption

The repo adopts the Krateo Documentation Standard: the invariant docs bundle, a runnable
`examples/tenant-krateo`, and the shared `lint-docs` check wired into `lint.yaml`.

## 2026-08-10 — the one-namespace-per-tenant rule, observed live

Provisioning a child in the platform's own `krateo-system` was observed to add the
child's synced pods to the **parent's** Service Endpoints (parent and child run the same
charts under the same release name, so their pods carry identical labels). Roughly half
the parent's chart-inspector requests were answered by the child's pod, all the parent's
edge compositions went `Ready=False`, and the platform looked healthy while unable to
reconcile itself. The fix is structural: one child per namespace makes the collision
impossible rather than relying on label uniqueness. Nothing in the chart changed — every
host-side reference is already `{{ .Release.Namespace }}`.

## 0.2.x — the vcluster substrate

- **0.2.0 — k3k → vcluster.** The substrate moved from k3k to loft/vcluster. k3k shared
  mode on GKE Dataplane V2 / Cilium was fundamentally broken (child coredns `0/1`, DNS
  connection-refused, nested apiserver ClusterIP unroutable), and GKE ≥ 1.36's MultiCIDR
  allocator changed the "invalid ClusterIP" error text k3k parsed to auto-detect the
  host service CIDR — so the nested k3s fell back to `10.43.0.0/16` and every child
  ClusterIP became unroutable. vcluster's syncer resolves all of it; the k3k CIDR /
  `tlsSANs` / `mirrorHostNodes` / node-ipam / audit-secret machinery is gone.
- **0.2.2/0.2.3 — SSO federation (DESIGN-A).** When `childKrateo.ssoFederation.enabled`
  and `childKrateo.ingress.domain` are set, the child-sso-federation chart (Keycloak IdP
  + Keystone OIDC + Horizon WebSSO + token-bridge) and its prereq operators (CNPG, ESO,
  Keycloak Operator) are folded into the vcluster init as ordered extra helm releases.
  Every host and the OIDC issuer derive from `<instanceName>.<domain>`, so no new form
  fields are needed.
- **0.2.4 — step-up MFA.** With SSO federation active, a per-tenant
  `AuthenticationConfiguration` ConfigMap is seeded in the host namespace and the child
  apiserver's `--authentication-config` flag + the volume/mount are merged onto the
  Vcluster CR.

## 0.1.x — the k3k era (historical)

The pre-0.2.0 design ran on k3k and was proven end-to-end on a live k3k host. The design
decisions from that era that still hold:

- **Zero Jobs, no images.** The virtual control plane and per-tenant seeding are fully
  declarative — the child installer and admin credential ride the substrate's own init
  stage, because a Krateo composition's Composition Dynamic Controller ServiceAccount
  cannot get/delete hook Jobs.
- **Release-name collision fix.** `childKrateo.releaseName` must not be `krateo`: the
  installer umbrella pins its own composition-mode release `krateo`, and a collision
  makes the takeover adopt/prune the bootstrap engine's RBAC so the release oscillates
  forever. Default is now `installer`.
- **KrateoAuthBasic as a catalog blueprint.** installer 0.2.310+ ships no
  `krateo-auth-basic` CompositionDefinition, so the child registers it `registerOnly` to
  serve the `KrateoAuthBasic` CRD.

The k3k `persistence` / virtual-kubelet / nested-API / `serviceCIDR` gotchas do not apply
to the vcluster substrate and are retained in git history for reasoning only.
