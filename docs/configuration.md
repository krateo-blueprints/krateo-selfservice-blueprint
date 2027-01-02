---
type: Configuration
title: krateo-selfservice-blueprint — configuration
description: The whole config surface — the portal form fields, the static vcluster substrate, the child installer lineage and catalog blueprints, per-tenant ingress, and SSO federation.
resource: oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo
tags: [configuration, values, vcluster, ingress, sso]
timestamp: 2026-11-08T00:00:00Z
---

# Configuration

The chart splits its surface in two: the **portal form fields** (declared in
`chart/values.schema.json` and shown in the child's install form) and the **static
substrate/child config** below them in `chart/values.yaml`. The generated CRD is typed
from `values.schema.json`, which requires only `instanceName`. `childAdmin.username` is required
too unless the platform turns parent SSO on; the chart template enforces that, since a schema
cannot read the platform's settings (see [Tenants with parent SSO](#tenants-with-parent-sso)).
There is no password to enter: the child admin's password is generated in the tenant's namespace
and never sits in the composition ([child-admin-password](./child-admin-password.md)).

## Form fields

| key | required | default | effect |
|---|---|---|---|
| `instanceName` | yes | `""` | Name of this self-service Krateo instance; derives the `Vcluster` CR name and its namespace, and is the `tenant` the parent LLM gateway meters. Must be a lowercase DNS label of at most 40 characters (enforced by the schema). |
| `childAdmin.username` | yes, unless parent SSO is on | `""` | Login username, retained for records — the child portal admin login is always `admin`. |
| `childAdmin.password` | no: deprecated, refused on a new composition | none | Not an input any more. A composition created before it was refused may still carry one: it is read once, to carry that password into the generated host Secret, and never rendered again. See [child-admin-password](./child-admin-password.md). |
| `childAdmin.displayName` | no | `""` | Human-friendly name (defaults to the username). |
| `datastore` | on create | none | The store of the child's control plane, chosen once. A new instance is created on `etcd`, the only value a create accepts (the portal form fills it in). An instance created earlier keeps what it has, `sqlite` or no value (it predates the field and runs on SQLite), and can still be updated until it is re-created. It can't be changed, added or removed on an existing instance. What the namespace already holds wins over this field, so a child never switches: a switch would delete its data. See [Datastore](#datastore-etcd-only-for-new-children). |
| `openstackScope` | no | `identity` | Default OpenStack scope offered to the child admin (`identity` = identity tier, `full` = compute tier too). The child admin picks the final scope in their own portal. |

`childAdmin` is `additionalProperties: false` — an unknown key under it fails schema
validation.

## Datastore: etcd only for new children

New tenant children run their control plane on etcd. `datastore: etcd` is required when an
instance is created, and `sqlite` (kine on SQLite) is refused on create. SQLite is measured
to be chronically slow here: writes to the kine table average 1.7 s, the control plane
crashes when it loses its lease, and a SQLite child uses about 1.7 CPU cores more than the
same child on etcd.

Existing instances are not touched:

- An instance that already carries `datastore: sqlite`, or has no `datastore` because it
  predates the field, keeps validating and rendering exactly as before, and its other fields
  can still be updated. Moving it to etcd means creating a new instance: the store is chosen
  once, because a switch would delete the child's data.
- The CRD expresses this with two CEL rules on the composition (no `enum`, so a
  stored `sqlite` is never an invalid value on update):
  `oldSelf.hasValue() || (has(self.datastore) && self.datastore == 'etcd')` (a create must say
  etcd; an update is not asked) and
  `has(self.datastore) == has(oldSelf.datastore) && (!has(self.datastore) || self.datastore == oldSelf.datastore)`
  (an existing instance keeps its store, neither adding, removing nor changing it). A schema
  `pattern` of `^(etcd|sqlite)$` keeps the value domain closed.
- The chart's template helper `selfservice-krateo.etcd` is unchanged: what the namespace
  already holds still decides, so a sqlite child renders byte for byte as before.
- The portal create form is built from `values.schema.json`: `datastore` is a required
  field that defaults to `etcd`, and sqlite is no longer offered. The default lives only in
  the schema the form reads; the CRD carries none, because a CRD default would give a store
  to every older instance that has none. For the same reason `values.yaml` has no `datastore`
  key, so core-provider reports `SchemaDefaultsMatchValues=False` ("datastore: schema default, no
  values.yaml key"). That is by design and stays until the portal supports form-only initial values.

## The vcluster substrate (`vcluster.*`)

These values are spread verbatim onto the rendered `Vcluster` CR's `spec` (merged with
the per-tenant `experimental.deploy` block the template builds), so they map 1:1 to
loft/vcluster 0.36 chart values. **Platform-wide:** `vcluster` is part of the `ChildPlatformProfile`
(`spec.vcluster`, see [child-platform-profile](./child-platform-profile.md)), not of the composition.

| key | default | effect |
|---|---|---|
| `vcluster.controlPlane.statefulSet.resources` | 750m/3Gi → 6/4Gi | bounds the control-plane pod so tenants are quota-bounded (the quota counts requests). The limits leave room for an installer upgrade: at 1 CPU an upgrade stalls for an hour, and the control plane still uses all 4 CPU at rest, because its datastore is kine on SQLite. The requests are what the control plane really uses (measured over a day on a live tenant: 646m CPU at the 95th percentile, 1.9 GiB of memory at the median and 2.1 GiB at most), so the node reserves it and does not evict it first under memory pressure. |
| `vcluster.sync.fromHost.nodes.enabled` | `true` | pull real host node objects into the virtual cluster so the child scheduler sees real capacity (a full nested Krateo needs ~35–40 pods). |
| `vcluster.sync.fromHost.nodes.selector.all` | `true` | sync all host nodes. |

## Who sets what in a SelfserviceKrateo

The schema types every top-level key and every `childKrateo` / `tenantIsolation` key and
closes every object (`additionalProperties: false`), so an unknown key is pruned. Tenants
can edit their own SelfserviceKrateo, so the keys fall in three groups (`childKrateo.`
omitted below `childKrateo`):

| group | keys | in a CR |
|---|---|---|
| **platform-wide (top level)** | `vcluster`, `nameOverride`, `logShipper`, `etcdSnapshots` | **not in the composition schema**: they are the `ChildPlatformProfile`'s spec ([child-platform-profile](./child-platform-profile.md)). `vcluster` is free-form loft/vcluster values spread onto the child's Vcluster CR; `global` is injected by Helm and the Composition Dynamic Controller at install time, never written in the CR. |
| **platform-wide** | `releaseName`, `namespace`, `installer`, `openstack`, `authBasic`, `operators`, `exposure`, `nodes`, `coreProvider`, `snowplow`, `blueprintRollout`, `platformStatus`, `voiceUi`, `telemetryGateway`, `gatedActions`, `ssoFederation.chart` / `.identityChart` / `.keystoneImage` / `.openstack.adoptExisting` / `.openstack.caBundleRef`, `agents.registryPull.repo` / `.username`, `agents.kagentSettle.image`, `serviceDesk.platform` | **not in the composition schema**: the `ChildPlatformProfile`'s spec, at the same paths. Change them there, in the installer's `componentValues['child-platform-profile']`. |
| **per-deployment (top level)** | `tenantIsolation` | accepted, but **ignored on a platform**: there it is the `tenant-isolation` JSON merged over the chart defaults, never over the CR. |
| **per-deployment** | `ingress.domain` / `.gatewayClassName` / `.clusterIssuer`, `agents.llmGatewayUrl` / `.clientKey` / `.keySecretName` / `.parentBrokerNamespace` / `.plan`, `agents.registryPull.secretName` / `.secretNamespace` / `.secretKey` | accepted, but **ignored on a platform**: there each takes the `selfservice-platform` key (below), else the chart default. Only a standalone install (no platform ConfigMaps in `krateo-system`) takes them from the CR. |
| **tenant-choosable** | `features.*`, `vertexAI.enabled`, `agents.enabled`, `agents.kagentSettle.enabled`, `ssoFederation.enabled`, `ssoFederation.username`, `ssoFederation.adminGroup`, `ssoFederation.openstackProject`, `ssoFederation.openstack.*` | honoured (the platform may still force `agents.enabled` and `ssoFederation.enabled`, see below). |

## The child Krateo installer (`childKrateo.*`)

`templates/vcluster.yaml` folds these into `spec.experimental.deploy.vcluster.helm[]`
(the installer chart) and `.manifests` (the `krateo-system` namespace + admin Secret).
Every key in this section, the catalog blueprints, `exposure`, `nodes` and the prereq
operators is platform-wide: it is part of the `ChildPlatformProfile`, change it in the installer's
`componentValues['child-platform-profile']`.

| key | default | effect |
|---|---|---|
| `childKrateo.releaseName` | `installer` | helm release name of the child installer *inside* the virtual cluster. **Must NOT be `krateo`** — the installer umbrella pins its own composition-mode release name `krateo`, and a collision makes the takeover adopt/prune the bootstrap engine's RBAC and the release oscillates forever. |
| `childKrateo.namespace` | `krateo-system` | the child namespace the installer + admin Secret land in. |
| `childKrateo.installer.name` | `installer` | the installer chart name (vcluster init-helm addressing: name + OCI repo). |
| `childKrateo.installer.repo` | `oci://ghcr.io/krateo-platformops/charts` | the SAME installer lineage as the parent platform. |
| `childKrateo.installer.version` | see `child-platform-profile/values.yaml` | must match the parent platform's installer, and **must be ≥ 0.3.25** — the release where `.Values.components` began honouring `registerOnly`/`tier` for a pinned component (before it, only version was read and the catalog registration was silently ignored). |
| `childKrateo.installer.componentVersions` | `git-provider` and `git-provider-crd` `"0.19.0"` | platform-owned (a composition cannot set it): a map of name to exact version, for example `{some-part: "1.2.3"}`. Each entry is written into the customer installer's `components` and **wins over the version the installer itself pins**, so **take an entry out with the first `childKrateo.installer.version` that pins the same version or a newer one**; left in, it holds that part back. Use only names the customer installer pins: the chart cannot check this, and the installer refuses a name it does not know, which fails its upgrade. Parts that must move together are set together. Absent or empty: nothing is written and nothing changes. A change is read from the profile at each render, reaches every existing customer and restarts their control plane once |
| `childKrateo.installer.platforms` | absent | platform-owned: platforms with their own inner installer, a list of `{namespace, name, version, componentVersions}`. `name` is the platform's cluster name (`instanceName`, lower case). A part held below the version the installer pins gets the settings the installer writes for the newer one, so try a hold on a test platform first (`otel-collector-daemonset` must be 0.1.59 or later with an installer from 0.3.990 on; the chart refuses less). An entry replaces `version` and `componentVersions` **as a whole** for that one platform: a part held by the default and not named in the entry is not held there; `{}` holds nothing. Every other platform keeps the default. A list replaces the list before it, so always write all entries; write `[]` to take the last one out. The platform's `Vcluster` then carries the annotation `selfservice.krateo.io/installer-choice`. A render that would take the installer or a held part to an older version stops; to go back, the entry sets `allowDowngradeFrom` to exactly the version that runs. Before each change run `hack/check-own-installers.py` on the changed profile: it also finds an entry that belongs to no platform, a part the installer does not know, and a part that goes back because its hold was taken out. Before going back to a chart that does not know the list, empty it |
| `childKrateo.snowplow.requests.cpu` | `250m` | the CPU request of the child's snowplow (it measured 0.04 to 0.08 CPU in use against the installer's 500m default). Platform-wide: part of the `ChildPlatformProfile`. Memory (`1Gi`) and the limits (4 CPU, `8Gi`) are fixed in `templates/vcluster.yaml`. It changes the child's snowplow only. |
| `childKrateo.otlpEndpoint` | `http://otel-collector-daemonset-local.krateo-system.svc:4318` | where a tenant's own components send OTLP: the Service of the child's collector (nothing listens on the node's address in a child). Platform-wide: part of the `ChildPlatformProfile`. One value sets snowplow `env.OTEL_EXPORTER_OTLP_ENDPOINT`, authn `otel.endpoint`, krateo-sse-proxy `otel.endpoint` and, for the generated REST controllers, oasgen-provider `rdc.otel.nodeLocalEndpoint: false` with `rdc.env` `OTEL_EXPORTER_OTLP_ENDPOINT` and `OTEL_TRACING_ENABLED`. Empty sets none of them. krateo-clickstack is not set: its telemetry is HyperDX's own environment list, which a value here would replace whole. |
| `childKrateo.auditRecords` | `true` | the audit trail of a tenant's platform: one switch for every writer whose own switch is off in a child. snowplow `env.OTEL_LOGS_ENABLED: "true"` (chart default "false"), the generated REST controllers `oasgen-provider.rdc.env.OTEL_LOGS_ENABLED: "true"` (OTEL_ENABLED and OTEL_TRACING_ENABLED do not turn the audit trail on), and core-provider with the composition controllers `core-provider.otel.enabled: true`, `otel.auditLogs: true` and `otel.tracing: false` (explicit: the chart default is true, and tracing marks every composition's objects, one new Helm revision each). authn already follows its `OTEL_ENABLED`, which is on. Platform-wide: part of the `ChildPlatformProfile`. `false` TURNS THEM OFF, also for a customer that already has them on: it is written explicitly (`OTEL_LOGS_ENABLED: "false"` for snowplow and the REST controllers; `otel.enabled`, `otel.auditLogs` and `otel.tracing` all `false` for core-provider), because an omitted key keeps its value in the merge patch an existing customer's componentValues is. Note that `core-provider.otel.enabled` also brings the metrics of core-provider and the composition controllers (every 30 seconds) to the collector along with the audit records, and that the address prepared for `krateo-sse-proxy` (#318) is only prepared: sending from it stays off. Records are dropped without a message if the collector is unreachable: check the tenant's store, not a controller's log. |
| `childKrateo.coreProvider.cdcPool.<name>.{workers, requests.memory, limits.memory}` | `pages`: `16`, `832Mi`, `1344Mi` | sizes the child's CDC pools: a map keyed by pool name, and every entry renders `core-provider.cdc.pool.overrides.<name>` in the child installer values (sorted by name, one block per pool). `pages` is the one shipped and is required (the parent installer always puts its page definitions in that pool; without a sizing override the pool falls back to core-provider's default, sized for 10 idle members, and is undersized), for when the portal page definitions join it; add a second pool by adding a key (`cdcPool.observability.workers: 4` with its two memory values). A name is a DNS label of at most 54 characters (the profile's schema, a CEL rule in its CRD and the render all refuse another), all three values are required per pool, and an unknown field is refused by the chart's closed schema (the CRD prunes it). Pool membership is set by the child installer's pins, not here. Memory only: CPU keeps the chart default. Platform-wide: part of the `ChildPlatformProfile`. |

### Catalog blueprints (registerOnly)

Registered in the child catalog (`registerOnly: true` + `tier: catalog`) — the CRD is
served but no Composition is auto-emitted:

| key | default | effect |
|---|---|---|
| `childKrateo.openstack.kind` / `.version` / `.repo` / `.chart` | `Openstack` / `0.3.82` / `oci://ghcr.io/krateo-blueprints/charts` / `openstack` | the OpenStack catalog blueprint. The one OpenStack version of a child: it is the version registered in the child and is passed to child-sso-federation (>= 0.1.26) as `openstack.compositionVersion`, which derives the Openstack object's apiVersion from it, so the registered and instantiated versions cannot differ. The federation chart refuses a version below 0.3.74. |
| `childKrateo.openstack.controlPlaneNodeLabel.key` / `.value` | absent | the node label written into a new Openstack order in a customer platform that names none, or names the blueprint's default `openstack-control-plane=enabled` (a form can send it untouched), e.g. `kubernetes.io/os` / `linux` where nobody can label the nodes. An order that names another label keeps it. Applying an order's file again does not replace the platform's label with the blueprint's default; orders created before are not changed. Done by a MutatingAdmissionPolicy in the customer platform (Kubernetes 1.36 or later; the render refuses a lower pinned version). Absent: nothing is added. **Setting, changing or removing it restarts each existing customer control plane once**, so set it together with a change that restarts them anyway. After removing it, or changing its value, applying an older order file again can set the blueprint's default back. |
| `childKrateo.authBasic.kind` / `.version` / `.repo` / `.chart` | `KrateoAuthBasic` / `0.1.0` / `oci://ghcr.io/krateo-blueprints/charts` / `krateo-auth-basic` | installer 0.2.310+ ships no `krateo-auth-basic` CompositionDefinition, so it is registered here as a catalog component to serve the `KrateoAuthBasic` CRD. |

The `otel-collector-daemonset` component is also demoted to `registerOnly` in the
rendered installer values (its hostPorts are node-global and would never schedule on the
shared host nodes).

### Child profile

| key | default | effect |
|---|---|---|
| `childKrateo.features.portal` | `true` | keep the child portal on. |
| `childKrateo.features.coreAgents` | `false` | slim profile — the AI agent fleet does not fit a 4-CPU tenant quota. |
| `childKrateo.features.specialistAgents` | `false` | same. |
| `childKrateo.vertexAI.enabled` | `false` | no Vertex in the child. |
| `childKrateo.exposure.type` | `LoadBalancer` | how the child's browser-facing components are exposed when the child has no tenant edge (`ingress.domain` empty). `NodePort` or `LoadBalancer`; on a cloud host vcluster syncs the child Service to the host preserving `type=LoadBalancer`. |
| `childKrateo.exposure.edgeType` | `Gateway` | the installer exposure type used when the child has a tenant edge (`ingress.domain` set). `Gateway` keeps the child's authn, frontend, snowplow and sse-proxy Services `ClusterIP`, so the tenant edge is the only public entry (see [Edge-only exposure](#edge-only-exposure)). |

## Per-tenant ingress (`childKrateo.ingress.*`)

Rendered (`templates/ingress.yaml`) **only when `childKrateo.ingress.domain` is set**.

| key | default | effect |
|---|---|---|
| `childKrateo.ingress.domain` | `""` | external DNS domain for this child's hostnames (`<instanceName>.<domain>`). When set, the blueprint renders the Gateway/HTTPRoutes/Certificate and pins the frontend `config.json` backend URLs to these HTTPS hostnames. Empty = keep the installer's LB-IP auto-compute. |
| `childKrateo.ingress.gatewayClassName` | `agentgateway` | Gateway API GatewayClass for the browser edge (validated on GKE). |
| `childKrateo.ingress.clusterIssuer` | `""` | cert-manager ClusterIssuer for the per-tenant wildcard cert (ACME DNS-01). **Required when `domain` is set.** Use a STAGING issuer first. |

## SSO federation (`childKrateo.ssoFederation.*`)

Active **only when `enabled: true` AND `childKrateo.ingress.domain` is non-empty**. When
active, `templates/vcluster.yaml` folds the `child-sso-federation` chart (Keycloak IdP +
Keystone OIDC federation + Horizon WebSSO + basic-auth token-bridge) into the vcluster
init as an extra release `sso-federation`, preceded by its prereq operators, and merges
a per-tenant `AuthenticationConfiguration` (step-up MFA) onto the child apiserver. Every
host and the OIDC issuer derive from `<instanceName>.<ingress.domain>`, so there are no
new form fields. Empty domain → the whole SSO block is skipped (substrate-only child).

| key | default | effect |
|---|---|---|
| `childKrateo.ssoFederation.enabled` | `true` | enable federation (still gated on a non-empty `ingress.domain`). |
| `childKrateo.ssoFederation.chart.name` / `.repo` / `.version` | `child-sso-federation` / `oci://ghcr.io/krateo-blueprints/charts` / `0.5.2` | the published federation chart. From 0.5.0 on it requires `keycloakDatabase.imageName` (no default) for the database of its own Keycloak: the render passes the platform key `postgres-image` from that release on, and refuses to render without it; a release below 0.5.0 does not get it. 0.3.0 adds `identityProvider.mode: external` (OpenStack sign-in through the platform's own Keycloak, `childKrateo.openstackSso`: the render refuses an older chart for a tenant that uses it) and pins keystone KOG 0.5.0 and neutron KOG 0.4.1. 0.2.0 requires `openstack.osInterface` and `openstack.underlayMTU` with no default (from the platform keys `os-interface` and `underlay-mtu`); an older chart ignores `osInterface`, so the render refuses a chart below 0.2.0. 0.1.27 adds `openstack.caBundleRef`; 0.1.26 takes the OpenStack version from `childKrateo.openstack.version` (the render refuses an older chart); 0.1.25 declared the Keystone federation objects as keystone KOG resources: it needs keystone KOG 0.4.4 (the chart pins it) and oasgen-provider >= 1.17.0 running in the child (this chart does not install or pin it). |
| `childKrateo.ssoFederation.keystoneImage` | empty | the `mod_auth_openidc`-enabled Keystone image, baked onto the Openstack CR at creation so Keystone comes up already federated. Empty (the default): the image the pinned `child-sso-federation` chart names, one source. Set it only to replace that on purpose, and then with a digest (`name@sha256:...`): a value without one is refused. Existing tenants are unchanged: the image is set when the Openstack object is created and never patched. |
| `childKrateo.ssoFederation.username` | `""` | the tenant's login username (portal basic-auth user and step-up user). Empty → the `krateo.io/tenant-username` annotation on the composition's namespace, then `childAdmin.username`; none of them → the render fails. |
| `childKrateo.ssoFederation.adminGroup` | `""` | Keycloak group allowed to delete Compositions after a step-up. Empty → the parent SSO instance group, else `<instanceName>-admins`. |
| `childKrateo.ssoFederation.openstackProject` | `""` | Keystone project the tenant's federated users are provisioned into. Empty → `instanceName`. |
| `childKrateo.ssoFederation.openstack.adoptExisting` | `false` | migration only: label an Openstack object an older federation job created (no `krateo.io/created-by`) as the federation chart's own, spec unchanged. Operator-only: it is a `ChildPlatformProfile` key, not in the composition schema, so a tenant cannot set it. Set it in the profile for the upgrade that moves existing federated children, then remove it; an object with another creator's label is never adopted. Passed only when `true` (child-sso-federation >= 0.1.26). |
| `childKrateo.ssoFederation.openstack.auditNotifications` | `false` | platform-owned (a tenant cannot set it): Keystone writes its audit records (sign-in with outcome, role grants) to its log; passed to the federation release's `openstack.auditNotifications.enabled`, in both identity provider modes, only when `true`, and refused while `ssoFederation.chart.version` is below 0.4.0. The records carry the browser's address (personal data): decide who may read and keep Keystone's log first. **The Openstack object is created once and never re-patched, so `true` applies to children created from now on; a child that already exists is not changed.** The key can be set in the ChildPlatformProfile. To set it through the platform installer you need an installer version whose values schema declares this key; earlier versions refuse it. Both registries the child pulls from must be reachable: ghcr.io (the federation chart, the Keystone image) and Docker Hub (the bootstrap Jobs' `alpine/k8s`, anonymous pulls). |
| `childKrateo.ssoFederation.openstack.caBundleRef` | `{}` | a private CA for the identity provider, by name only: `{kind: ConfigMap\|Secret (default ConfigMap), name, key}` of a ConfigMap or Secret in the Openstack object's namespace in the child holding the CA certificate (PEM). Operator-only (a `ChildPlatformProfile` key). Passed to child-sso-federation's `openstack.caBundleRef` only when set, which sets keystone `oidc.caBundleRef` and, with back-channel logout on, Horizon `backchannel_logout.ca_bundle_ref`; name and key are both required, and a federation chart below 0.1.27 is refused. The bundle must exist in the child; it is never read or copied. |
| `childKrateo.ssoFederation.openstack.tenantServiceUser.enabled` | `false` | a Keystone service user with only `member` on the tenant project; its password is minted in the child; Secret `tenant-openstack-clouds`. Passed to the federation release only when `true`. |
| `childKrateo.ssoFederation.openstack.platformNeutron.enabled` | `false` | a platform neutron instance in the child, and a read-only Role on `neutronnetworks` for `readerGroups`. Passed only when `true`. |
| `childKrateo.ssoFederation.openstack.platformNeutron.networksNamespace` | `""` | namespace in the child that holds the platform networks, where `readerGroups` get read access. Empty → the federation chart's own default. Must be a valid namespace name. |
| `childKrateo.ssoFederation.openstack.platformNeutron.readerGroups` | `[]` | groups that may read the platform networks. Empty → the tenant's own group, the one the step-up gate uses (the parent SSO instance group, else `adminGroup`, else `<instanceName>-admins`). A list of non-empty strings, else the render fails. |
| `childKrateo.ssoFederation.keystone.backchannelLogout.enabled` | `false` | OIDC Back-Channel Logout: signing out of the platform ends the user's Horizon and Keystone sessions (Keycloak `keystone` client back-channel URL to Horizon, Horizon's `backchannel_logout` receiver). Passed to the federation release only when `true`. Enabling it changes the identity of every existing federated Keystone user: a new shadow user is created at their next login. A non-boolean fails the render. |

### Prereq operators (`childKrateo.operators.*`)

Installed into the child (`krateo-system`) as ordered `vcluster.helm[]` entries **before**
the child Krateo installer and `child-sso-federation`. Rendered only when SSO federation
is active.

| key | default | effect |
|---|---|---|
| `childKrateo.operators.cnpg.name` / `.repo` / `.version` | `cloudnative-pg` / `https://cloudnative-pg.github.io/charts` / `0.24.0` | CloudNativePG — provisions the Keycloak Postgres. |
| `childKrateo.operators.eso.name` / `.repo` / `.version` | `external-secrets` / `oci://ghcr.io/external-secrets/charts` / `2.15.0` | External Secrets Operator — mints/reads the Keycloak admin + authn client secrets and rotates the service desk's Zendesk token. Must equal the child installer's `external-secrets` pin (CI checks it): both install the release `external-secrets` in `krateo-system`. |
| `childKrateo.operators.keycloak.name` / `.repo` / `.version` | `keycloak-operator` / `oci://ghcr.io/krateo-blueprints/charts` / `26.6.3` | a thin krateo OCI wrapper around the upstream Keycloak Operator (upstream ships no official Helm chart, and its CRDs are too large to inline into the Vcluster CR). |
| `childKrateo.operators.keycloak.watchNamespaces` | `krateo-system` | the operator's `WATCH_NAMESPACES`. |

## Platform settings (`selfservice-platform` ConfigMap)

Some settings belong to the platform, not to a tenant: the domain, the certificate issuer, the LLM broker, the agent registry credential and the network isolation ranges. A platform admin puts them in a ConfigMap `selfservice-platform` in `childKrateo.agents.parentBrokerNamespace` (default `krateo-system`) on the parent. Tenants can edit their own SelfserviceKrateo, so **on a platform the per-deployment fields never come from the CR**: each takes its key from this ConfigMap, else the chart default (empty domain, issuer and broker URL; GatewayClass `agentgateway`; key Secret `llm-gateway-key`; a generated client key; plan from the [trial lifecycle](trial-lifecycle.md) sources). A platform is recognised by `selfservice-platform` or `tenant-onboarding` in `krateo-system`. Without either (a standalone install) the CR is the whole configuration, a key present in a `selfservice-platform` in its broker namespace still winning.

**Setting a key through the installer.** On a new installation the installer's Helm values under `selfservicePlatform` arrive in this ConfigMap. On one that already exists, they can be ignored without an error, depending on the installer's
version. There, write the key on the Installer object, at the version it is served at:
`kubectl patch installers.<version>.composition.krateo.io installer -n krateo-system --type merge -p '{"spec":{"selfservicePlatform":{"<key>":"<value>"}}}'`. Write only keys the running installer version declares; update the
installer first. Before going back to an older installer version, take the keys it doesn't know out of the object altogether (an empty value isn't enough). In every case, read the ConfigMap afterwards: a key that isn't there has no effect.

| Key | Sets |
|---|---|
| `ingress-domain`, `cluster-issuer`, `gateway-class` | `childKrateo.ingress.domain`, `.clusterIssuer`, `.gatewayClassName` |
| `reserved-host-names` | optional; comma separated instance names that are refused to a new instance, because their host name is taken by the platform. A value replaces the default, which is `authn,snowplow,sse,krateo-sse-proxy,frontend,portal,grafana,keycloak,keycloak-service,identity-lifecycle-intake,krateo-agent-gateway,llm,www,mail,api`. An instance that already serves its host name is not affected. Whoever gives a platform component another host name adds it to this key, together with the default names, because the key replaces the default |
| `llm-gateway-url` | `childKrateo.agents.llmGatewayUrl` |
| `llm-cost-sources` | the cost sources the budget alerts select: a JSON list of `{"serviceName": ..., "scopeName": ...}` (ClickHouse `otel_logs` `ServiceName` and `ScopeName`), e.g. `[{"serviceName":"krateo-gateway","scopeName":"agentgateway.access"},{"serviceName":"krateo-llm-relay","scopeName":"krateo.llm.relay"}]`. Default `[{krateo-gateway, agentgateway.access}]`. `serviceName` must match `^[a-z0-9-]{1,63}$`, `scopeName` 1 to 128 characters of `a-z`, `0-9`, `.`, `_` and `-`, starting and ending with a letter or digit; each source may carry `kind`, `request` (the default) or `interval` (see below); the list must be valid JSON and may not repeat a pair. An emitter must write `cost_usd` and `cost_status` with the broker's semantics (`cost_status = 'priced'` iff `cost_usd` is the priced cost; absent `cost_usd` otherwise). |
| `llm-gateway-service-names` | DEPRECATED, use `llm-cost-sources`. The gateway service names the budget alerts select, comma-separated; each maps to `{name, agentgateway.access}` and renders the same filter as before. Setting it together with `llm-cost-sources` fails the render. |
| `llm-key-refresh-interval` | how often External Secrets makes a new tenant LLM client key (`refreshInterval` of the per-tenant ExternalSecret), e.g. `720h`; `0` rotates only on demand. At least one minute otherwise. Default `720h`. A change rotates every tenant once (External Secrets treats the changed spec as a refresh). See [llm-key-rotation](llm-key-rotation.md). |
| `llm-key-grace-window` | how long a replaced client key is still accepted after the child holds the new one, e.g. `24h`; `0` retires it at the next reconcile. Default `24h`. |
| `agents-enabled` | `childKrateo.agents.enabled` (`"true"` / `"false"`) |
| `agents-tenants` | optional; a comma-separated list of `<owner>.<instance>` (the owner is the tenant namespace without `tenant-`; the same two parts parent SSO joins with a dot into its group and client names), whitespace around an entry is trimmed; each entry is two DNS labels (`a-z`, `0-9`, `-`, starting and ending with a letter or digit) joined by one dot, the owner of at most 56 characters and the instance of at most 40, and an empty entry or a stray comma is refused (a blank value is the empty list: nobody). Key absent: `agents-enabled` decides for every tenant, exactly as before. Key present but empty or blank: nobody has the assistant (an empty list is not "no restriction"; to lift the restriction remove the key). Set: a tenant has the assistant only if `agents-enabled` is not `"false"` AND it is on the list; a tenant that is not listed has it off whatever its own custom resource says, and with it everything that follows: the LLM client key, the budget alert, the fleet and gateway features, `specialistAgents`, the agent route and host, the voice UI. An entry that matches no tenant is ignored (each tenant renders on its own and cannot know the others). A typo is visible on the tenant it was meant for: the tenant's portal route carries `krateo.io/assistant` (`On` or `Off`) and, when off, `krateo.io/assistant-reason` (`switched off for the platform (agents-enabled)`, `this tenant isn't on the platform's list (agents-tenants)` or `switched off in the tenant's own settings`), which the installer projects into the composition's status as `assistant` and `assistantReason` (docs/child-composition-status.md). The text names no tenant. A malformed entry fails the render and names the key and the entry (an empty one shows as `""`). Platform-owned. Changing the list takes effect at each tenant's next reconcile: a tenant added gets the assistant, a tenant removed loses it. While a tenant is off, its LLM client Secret is removed (and a new key is issued when it is added again) unless the chart renders that Secret with the assistant off; the gateway's hash Secrets always go, so the old key is refused at once. |
| `openstack-sso-tenants` | optional; the tenants that may sign in to OpenStack through the platform's own Keycloak (`childKrateo.openstackSso.enabled`), a comma-separated list of `<owner>.<instance>`, parsed exactly as `agents-tenants` is. Unset or empty: no tenant. A tenant that enables the feature without being listed fails the render; an entry that matches no tenant is not an error. Needs `parent-sso-enabled`. |
| `openstack-console-requires-acr` | optional; the level of the step-up ladder (for example `gold`) that the OpenStack console asks for at every sign-in, for each tenant that signs in to OpenStack through the platform's own Keycloak (`openstack-sso-tenants`). Letters, digits, dot, underscore, dash, at most 64. One value drives the Keycloak client's minimum level, its flow binding and the federation release's `openstack.consoleRequiresAcr`. Switch it off by setting it empty; do not remove the key. Needs `parent-sso-step-up` true and `parent-sso-step-up-flow-alias`; refused with an OpenStack blueprint older than 0.3.83 or a child-sso-federation release older than 0.5.3. A level needs the sign-in flow with levels (`krateo-portal-stepup-levels`). Platform-owned. The order of switching, the ladder and the limits are in [docs/openstack-sso.md](openstack-sso.md#the-console-asks-for-a-second-factor-platform-key-openstack-console-requires-acr). It reaches a child created from now on; an existing child follows through `reconcileConsole`, which is passed whenever this key exists (also empty). An approved version of the OpenStack blueprint can set a level too ([docs/openstack-sso.md](openstack-sso.md#a-level-from-an-approved-blueprint-version)); a level in this key always wins. |
| `console-reports-namespace` | optional; the namespace of the console reports, one small ConfigMap per customer with OpenStack sign-in ([docs/gate-writer.md](gate-writer.md#the-consoles-what-the-report-shows-and-what-it-does-not)). Default `krateo-system`. A namespace of the platform; a name that starts with `tenant-` is refused. **The namespace must exist before the key is set**, or the next update of such a customer stops with a sentence that says so: the `gate-writer` chart creates it with `consoleReports.create`. [On an installed platform](#platform-settings-selfservice-platform-configmap) the key goes on the Installer object. Set the check's `check.consoleNamespace` to it afterwards, once every customer has been rendered again. |
| `child-session-lifetime` | optional; how long a sign-in in a customer's platform lasts before the person signs in again, `10m` to `24h` as whole minutes or hours (`1h`, `90m`). It sets the certificate and the session token together. Unset, the platform's identity service keeps its own default. As with every key here, an empty value counts as unset. Setting or changing it restarts the customer's control plane and then the identity service, once. Sign-ins already made keep their lifetime until they expire. **To go back, set `24h`; removing the key leaves the last value** on a customer that already has it. It applies to all customers' platforms at once, and each existing one restarts its control plane once: plan it together with a step that restarts the control plane anyway. A value the chart refuses stops the next change of **every** customer's platform until it is corrected; the platforms go on running meanwhile. Set it only when every customer's platform runs frontend `1.8.241` or newer: an older portal loses an open form when a sign-in expires. |
| `llm-external-models-tenants` / `llm-external-speech-tenants` | optional; the customers whose LLM client key may use outside models, and outside speech, as a comma-separated list of `<owner>.<instance>` (parsed exactly as `agents-tenants`). An entry can be bound to one namespace by its UID: `<owner>.<instance>/<namespace uid>` lists the customer only while the namespace of its release has that UID; this form is recommended. An entry with a UID never lists a customer whose namespace UID cannot be read, and a malformed entry refuses the render, naming the key and the entry's position (never its text). A customer that is not listed, or a key that is absent, is not allowed. The permission is written as `externalModels` / `externalSpeech` = `allowed` into the key's metadata (the hash Secret on the main platform) and into the customer's permissions ConfigMap from one helper, so the two always agree; it is never a field of the customer's own object. |
| `llm-permissions-namespace` | optional; the namespace that holds one ConfigMap `<tenant namespace>-<instance>-llm-permissions` per customer (label `krateo.io/llm-permissions: "true"`, data `tenantUid`, `owner`, `externalModels`, `externalSpeech`; the same values as the key's metadata). The namespace itself is created by the gateway's chart. The ConfigMap needs the namespace: while the cluster answers and the namespace does not exist yet, the ConfigMap is left out (the key's metadata carries the same permissions all the same) and it appears on the first render after the namespace exists, one resync later; the release does not stop. Absent key: no ConfigMap is rendered. `tenantUid` is the UID of the customer's namespace and is written into the key's metadata too. |
| `sso-federation` | `childKrateo.ssoFederation.enabled` (`"true"` / `"false"`) |
| `os-interface` | required while `sso-federation` is `"true"`, no default: the OpenStack catalog interface every OpenStack operator auth bridge of a child uses (`public`, `internal` or `admin`), passed to `child-sso-federation` as `openstack.osInterface`. `internal` is right only where the OpenStack internal endpoints are reachable from the child. Platform-owned (tenants cannot set it); a missing or other value fails the render naming this ConfigMap and the key. A standalone install reads it from the ConfigMap `selfservice-platform` in its broker namespace. **Before you upgrade**, set `os-interface: internal` to keep the behaviour of earlier versions. |
| `underlay-mtu` | required while `sso-federation` is `"true"`, no default: the tunnel NIC MTU of the nodes the child's OpenStack runs on, an integer from 1280 to 9216 written as a string (for example `"1460"` or `"1500"`), passed to `child-sso-federation` as `openstack.underlayMTU`. Platform-owned; a missing or invalid value fails the render naming this ConfigMap and the key. A standalone install reads it from the ConfigMap `selfservice-platform` in its broker namespace. **Before you upgrade**, set `underlay-mtu: "1460"` to keep the behaviour of earlier versions. |
| `postgres-image` | required while `sso-federation` is `"true"`, the child has its own Keycloak and the pinned federation chart is 0.5.0 or later; no default: the PostgreSQL image of the Keycloak database, `name:tag@sha256:<64 hex digits>` (a digest is required). One value for the CloudNativePG clusters the platform's services create. Passed to `child-sso-federation` as `keycloakDatabase.imageName`; a missing or malformed value fails the render naming this ConfigMap and the key. A platform that already runs the database must set the image it runs now, or a newer patch of the same major version, never another major version or OS variant (the end of the tag: `bookworm`, `trixie`): the render cannot prove that, so the handover Job (`files/keycloak-handover.sh`) compares it with the running cluster and stops with exit 1 when the image is older, of another major version, or built on another OS variant. A standalone install reads it from the ConfigMap `selfservice-platform` in its broker namespace. |
| `groups-full-path` | optional; `"true"` or `"false"` (the default). `"true"` makes the token's groups claim carry full group paths (`/admins`) instead of bare names: it sets `full.path` on the groups mapper of every child's parent-SSO client and is passed to `child-sso-federation` as `groupsFullPath`. Must equal the parent realm's `groupsFullPath`. Platform-owned (tenants cannot set it); any other value fails the render. The Keycloak group keeps its bare name `child:<owner>.<instance>:member`, but every consumer of the claim (child-parent-sso `allowedGroups` and `adminGroups`, the step-up admin group, the service desk requesters, the status page readers, the agent gateway tool writers, the platformNeutron readers) takes the form the token carries, `/child:<owner>.<instance>:member`; the group membership keeps the bare name. Unset or `"false"`, nothing changes. |
| `admin-groups` | optional; comma-separated list of the groups the child portal treats as its administrators, exactly as the child's tokens carry them. Default `admins`. While a platform moves between bare and full-path groups, list both (`admins,/admins`): every default below then carries both. They are the service desk's default requester groups (`childKrateo.serviceDesk.requesterGroups` left blank) and the platform status page's default reader groups, which were the fixed string `admins`. Platform-owned; an empty entry or a line break fails the render. No object is named from them. |
| `groups-dual-form` | optional; `"true"` or `"false"` (the default). The window in which a platform moves between bare and full-path groups: `"true"` makes the child's step-up admin group, a membership check, pass to `child-sso-federation` as `mfa.adminGroups` in both forms (`<group>` and `/<group>`) beside the single `mfa.adminGroup`. Every consumer of the parent-SSO group listed under `groups-full-path` then accepts both forms (the bare and the `/` form); the step-up admin group passes as `mfa.adminGroups`, which needs a `child-sso-federation` that reads it. It changes nothing a source emits. Platform-owned; any other value fails the render. |
| `child-tenancy-tenants` | optional; comma-separated `<owner>.<instance>` of the customer platforms that hold SEVERAL tenants. Absent or not listed: nothing changes. Listed: a second Keycloak group `child:<owner>.<instance>:tenant` exists and is admitted by the child's sign-in but is NOT an administrators' group; the child installer gets `features.tenantOnboarding` and `tenant-onboarding.tenantGroups` = that group, so everyone in it gets a namespace `tenant-<username>` with Role, RoleBinding, LimitRange and ResourceQuota inside the child and no right outside it. **Read this before switching it on: every member of `child:<owner>.<instance>:member` is an ADMINISTRATOR of the customer's whole platform; ordinary people belong in `child:<owner>.<instance>:tenant`.** The member group stays the administrators' group, so the owner is never locked out by switching it on. Who is in which group is the identity provider's; the key adds no group management. Taking a platform out of the key ends new sign-ins of its tenants; a session that is already open runs until it expires (`child-session-lifetime`). |
| `child-tenancy-compositions` | optional; comma-separated plurals of the `composition.krateo.io` group that ordinary tenants (`child:<owner>.<instance>:tenant`) may create, update, patch and delete in their own namespace of a customer platform listed in `child-tenancy-tenants`. Never `*`, and no kind that only the platform's administrators order (`chart/files/never-offered.yaml`, the list of the `tenant` chart); the render refuses both. Empty (the default) = they create nothing. Every blueprint added here is checked for rights beyond the namespace before it is listed. |
| `child-tenancy-ended` | optional; comma-separated `<owner>.<instance>/<uid>`. Taking a platform out of `child-tenancy-tenants` ends its tenants' group, so nobody new signs in as a tenant; onboarding and the network rules between its tenants stay (`docs/tenant-network-isolation.md`). This key ends them: `<uid>` is the uid of the platform's NetworkPolicy `<instance>-tenant-isolation-tenants`, and `status.tenantSeparation.endEntry` holds the whole entry. The uid is new each time that rule is made, so an entry ends one separation only and may stay in the list. An entry that can't be used ends nothing and stops nothing; `status.tenantSeparation.message` names it. While `child-tenancy-tenants` names the platform, an entry has no effect. Empty and absent are the same. **Before going back to a version before 0.2.180**, end the separation with this key and wait until `status.tenantSeparation.state` is `off`: an earlier version doesn't keep the rules. |
| `child-tenancy-own-namespaces` | optional; comma-separated `<owner>.<instance>/<namespace>`. With tenants, every namespace of a platform in `child-tenancy-tenants` that isn't the platform's own counts as a tenant. The ones named here don't: they keep the traffic of a platform without tenants, and nothing opens between them and a tenant. By exact name; a name that starts with `tenant-` or `team-` is not used, nor is an entry that can't be read: `status.tenantSeparation.message` says so. Empty and absent are the same: none. |
| `registry-pull-secret` | `childKrateo.agents.registryPull.secretName` |
| `registry-pull-secret-key` | `childKrateo.agents.registryPull.secretKey`: the data key in that Secret (default `token`) |
| `git-provider-token-store` | the ClusterSecretStore (created by the `git-provider-token` chart) through which the tenant's host namespace reads the GitHub token. Set together with `git-provider-token-secret`: one without the other refuses the render. See [GitHub token for the child's github-provider-kog](#github-token-for-the-childs-github-provider-kog). |
| `git-provider-token-secret` | the Secret, in the `git-provider-token` chart's namespace, that holds the minted token under key `token` (the chart's `tokenSecretName`). |
| `git-provider-token-tenants` | optional; the customers the platform's Git login is handed to, a comma-separated list of `<owner>.<instance>`, parsed exactly as `agents-tenants` is. Absent or empty: nobody. An entry that matches no customer is ignored; a malformed one refuses the render, naming the key only. Adding or removing a name changes no control plane setting. |
| `git-provider-server-host` | optional, default `github.com`: the Git server(s) the delivered token is for, written as the annotation `git.krateo.io/server-host` on the host copy of the token (and so on `git-provider-credentials` inside the platform). Exact host names, several separated by commas with no spaces, lower case, a port only when it is not the default, no wildcard; anything else refuses the render with a fixed text that does not repeat the value. Platform-owned (tenants cannot set it). Must equal `serverHost` of the `git-provider-token` chart: that chart refuses to render when the two differ. |
| `git-provider-token-after-disconnect` | optional; the customers who get the platform's token again after their own Git connection was removed; they must be in `git-provider-token-tenants` too. It is a comma-separated list of `<owner>.<instance>`, parsed exactly as `agents-tenants` is. Absent or empty: nobody. An entry that matches no customer is ignored; a malformed one refuses the render, naming the key only. It has no effect on a customer who has a connection or never had one. See [The credential follows the customer's connection](#the-credential-follows-the-customers-connection). |
| `tenant-isolation` | a JSON object merged over the chart's `tenantIsolation` defaults; the CR's `tenantIsolation` is ignored on a platform (e.g. `enabled`, `podCIDRs`, `serviceCIDRs`, `nodeCIDRs`, `apiServerCIDRs`, `dnsCIDRs`) |
| `tenant-isolation` key `internetEgressTCPPorts` | TCP ports tenant pods may use towards the internet. Default `[443]`: HTTPS only, plus the separate rules for DNS, the parent gateway and the API server. `[]` allows every port. Image pulls go through the node and aren't affected. |
| `tenant-isolation` key `apiServerEgress`, `apiServerPorts` | How the host API server rule names the API server, an explicit choice. `apiServerEgress: address` (default): `apiServerCIDRs` on `apiServerPorts` (443 when empty); an empty `apiServerCIDRs` renders no rule, so a list lost by mistake never opens anything. `apiServerEgress: port`: `apiServerPorts` alone, with no destination, for a network where the API server address is on every node, such as a Cilium cluster (a NetworkPolicy `ipBlock` never selects a node, so a rule naming the address blocks the API server). In port mode `apiServerPorts` must be set (an empty list is refused), must be the API server's own port, must not list 443 (a port without an address would open every HTTPS destination, the internet included), and `apiServerCIDRs` must be empty: both at once is refused. The rule is its own NetworkPolicy, `<instance>-api-server-egress`, selecting only pods without the label `vcluster.loft.sh/managed-by`, so only the platform's own pods (the vcluster control plane, the etcd snapshot job) reach the host API server. The syncer writes that label on every pod it creates and renames a tenant's own label of that name, so no tenant workload matches, whatever other labels it carries. `apiServerEgress: cilium`: a CiliumNetworkPolicy (`cilium.io/v2`) selects the API server by entity (`toEntities: kube-apiserver`) on `apiServerPorts`, in place of the NetworkPolicy API rule, for the same platform pods and nothing else: unlike `port` it does not open the port to every destination. `apiServerPorts` is required and is the API server's OWN port, the one in the EndpointSlice of the `kubernetes` Service (Cilium decides after the Service address is translated, so 443 alone blocks the API server and is refused); `apiServerCIDRs` must be empty; a cluster that does not serve `CiliumNetworkPolicy` is refused at render. |
| `tenant-isolation`, visitors with a tenant edge | With `childKrateo.ingress.domain` set (a tenant edge) and full isolation, the every-pod policy has no `ipBlock` ingress rule. `<instance>-edge-ingress` admits TCP 443 (the edge Gateway's listener port, one value in the chart) with no source, only to the edge Gateway's proxy pods: `gateway.networking.k8s.io/gateway-name` of the tenant's edge and `vcluster.loft.sh/managed-by` absent, so a tenant pod that copies the gateway label still carries the marker and is not selected. Reason: an `ipBlock` never selects a node, and load balancer traffic can arrive with a node's address on Cilium. Without an edge the `ipBlock` ingress rule stays as it was, and it does not admit load balancer traffic that arrives with a node's address on Cilium. Consequence: with an edge, a `type: LoadBalancer` Service that a tenant creates in its child is not reachable by visitors; the edge Gateway is the only public entry. |
| `tenant-isolation` key `nodeResolverCIDRs` | The resolver the cluster's nodes use, allowed on port 53 only. A child's CoreDNS forwards there, not to kube-dns, so it's **required** with any port limit and the render fails without it. GKE: `169.254.169.254/32`. Set it before bumping to a version that requires it: a render failure stops reconciling every tenant on the platform. |
| `etcd-snapshot-class` | a VolumeSnapshotClass with `deletionPolicy: Delete`: turns on snapshots, about every 6 hours, of every etcd child's disk ([etcd-backup](./etcd-backup.md)). A class that keeps its snapshots, or doesn't exist, refuses the render. |
| `pod-security-standard` | raises the child's pod-security floor to `restricted`; any other value leaves it at the default `baseline` (see below). Never lowers it. |
| `edge-hsts-max-age` | the `Strict-Transport-Security` lifetime, in whole seconds, that every tenant edge Gateway sends on HTTPS responses (portal, sign-in, API and component hostnames), as the object `<tenant>-prerouting`. Absent or empty: `86400` (one day). `0`: the header and the object are not rendered. At most `31536000` (a year). No `includeSubDomains`, no `preload`. Raise it only once an alert on the certificate's expiry is in place: a browser that holds the policy offers no way past an expired certificate. The Gateway applies one early-phase (PreRouting) transformation, so anything else that must run in that phase on a tenant edge belongs in that object. At `0` the edge adds nothing and passes on whatever a backend sends, so a backend's own header (Keycloak's, for example) reaches the browser as the backend sent it. The object is an `AgentgatewayPolicy`: on a cluster that does not serve that kind (another gateway class) nothing is rendered for an absent, empty or `0` key, and a key above `0` stops the render, because the header then has to be set at the gateway itself. |

### Registry pull credential: never in a spec

The private-registry token is read from the platform Secret named by `registry-pull-secret` at render time and rendered only as the host Secret `<clusterName>-registry-pull` in the tenant's host namespace, where a tenant has no Secret verbs. The Vcluster composition's spec sets `sync.fromHost.secrets.mappings.byName` to sync that one Secret into the child as `krateo-system/agentiko-registry-credential`, and the child installer's `registryAuth` `passwordRef` names it. No composition spec or chart value carries the token. The Secret is readable by the tenant's admin inside the child (it is their cluster), so use a dedicated read-only token and rotate it independently. Upgrading an existing child removes the old `agentiko-registry-pull` init-manifest Secret from the child; rotate the token it held.

### GitHub token for the child's github-provider-kog

A child's `github-provider-kog-config` (the child installer releases it into the child's `krateo-system`) reads its credential from the Secret `git-provider-credentials`, key `token`. With both keys `git-provider-token-store` and `git-provider-token-secret` set, the platform delivers a short-lived token there for the customers named in `git-provider-token-tenants`, who then supply nothing. The platform's Git login is only handed to the customers named in the platform settings; everyone else has their own Git connection (below) or supplies `git-provider-credentials` inside their own platform.

1. The `git-provider-token` platform chart (installed once on the parent, see its README) mints a one-hour GitHub App installation token with External Secrets Operator, every 50 minutes, and serves **only that token** through a ClusterSecretStore that only namespaces labelled `krateo.io/tenant=true` can use. The App's private key stays in the chart's own namespace.
2. This chart renders, in the tenant's host namespace, an ExternalSecret `<clusterName>-git-provider` (`refreshInterval: 5m`: together with the parent's 50m it stays under the token's 60-minute life) reading that Secret through the store. A tenant has no Secret verbs there.
3. The Vcluster composition's `sync.fromHost.secrets.mappings.byName` gains `/<clusterName>-git-provider` -> `<childKrateo.namespace>/git-provider-credentials` beside the registry-pull mapping. The token itself is never in a composition spec or a chart value; the child's admin can read it inside their own cluster, and it expires within the hour.

The token's Secret names the server it is for. The `git-provider-token` chart writes `serverHost` (default `github.com`) as the annotation `git.krateo.io/server-host` on the Secret it mints, and this chart writes the platform key `git-provider-server-host` (same default) as the same annotation on the host copy; vcluster syncs the Secret into the child with its annotations, so `git-provider-credentials` inside the platform carries it. The ExternalSecret's target template also repeats the labels the copy carried before (a template replaces what External Secrets copies from the ExternalSecret itself), and its data stays exactly `token`. The two values cannot differ unnoticed: `git-provider-token` reads the platform key from `krateo-system/selfservice-platform` when that ConfigMap exists and stops rendering, with a fixed text, when it differs from `serverHost`. An existing platform gets the annotation at the next pass of its composition; the annotation is on the Secret, not in the Vcluster spec, so the platform's control plane does not restart. Whoever creates `git-provider-credentials` by hand inside their platform (the platform keys unset) adds the annotation themselves, with the same host rules.

Unset, and without a connection, nothing renders and the output is byte-identical to before; a tenant then supplies `git-provider-credentials` inside the child as before. A ClusterGenerator is deliberately not used: ESO resolves a generator's private key Secret in the namespace of the ExternalSecret that references it and a ClusterGenerator has no namespace restriction, so it could not serve tenants without copying the long-lived key into each of their namespaces.

#### The credential follows the customer's connection

A customer can have their own Git connection (the `git-connection` chart, one release per customer in `krateo-system`). There is one Git source per customer at any time, always delivered under the same name:

| The customer | Source of `git-provider-credentials` |
|---|---|
| has a connection with a token, whatever its state | the connection |
| has a proven connection that still waits for its token | the connection; nothing new arrives until its token does |
| has a connection that isn't proven yet, and never had another | the platform's token, when the two keys are set and the customer is named in `git-provider-token-tenants` |
| never had a connection | the same |
| had a connection that was removed | none, unless named in both `git-provider-token-tenants` and `git-provider-token-after-disconnect` |

Name every customer who has the login in `git-provider-token-tenants` before their platform goes to 0.2.177 or later; `hack/check-git-login.py` lists those who are missing. A name added later is enough to bring the login back. The customer's `status.gitLogin` shows the outcome.

An excepted customer, one who gets the platform's token again after a disconnect, must be in both lists: `git-provider-token-tenants` and `git-provider-token-after-disconnect`.

- **Connected.** The ExternalSecret reads the store `git-connection-<namespace>` and the Secret `git-connection-<namespace>-token`. The connection's ConfigMap must name exactly these two (or neither, before the first token), or the render is refused with a fixed text. The annotation `git.krateo.io/server-host` comes from key `serverHost` of the ConfigMap `git-connection-platform`.
- **States.** `Lost`, `Unverified` and every other state keep the copies. Only removing the connection removes them.
- **Removed.** At the next pass of the customer's composition the ExternalSecret is no longer rendered; its Secret goes with it, and vcluster removes the copy inside the customer's platform. A customer counts as disconnected only once both copies are gone; that can take a minute or more.
- **Disconnecting.** The connection stays as long as a repository object of the customer uses it, on the main platform or inside the customer's platforms. The state names up to five of them, and separately those already being deleted. The check repeats by itself. For each object there are two ways:
  - Delete it. The repository on GitHub is deleted with it.
  - Set the annotation `krateo.io/deletion-policy: orphan` on it. The object no longer holds up the disconnect. If it is deleted later, the repository stays on GitHub with everything in it, and whoever no longer wants it has to delete it there.

  The annotation also helps an object that can't finish its deletion because GitHub no longer answers for it, for example after access was withdrawn: the object then goes, and the repository stays on GitHub. Inside their own platform the customer's administrators can set it; on the main platform only an administrator of that platform can.
- **How a removed connection is recognised.** `git-connection` writes the ConfigMap `git-connection-record-<namespace>-<first 8 characters of the namespace's UID>` before the first token and keeps it when the connection is removed. Don't delete it: without it the customer counts as one who never had a connection.
- **The mapping into the customer's platform** is rendered when the platform keys are set, when `git-connection-platform` exists, or when the customer has or had a connection. Connecting and disconnecting therefore change no control plane setting. On a platform without the two keys, creating `git-connection-platform` adds the mapping to every customer platform and restarts each control plane once.

What a read (`lookup`) can tell apart, and what the chart does with it:

| Case | Helm's answer | The chart |
|---|---|---|
| the read is refused (403), or another API error | the render stops | nothing changes |
| the object is missing | nothing | counts only when the same list also holds the platform's own ConfigMap; otherwise the render stops |
| `helm template` without a cluster | nothing, for every object | no platform, so no Git source is rendered |
| there is a record, but the namespace can't be read | nothing | the render stops |

With the ConfigMap in place, a tenant request needs only `instanceName` and `childAdmin`, and with parent SSO on only `instanceName`.

## Tenant Role on the parent (`tenant-onboarding`: `tenantRole.*`)

| Value | Default | Meaning |
|---|---|---|
| `tenantRole.compositionResources` | `[selfservicekrateoes]` | the `composition.krateo.io` kinds (resource plurals) a tenant may create, update, patch and delete in its own namespace on the parent. Platform-owned; tenants read every composition kind but write only these. Non-empty, unique, DNS-1123 names, never `*`. **A new tenant-launchable kind is opt-in:** add it only after confirming that every resource its composition creates stays inside the tenant's namespace and counts against the tenant's quota and limits. See [tenant onboarding](tenant-onboarding.md#which-composition-kinds-a-tenant-may-launch). |

## Child pod-security floor

A tenant is cluster-admin **inside their own vcluster**, so without a floor they can create a privileged, host-networked or host-path pod and the vcluster syncer schedules it onto a **shared host node** — host network, node-local credentials, and the blast radius of other tenants. The blueprint therefore always sets `policies.podSecurityStandard` on the child's `Vcluster`. vcluster's syncer refuses to place any pod that violates the standard, and the syncer runs in the host namespace the tenant cannot reach, so the tenant cannot turn it off or opt a namespace out of it.

The default is **`baseline`**, which blocks privileged containers, host namespaces (`hostNetwork`/`hostPID`/`hostIPC`), `hostPath` volumes and host ports, while still allowing root containers — which the nested Krateo installer (and an OpenStack identity stack) need. It is a **floor**: it is applied after `vcluster.*` values, so a chart value cannot weaken it, and the SelfserviceKrateo CR carries no knob for it. A platform admin may raise it to `restricted` with the `pod-security-standard` key above; `restricted` additionally requires non-root containers, dropped capabilities and a seccomp profile, so only use it with workloads that satisfy those.

## Child service-account tokens in Secrets

By default vcluster stores each synced pod's projected service-account token as a `vcluster.loft.sh/token-*` annotation on the **host** pod. Those tokens are long-lived and pod-bound, and anything that can `get pods` in the tenant's host namespace can read them. The blueprint therefore always sets `sync.toHost.pods.useSecretsForSATokens: true` on the child's `Vcluster`, so the tokens live in Secrets in that namespace instead, which parent-side pod readers do not get and tenants are never granted. Like the pod-security floor it is applied after `vcluster.*` values and merged into any `sync.toHost.pods` settings, so a chart value cannot turn it off and no CR knob exists for it.

## Parent SSO (sign in to a child through the parent Keycloak)

When a platform admin sets `parent-sso-enabled: "true"` in `krateo-system/selfservice-platform`, each child's portal signs its owner in through the **parent** platform's Keycloak, as a public OIDC client with PKCE, so the child stores no credential of the parent's. It is a platform switch only: the keys are read from the ConfigMap in the fixed namespace `krateo-system`, a SelfserviceKrateo that sets `parentSSO` anywhere is refused by the closed schema, and absent or `"false"` the render is byte-identical to a chart without the feature (`chart/tests/parent_sso_off_*_test.yaml`). Not to be confused with SSO federation above, which runs a Keycloak *inside* the child.

Names are derived, never chosen: `owner` is the host namespace `tenant-<owner>` without its prefix (the render fails in any other namespace), and for instance `<instance>` the parent gets, in the host namespace:

- a keycloak-config-kog `KeycloakGroup` `child:<owner>.<instance>:member`, top level (the `groups` mapper carries the bare name, no path);
- a `KeycloakClient` `child-<owner>.<instance>`: public, authorization code only, PKCE `S256`, redirect URI exactly `https://<instance>.<domain>/auth?kind=oidc`, web origin `https://<instance>.<domain>`, an inline `groups` mapper (no full path) on the ID token, access token and userinfo;
- a `KeycloakClientFlowBinding` `child-<owner>.<instance>-stepup` (keycloak-config-kog 0.19.0 or later): binds the realm's step-up browser flow, `parent-sso-step-up-flow-alias`, to that client (`type: browser`), so a child user asking for `acr=gold` gets the OTP level. It is rendered with the client, never separately, and the client itself declares no scopes and no authentication-flow overrides, so the realm's default `acr` scope stays. Like the client it carries no deletion policy of its own and goes with the child;
- an identity-lifecycle `GroupMembership` adding user `<owner>` to that group, labelled `identity.krateo.io/user=<owner>`.

The child gets an authn `OIDCConfig` `parent-sso` in its `krateo-system`, with no `clientSecret`, `allowedGroups: [child:<owner>.<instance>:member]` and the sign-in button text `spec.graphics.displayName` "Sign in with your Krateo account" (the `child-parent-sso` chart's `displayName` default; the blueprint passes none and there is no tenant-facing setting; icon and colours stay empty), from the `child-parent-sso` chart (released from this repository with the same tag), installed as the child's last init-helm entry. It is not an init manifest: vcluster applies those before any init-helm chart, when authn's CRD does not exist yet. Owner and instance are joined by `.`, which neither may contain (each must be a DNS label, so `team-dev` is fine): joined by `-`, owner `a` + instance `b-c` and owner `a-b` + instance `c` would give the same names; with `.` they give `child-a.b-c` and `child-a-b.c`. It requires `ingress-domain`, authn 0.36.0 or later in the child, and identity-lifecycle 0.2.0 or later on the parent, installed with `identityProvider.secretNamespaces` listing the namespace of `parent-sso-hook-secret` (`krateo-system`). identity-lifecycle reads Secrets only in the namespaces listed there, never cluster-wide, so without it every `GroupMembership` fails with `cannot get identity provider client secret` before reaching Keycloak. This blueprint cannot set another chart's values: the platform's install of identity-lifecycle must.

Step-up sign-in. The child's `OIDCConfig` also carries authn's `spec.stepUp` (`acrValues: [gold]`, `maxAge: 5m`, `sendMaxAge: true`, `ttl: 15m`: the `child-parent-sso` chart's `stepUp` values, whose defaults apply), so a child user can obtain the step-up credential. The child client is public and its login carries a PKCE verifier, which authn accepts for step-up. The platform key `parent-sso-step-up: "false"` makes the blueprint pass `stepUp.enabled: false`, and the `OIDCConfig` is then rendered exactly as before. It is platform-owned like every parent-SSO setting; the closed schema takes no CR value for it. It needs an authn in the child that serves `spec.stepUp` with `sendMaxAge`, and the parent realm must be able to prove the `acr` value (the step-up browser flow bound to the client).

| ConfigMap key | Meaning |
|---|---|
| `parent-sso-enabled` | `"true"` turns it on; absent or `"false"` leaves it off. Any other value fails the render. |
| `parent-sso-issuer` | the parent realm's public issuer, `https://…/realms/<realm>`; the child discovers its endpoints from it. |
| `parent-sso-membership-by-id` | optional; `"off"` (the default), `"add"` or `"switch"`. The owner's membership is bound to the account's id, recorded on the tenant namespace by tenant-onboarding. `off`: the membership is `spec.username` plus `spec.expectedUserId` for a new owner, and an existing membership is kept as it is. `add`: a second membership `<name>-member-id` with `spec.accountId` is written next to the old one. `switch`: only the new one; the old one is dropped only once the new one is read as `Member`. A new membership is written only when the namespace carries the id and the issuer recorded with it is exactly `parent-sso-issuer`; otherwise the render stops with a message that names no value. It also stops when the membership kind served here does not declare the field it is about to write, when the namespace or the membership cannot be read on an upgrade, and when the id differs from the one an existing membership is bound to. An owner whose namespace carries `identity.krateo.io/access: none` gets no membership. |
| `parent-sso-admin-group` | optional; `"off"` (the default) or `"both"`; anything else refuses the render. `"both"` adds an optional second group, `child:<owner>.<instance>:admin`, admitted the same way as the member group: a Keycloak group next to `…:member` and an identity-lifecycle `GroupMembership` `<objectName>-admin` for the owner that names the group by its full path (`/child:<owner>.<instance>:admin`, with only `type` and `realm` of the identity provider; identity-lifecycle 0.22.0 or later), bound to the account the owner's member membership is bound to. The membership follows the member membership: where that writes none, this writes none. An existing one bound to another account than the recorded one stops the render. The chart declares the owner's memberships and no list of members. The child admits both groups as sign-in groups and as administrators, and the status page, the service desk requesters, the agent tool writers and the database tool name both. The Vcluster carries the annotation `selfservice.krateo.io/admin-group` = `owner=proven` when the owner's membership of the new group is read live as Member for the account it was made for, else `owner=not-proven`. Off renders exactly as before. Changing it changes the child installer's values: one control-plane restart for that customer. Precondition: where an owner's sign-in name differs from the form the namespace name takes, set `"both"` only after `parent-sso-membership-by-id` is at `"switch"`. |
| `parent-sso-realm` | the realm the client and group are created in. |
| `parent-sso-client-configuration` | name of the `KeycloakClientConfiguration` in `krateo-system` the client uses. |
| `parent-sso-group-configuration` | name of the `KeycloakGroupConfiguration` in `krateo-system` the group uses. |
| `parent-sso-hook-url` | Keycloak base URL the identity-lifecycle controller calls for the membership. |
| `parent-sso-hook-realm` | the realm of that controller's client and of the tenant's user. |
| `parent-sso-hook-client-id` | identity-lifecycle's own service-account client (realm-management `view-users`, `manage-users`), separate from keycloak-config-kog's. |
| `parent-sso-hook-secret` | the Secret in `krateo-system` holding that client's secret. |
| `parent-sso-hook-secret-key` | the data key in that Secret. |
| `parent-sso-step-up` | optional; `"true"` (the default) or `"false"`. Whether the child's OIDCConfig carries step-up settings (see below). Any other value fails the render. |
| `parent-sso-step-up-flow-alias` | optional; alias of the parent realm's step-up browser flow, bound to every child's sign-in client. No default: with `parent-sso-step-up` on (the default) and no alias the render stops, naming both ways out (write this key, or set `parent-sso-step-up` to `"false"`); with step-up `"false"` and no alias the flow binding is not rendered. The installer writes the key from 0.3.1023 on. The flow is called krateo-portal-stepup-levels when the realm chart's stepUpLadder.realmFlow is on and krateo-portal-stepup when it is off; the wrong name never gets Ready, so whoever switches realmFlow changes this key in the same step. Letters, digits, `.`, `_`, `-`. |

Every key is required once the switch is on; a missing or malformed one fails the render, naming it.

### Tenants with parent SSO

With parent SSO on, a tenant needs **no child admin password**: `instanceName` is the whole request, so a tenant created from the portal form stores no credential in its SelfserviceKrateo.

- **Required:** `instanceName` only. `childAdmin` may be left out.
- **Refused:** `childAdmin.password`. With parent SSO on, a CR that carries one fails to render with `childAdmin.password must not be set: parent SSO is on, …, and the child generates its own break-glass admin password inside the child`. Remove it from the CR. Anything that can read the CR could read the password there, and the child generates its own.
- **Optional:** `childAdmin.username` and `childAdmin.displayName`, kept for records. They hold no credential. The username still defaults `childKrateo.ssoFederation.username`. When both are empty, the child gets no basic-auth identity (the step-up user then comes from the namespace annotation).

How the child admin signs in. The owner opens `https://<instance>.<domain>` and signs in through the parent Keycloak, with the same account they use on the parent. The child authn admits only members of `child:<owner>.<instance>:member`, and identity-lifecycle adds the owner to that group. authn copies the ID token's `groups` into the identity it issues as they are, with no prefix. The `child-parent-sso` chart binds that exact group to `cluster-admin` with a `ClusterRoleBinding` `parent-sso-admins` **inside the child vcluster**. That is the same grant the child portal gives its built-in `admins` group. It never touches the parent: vcluster doesn't sync RBAC to the host, and tenants never get a parent ClusterRole. The binding ships in the same release as the `OIDCConfig`, so sign-in and admin rights arrive together.

Break-glass admin. The child portal keeps its built-in `admin` basic-auth User, in group `admins`, which is bound to `cluster-admin` inside the child. The blueprint seeds no `admin-password` Secret, so the portal chart generates the password itself inside the child: `randAlphaNum 12` on its first render, reused from then on (`rbac.admin-rbac.yaml`, portal 1.8.95). The blueprint passes no `enableAdminUser` override. The password exists only in the child's Secret `admin-password`, in the portal's namespace (`krateo-system`). It is never written to the SelfserviceKrateo, and it is never on the parent.
- vcluster doesn't sync that Secret to the host. With `sync.toHost.secrets.all: false` (the loft/vcluster 0.36 default, which this blueprint doesn't change), a virtual Secret goes to the host only when a synced object references it or it carries vcluster's sync annotation (`pkg/controllers/resources/secrets/to_host_syncer.go`, `isSecretUsed`).
- No pod mounts `admin-password`: authn reads it through the `User`'s `passwordRef`.
- `sync.fromHost.secrets` is off by default, so no host Secret comes the other way either.

To read the break-glass password, an operator needs access to the child's API. That access is itself cluster-admin of the child. Read it from inside the child: `kubectl get secret admin-password -n krateo-system -o jsonpath='{.data.password}' | base64 -d`, run against the child's API, never the host's. Then sign in to the child portal as `admin`. The host and the CR hold no copy to read.

Agent gateway write tools. With agents on (`childKrateo.agents.enabled`) and parent SSO on, the child installer gets `componentValues.agentgateway-policies.toolWriters.groups: ["child:<owner>.<instance>:member"]`, so the child's members, who are its admins, may call the gateway's write tools. The group is the one the child's tokens carry. It needs child installer 0.3.800 or later (earlier installers prune the key silently) and agentgateway-policies 0.8.14 or later, so with `childKrateo.installer.version` below 0.3.800 the render fails with a message naming the version. With agents off or parent SSO off nothing is rendered and the guard never fires.

Agent gateway database tool. With agents on, the child installer gets `componentValues.agentgateway-policies.mcpServerSubjects.clickhouse-mcp-server.groups`: the entries of the platform's `admin-groups` plus, with parent SSO on, the instance's claim groups (the bare name, and the full-path form when the platform emits it). The list is the status page's readers plus one fixed entry, `krateo:alert-provider`, the login the automatic incident analysis runs under. The database tool admits only the administrators' groups. An empty list stops the render.

With parent SSO off, `childAdmin.username` stays required (same error). The child portal's built-in `admin` gets a password generated in the tenant's host namespace and synced into the child, not one entered in the composition ([child-admin-password](./child-admin-password.md)).

Moving an existing tenant to parent SSO: remove `childAdmin.password` from its SelfserviceKrateo **before** the platform turns `parent-sso-enabled` on, or before the blueprint is upgraded on a platform that already has it on. Until then, the tenant's render fails with the message above.

## Daily LLM budget alert

When agents are enabled and the platform ConfigMap (`selfservice-platform`) holds a daily limit for the tenant's plan, the blueprint renders two alert-provider `Alert`s. `llm-budget-<instanceName>` is in the composition's own (tenant) namespace, so the tenant reads it, its state and its state history there; it is an aggregated-value Alert and opens no Incident. `llm-unpriced-<instanceName>` stays in the broker namespace (`krateo-system`): an unpriced model is a pricing action only a platform admin can take. The query is not scoped by the Alert's namespace, so the budget Alert keeps its explicit `LogAttributes['tenant']` filter; no credential is needed in the tenant namespace. One day is the longest window HyperDX alerts support. Needs alert-provider 0.2.51 or later.

- `llm-budget-<instanceName>` sums, over one day, `toFloat64OrNull(LogAttributes['cost_usd'])` of the platform LLM broker's access log (ClickHouse `otel_logs`, `ServiceName IN ('krateo-gateway')`, `ScopeName = 'agentgateway.access'` by default) over the instance's priced rows, those with `LogAttributes['cost_status'] = 'priced'`. It fires at or above the limit. On a platform the cost sources are the `llm-cost-sources` key below, never the CR; a standalone install sets `childKrateo.agents.budgetAlert.costSources`, a list of `{serviceName, scopeName}` (an empty list means the default). Several scopes render as an OR of `(ServiceName IN (...) AND ScopeName = '...')` groups, one per scope. An emitter must write `cost_usd` and `cost_status` with the same semantics as the broker. A source's optional `kind` is `request` (the default: one row per call) or `interval` (one row per interval of a long-lived session, as the LLM relay writes, each carrying its own interval's cost). The budget alert sums `cost_usd` over all sources whatever their kind. For the unpriced check, which stays ONE alert counting rows, `request` sources count every unpriced row that carries input tokens as before, while `interval` sources follow the interval record contract: every session record carries `cost_status`, always present, `priced` or `unpriced`; `cost_usd` only when priced; `session_id`; and `seq`, a string, `'0'` on the first record. The relay also emits heartbeat rows with the same service and scope that carry only `event.name = 'relay.heartbeat'`, with no `cost_status` and no `seq`. Interval records carry no `gen_ai.usage.input_tokens`, so the token clause is not applied to them: only the first record of each unpriced session counts (`cost_status = 'unpriced' AND seq = '0'`, heartbeats excluded explicitly), so each unpriced session is counted once, as the usage writer counts it. The filter is `(request sources AND unpriced AND input tokens) OR (interval sources AND cost_status = 'unpriced' AND seq = '0' AND event.name != 'relay.heartbeat')`. Heartbeats cannot affect the budget alert, which sums `cost_usd` over rows with `cost_status = 'priced'`. A list with `request` sources only renders no `seq` term and is byte-identical to before. `llm-gateway-service-names` and `gatewayServiceNames` are deprecated: each name maps to `{name, agentgateway.access}` and renders as before, and setting the old and the new together fails the render. The same list applies to `llm-unpriced-<instanceName>`. It is a one-day notification per plan, a different signal from the credit cap's enforcement.
- `llm-unpriced-<instanceName>` fires on the first LLM call of the instance in the day whose `cost_status` is anything but `priced` (`unpriced`, `missing`, or absent) and that carries input tokens (`gen_ai.usage.input_tokens` greater than 0). The broker sets no `cost_usd` on a row it could not price (for example a model missing from its cost catalog), and an unpriced call is never free. Such a call adds nothing to the budget sum, and the credit cap reads the showback ledger, so neither would show the gap. A request refused before the model carries no tokens and counts in neither alert.

Both alerts keep firing during a planned maintenance window: they carry `spec.maintenancePolicy: Ignore`, since a spending limit and a metering gap are about money and metering, not availability. This needs the alert-provider CRDs at 0.2.98 or later. The blueprint reads the cluster's Alert CRD and renders the field only where the CRD declares it in a served version; on older CRDs the alerts behave as before (a maintenance window silences them), and a render with no cluster (`helm template`) omits the field.

Both alerts select rows by `LogAttributes['tenant']`, the client key's `metadata.tenant`, which is the instance name (the key Secret `<instanceName>-llm-client-key` is named by it, so it is unique). They do not select by `LogAttributes['owner']`: one user can run several instances, each with its own alert and limit, and summing by owner would put the user's whole spend into every one of those alerts. The instance name is written into the filter by this release from a validated DNS label, never from a log row. These alerts need the broker's access-log export; until it is on a deployment they stay quiet. Each Alert describes itself in `spec.description`.

| ConfigMap key | Meaning |
|---|---|
| `parent-sso-enabled` | `"true"` turns it on; absent or `"false"` leaves it off. Any other value fails the render. |
| `parent-sso-issuer` | the parent realm's public issuer, `https://…/realms/<realm>`; the child discovers its endpoints from it. |
| `parent-sso-membership-by-id` | optional; `"off"` (the default), `"add"` or `"switch"`. The owner's membership is bound to the account's id, recorded on the tenant namespace by tenant-onboarding. `off`: the membership is `spec.username` plus `spec.expectedUserId` for a new owner, and an existing membership is kept as it is. `add`: a second membership `<name>-member-id` with `spec.accountId` is written next to the old one. `switch`: only the new one; the old one is dropped only once the new one is read as `Member`. A new membership is written only when the namespace carries the id and the issuer recorded with it is exactly `parent-sso-issuer`; otherwise the render stops with a message that names no value. It also stops when the membership kind served here does not declare the field it is about to write, when the namespace or the membership cannot be read on an upgrade, and when the id differs from the one an existing membership is bound to. An owner whose namespace carries `identity.krateo.io/access: none` gets no membership. |
| `parent-sso-admin-group` | optional; `"off"` (the default) or `"both"`; anything else refuses the render. `"both"` adds an optional second group, `child:<owner>.<instance>:admin`, admitted the same way as the member group: a Keycloak group next to `…:member` and an identity-lifecycle `GroupMembership` `<objectName>-admin` for the owner that names the group by its full path (`/child:<owner>.<instance>:admin`, with only `type` and `realm` of the identity provider; identity-lifecycle 0.22.0 or later), bound to the account the owner's member membership is bound to. The membership follows the member membership: where that writes none, this writes none. An existing one bound to another account than the recorded one stops the render. The chart declares the owner's memberships and no list of members. The child admits both groups as sign-in groups and as administrators, and the status page, the service desk requesters, the agent tool writers and the database tool name both. The Vcluster carries the annotation `selfservice.krateo.io/admin-group` = `owner=proven` when the owner's membership of the new group is read live as Member for the account it was made for, else `owner=not-proven`. Off renders exactly as before. Changing it changes the child installer's values: one control-plane restart for that customer. Precondition: where an owner's sign-in name differs from the form the namespace name takes, set `"both"` only after `parent-sso-membership-by-id` is at `"switch"`. |
| `parent-sso-realm` | the realm the client and group are created in. |
| `parent-sso-client-configuration` | name of the `KeycloakClientConfiguration` in `krateo-system` the client uses. |
| `parent-sso-group-configuration` | name of the `KeycloakGroupConfiguration` in `krateo-system` the group uses. |
| `parent-sso-hook-url` | Keycloak base URL the identity-lifecycle controller calls for the membership. |
| `parent-sso-hook-realm` | the realm of that controller's client and of the tenant's user. |
| `parent-sso-hook-client-id` | identity-lifecycle's own service-account client (realm-management `view-users`, `manage-users`), separate from keycloak-config-kog's. |
| `parent-sso-hook-secret` | the Secret in `krateo-system` holding that client's secret. |
| `parent-sso-hook-secret-key` | the data key in that Secret. |
| `parent-sso-step-up` | optional; `"true"` (the default) or `"false"`. Whether the child's OIDCConfig carries step-up settings (see below). Any other value fails the render. |
| `parent-sso-step-up-flow-alias` | optional; alias of the parent realm's step-up browser flow, bound to every child's sign-in client. No default: with `parent-sso-step-up` on (the default) and no alias the render stops, naming both ways out (write this key, or set `parent-sso-step-up` to `"false"`); with step-up `"false"` and no alias the flow binding is not rendered. The installer writes the key from 0.3.1023 on. The flow is called krateo-portal-stepup-levels when the realm chart's stepUpLadder.realmFlow is on and krateo-portal-stepup when it is off; the wrong name never gets Ready, so whoever switches realmFlow changes this key in the same step. Letters, digits, `.`, `_`, `-`. |

Every key is required once the switch is on; a missing or malformed one fails the render, naming it.

### Tenants with parent SSO

With parent SSO on, a tenant needs **no child admin password**: `instanceName` is the whole request, so a tenant created from the portal form stores no credential in its SelfserviceKrateo.

- **Required:** `instanceName` only. `childAdmin` may be left out.
- **Refused:** `childAdmin.password`. With parent SSO on, a CR that carries one fails to render with `childAdmin.password must not be set: parent SSO is on, …, and the child generates its own break-glass admin password inside the child`. Remove it from the CR. Anything that can read the CR could read the password there, and the child generates its own.
- **Optional:** `childAdmin.username` and `childAdmin.displayName`, kept for records. They hold no credential. The username still defaults `childKrateo.ssoFederation.username`. When both are empty, the child gets no basic-auth identity (the step-up user then comes from the namespace annotation).

How the child admin signs in. The owner opens `https://<instance>.<domain>` and signs in through the parent Keycloak, with the same account they use on the parent. The child authn admits only members of `child:<owner>.<instance>:member`, and identity-lifecycle adds the owner to that group. authn copies the ID token's `groups` into the identity it issues as they are, with no prefix. The `child-parent-sso` chart binds that exact group to `cluster-admin` with a `ClusterRoleBinding` `parent-sso-admins` **inside the child vcluster**. That is the same grant the child portal gives its built-in `admins` group. It never touches the parent: vcluster doesn't sync RBAC to the host, and tenants never get a parent ClusterRole. The binding ships in the same release as the `OIDCConfig`, so sign-in and admin rights arrive together.

Break-glass admin. The child portal keeps its built-in `admin` basic-auth User, in group `admins`, which is bound to `cluster-admin` inside the child. The blueprint seeds no `admin-password` Secret, so the portal chart generates the password itself inside the child: `randAlphaNum 12` on its first render, reused from then on (`rbac.admin-rbac.yaml`, portal 1.8.95). The blueprint passes no `enableAdminUser` override. The password exists only in the child's Secret `admin-password`, in the portal's namespace (`krateo-system`). It is never written to the SelfserviceKrateo, and it is never on the parent.
- vcluster doesn't sync that Secret to the host. With `sync.toHost.secrets.all: false` (the loft/vcluster 0.36 default, which this blueprint doesn't change), a virtual Secret goes to the host only when a synced object references it or it carries vcluster's sync annotation (`pkg/controllers/resources/secrets/to_host_syncer.go`, `isSecretUsed`).
- No pod mounts `admin-password`: authn reads it through the `User`'s `passwordRef`.
- `sync.fromHost.secrets` is off by default, so no host Secret comes the other way either.

To read the break-glass password, an operator needs access to the child's API. That access is itself cluster-admin of the child. Read it from inside the child: `kubectl get secret admin-password -n krateo-system -o jsonpath='{.data.password}' | base64 -d`, run against the child's API, never the host's. Then sign in to the child portal as `admin`. The host and the CR hold no copy to read.

With parent SSO off, nothing changes: `childAdmin.username` and `childAdmin.password` stay required (same errors), and the password seeds the child portal's built-in `admin`.

Moving an existing tenant to parent SSO: remove `childAdmin.password` from its SelfserviceKrateo **before** the platform turns `parent-sso-enabled` on, or before the blueprint is upgraded on a platform that already has it on. Until then, the tenant's render fails with the message above.

## Daily LLM budget alert

When agents are enabled and the platform ConfigMap (`selfservice-platform`) holds a daily limit for the tenant's plan, the blueprint renders two alert-provider `Alert`s. `llm-budget-<instanceName>` is in the composition's own (tenant) namespace, so the tenant reads it, its state and its state history there; it is an aggregated-value Alert and opens no Incident. `llm-unpriced-<instanceName>` stays in the broker namespace (`krateo-system`): an unpriced model is a pricing action only a platform admin can take. The query is not scoped by the Alert's namespace, so the budget Alert keeps its explicit `LogAttributes['tenant']` filter; no credential is needed in the tenant namespace. One day is the longest window HyperDX alerts support. Needs alert-provider 0.2.51 or later.

- `llm-budget-<instanceName>` sums, over one day, `LogAttributes['cost_usd']` of the agentgateway OTLP access log (ClickHouse `otel_logs`, `ServiceName IN ('krateo-gateway')`, `ScopeName = 'agentgateway.access'` by default) for the tenant's owner. It fires at or above the limit. The two service names are the gateway doors (agent calls and public requests served by the edge gateway), so a tenant's cost counts whichever one it came through. On a platform the cost sources are the `llm-cost-sources` key below, never the CR; a standalone install sets `childKrateo.agents.budgetAlert.costSources` (an empty list means the default). `llm-gateway-service-names` / `gatewayServiceNames` are deprecated (see above). The same list applies to `llm-unpriced-<instanceName>`. There was no earlier single-name value to keep working. It is a one-day notification per plan, a different signal from the credit cap's enforcement.
- `llm-unpriced-<instanceName>` fires on the first LLM call of the owner in the day whose `cost_usd` is missing or `0`. The gateway sets no `cost_usd` for a call it could not price (for example a model missing from its cost catalog), and an absent or `0` cost means unpriced, never free. Such a call adds nothing to the budget sum, and the credit cap reads the showback ledger, so neither would show the gap.

Both alerts count only rows whose `LogAttributes['owner']` equals the tenant user, the value of the tenant namespace's `krateo.io/tenant-user` label (the owner the gateway key and the usage ledger use, so the budget agrees with them), and that are real LLM completions (the row carries `gen_ai.usage.input_tokens`). The owner is read from that namespace label at render time, never from a CR value; a namespace without the label is refused at render time, because an alert filtering on an empty owner would never fire. Several instances of one owner share that owner's spend. Each Alert describes itself in `spec.description`.

| ConfigMap key | Meaning |
|---|---|
| `llm-budget-daily-usd-<plan>` | the daily limit in USD for tenants on `<plan>` (e.g. `llm-budget-daily-usd-trial`), greater than 0. No key for any plan means no budget alerts. The plan `unmetered` needs no key and gets no alert. |
| `llm-credit-notices` | `"true"` renders, for every tenant that has the assistant and is on a metered plan, the alert `llm-credit-notice-<instanceName>` in the tenant's own namespace: it reports the 80 % and 100 % notices of the USD credit (trial lifetime or monthly), written by the trial-reaper as Events `LLMCreditNotice80` and `LLMCreditNotice100`. Anything else, or no key, renders nothing. The notices are sent when the trial-reaper's `blockOverLimit` is set explicitly (`false` = notices only, nobody blocked; `true` = blocked and notified) or `dryRun` is false; with both left out and `dryRun` true the reaper is silent and this alert never fires. See [llm-credits](./llm-credits.md#notices-at-80--and-100-). |

The plan is resolved exactly as for the gateway key's credit bucket (`selfservice-krateo.plan`), so the alert always matches the bucket the tenant is metered against. **It fails closed.** Once any `llm-budget-daily-usd-*` key exists, a tenant whose plan has no key is refused at render time rather than left without an alert. The one exception is the plan `unmetered`: a deliberate plan that the trial-reaper never meters or reaps, so it has no daily limit. A tenant on it renders neither `llm-budget-<instanceName>` nor `llm-unpriced-<instanceName>`, and is not refused. Any other plan with no key (for example `gold`) is still refused. On a platform the plan is admin-set (see [the trial lifecycle](trial-lifecycle.md)), so this catches a `tenant-plans` entry naming a plan that has no limit. Limits are platform configuration and belong only in that ConfigMap, never in this chart or its values.

A limit of `0` is refused: the alert compares `sum >= threshold`, so `0` would fire for every tenant on every evaluation, spend or not.

**Query cost.** Each alert filters on `ServiceName` and `ScopeName` and then on map lookups in `LogAttributes`, which scan the gateway rows of the day. The cost grows with gateway traffic times the number of tenants. Negligible at a handful of tenants; when onboarding many, check the alert evaluation load on ClickHouse.

**The LLM client key** (`childKrateo.agents.clientKey`) can be left empty. When agents are enabled, the blueprint generates 48 random characters on the first render. It keeps them in the Secret `<instanceName>-llm-client` in the tenant's namespace and reuses them on every later render. The tenant holds the raw key (child + their namespace); the parent keeps only its hash. A value set in the CR is used as given by a standalone install only; on a platform it is ignored and the key is always generated. The key never enters the Vcluster spec: vcluster syncs the host Secret into the child as `krateo-system/llm-client-credential` (data key `apiKey`, `sync.fromHost.secrets.mappings.byName`), the same way as the registry credential. `agents.keySecretName` is deprecated and ignored (still accepted by the schema): the child-side name is fixed, and is deliberately not a name the key ever had as an init manifest, because vcluster deletes an init-manifest object once it leaves the manifests and a synced Secret of the old name would race that delete.

## Per-tenant log shipper

A platform admin turns on shipping of each child's pod logs into that child's own ClickHouse with the key
`tenant-log-shipper` in the ConfigMap `krateo-system/selfservice-platform` (the fixed namespace, never a
resource value). A resource cannot turn it on, and carries no input for it. Absent or `"false"` the render
is byte-identical to a chart without the feature (`chart/tests/log_shipper_off_*_test.yaml`). Details and
the objects rendered: [per-tenant log shipper](log-shipper.md).

| ConfigMap key | Meaning |
|---|---|
| `tenant-log-shipper` | `"true"` turns it on for every child; absent or `"false"` leaves it off. Any other value fails the render. Once `"true"`, the namespace `krateo-tenant-logs` must exist, or the render fails. |

| Value | Default | Meaning |
|---|---|---|
| `logShipper.compositionVersion` | `v0-1-43` | served version of the `OtelCollectorDaemonset` composition (`composition.krateo.io/<version>`) the shipper is created from. Platform-wide: part of the `ChildPlatformProfile`. |
| `externalSecretsController.name`, `.namespace` | `external-secrets`, `krateo-system` | the ServiceAccount External Secrets' controller runs as on the main platform. It is granted a token for the log shipper's reader account, and for no other. Platform-wide: part of the `ChildPlatformProfile`. |

## Child access

Read from the cluster-scoped `ChildPlatformProfile` `default` (`selfservice.krateo.io/v1alpha1`), not from values: a platform setting is never a composition value (docs/child-access.md). Absent profile or `childAccess`: off.

| Profile field | Default | Meaning |
|---|---|---|
| `spec.childAccess.enabled` | off | the read-only identity in each child, the kubeconfig Secret for it on the parent and `status.childAccess` |
| `spec.childAccess.rotationDays` | `90` | the child's token Secret and the parent Secret are re-created after this many days |
| `spec.childAccess.rotationEpoch` | `0` | raise it to rotate at once |
| `spec.childAccess.readers` | `[]` | the parent's ServiceAccounts that may read the parent Secret, each `{namespace, name}`, exact names |
| `spec.childAccess.collectorServiceAccount.{name,namespace}` | `cmp-usage-collector`, `krateo-system` | deprecated, use `readers`: the one reader while `readers` is empty; dropped in the next version |
| `spec.childAccess.pluralOverrides` | `{}` | resource plural for a MeterDefinition kind whose plural is not the Kubernetes default, keyed `<group>/<Kind>` |
| `spec.childAccess.readResources` | `[]` | more kinds the identity may get and list, each `{group, resource}`; a change reaches every customer platform's first manifests (docs/child-access.md, "More kinds to read") |

## Telemetry gateway

A child can forward its metrics to the parent's telemetry gateway (the Service `krateo-otel-gateway` in
`krateo-system`, chart `otel-collector-gateway`). It is platform-wide: part of the `ChildPlatformProfile`. It is off unless the profile's
`childKrateo.telemetryGateway.enabled` is true, or the platform turns it on with the key below. Off, the
render is unchanged. Needs an installer release whose schema declares `opentelemetry-collector.config.krateoGateway` for the
collector: that key is on the installer's main branch but in no release through 0.3.759, which refuse it, so keep it off until one ships. On, three things render:

- the child's own CoreDNS gets a server block, in the ConfigMap `kube-system/coredns-custom` seeded through
  the vcluster init manifests, that forwards `krateo-otel-gateway.krateo-system.svc.cluster.local` to the
  host's DNS. The host Service has the same name and namespace, so the child reaches it as
  `krateo-otel-gateway.krateo-system.svc:4317`, and every other name resolves as before. vcluster's
  Service replication (`replicateServices.fromHost`) is not used: it would give each tenant's syncer a
  cluster-wide read grant on services and endpoints;
- the child's `otel-collector-daemonset` gets `opentelemetry-collector.config.krateoGateway`
  (`endpoint` above, `insecure: true`, no `runId`: that is for sandbox runs). This needs a child installer
  that pins `otel-collector-daemonset` 0.1.44 or later and declares that key in its `componentValues`
  schema, or the child installer refuses the values;
- with full tenant isolation (`tenantIsolation.podCIDRs` set), two NetworkPolicies admit only what this
  needs: `<instance>-telemetry-gateway-egress` (the child's collector pods to the gateway pods in
  `krateo-system`, TCP 4317 and 4318) and `<instance>-telemetry-gateway-dns-egress` (the child's CoreDNS pod
  to the host DNS address, `/32`, UDP and TCP 53).

The gateway attributes what it receives to a tenant by the host namespace's annotation
`krateo.io/tenant-username`, else its label `krateo.io/tenant-user`; the tenant-onboarding policy writes
both. This chart writes neither.

The keys are read from the ConfigMap `krateo-system/selfservice-platform`, as the other keys are.

| ConfigMap key | Meaning |
|---|---|
| `telemetry-gateway` | `"true"` turns it on for every child; `"false"` turns it off. Absent keeps the chart value (default off). Any other value fails the render. |
| `telemetry-gateway-dns-ip` | The IPv4 address of the host cluster's DNS service, where the child's CoreDNS forwards the gateway's name. Required when the gateway is on: the render fails when it is missing or not an IPv4 address. Read it with `kubectl get svc -n kube-system kube-dns -o jsonpath='{.spec.clusterIP}'`. With NodeLocal DNSCache (GKE) the kube-dns address is answered by a host-network cache on the node, without DNAT; the `/32` rule matches that address, so the kube-dns ClusterIP is still the value. It is never looked up by the chart. |

## Blueprints from the rollout (`childKrateo.blueprintRollout.*`)

Platform-wide (part of the `ChildPlatformProfile`), off by default. On, each child's catalog gets the
blueprints the admin exposed through the blueprint-rollout chart, resolved per tenant by the
`krateo.io/tenant-user` label of the tenant's namespace. Needs a child installer of `0.3.785` or later, and a
live render fails if the rollout ConfigMap is missing. See [blueprint rollout](blueprint-rollout.md#the-consumer-exposed-blueprints-in-a-tenants-child-catalog).

| Value | Default | Meaning |
|---|---|---|
| `enabled` | `false` | read the rollout and append the entries |
| `configNamespace`, `configName` | `krateo-system`, `blueprint-rollout` | the rollout ConfigMap |
| `recordNamespace`, `recordPrefix` | `krateo-blueprint-records`, `blueprint-record-` | where the records are |
| `platforms` | absent | list of `{namespace, name, definitionNamespace}`: for one platform, the namespace inside it where the blueprints are registered, `krateo-system` (the default) or `krateo-catalog`. See [where the blueprints are registered](blueprint-rollout.md#where-the-blueprints-are-registered) |

## Step-up gating in the children (`childKrateo.gatedActions.*`)

Platform-wide (part of the `ChildPlatformProfile`), off by default, one setting for every child. On, each
child Krateo's installer gets `componentValues.gatedActions`: one ValidatingAdmissionPolicy per entry,
denying the listed write unless the caller carries the group of the entry's `acr` level. The installer adds
its own built-in entries itself; the 15 entries in `values.yaml` (deleting a composition, namespace or
resource definition; changing roles, role assignments, secrets, admission policies and webhooks or the
platform installation; opening a shell in or attaching to a container) are appended to them. Needs a child
installer that declares `componentValues.gatedActions`: an older one prunes the key or fails the render, so
raise `childKrateo.installer.version` before turning it on.

The mode split is the parent platform's. The global `validationActions` of the child's `gatedActions` node is `[Deny]`, so the
installer's built-in access-request decide gate and 13 of the 15 entries (they carry no mode of their own and inherit it) enforce.
The other two, `admission.vap.write` and `admission.vapbindings.write`, carry their own `[Audit, Warn]` and stay there on purpose:
the apiserver never evaluates admission policies against ValidatingAdmissionPolicy or ValidatingAdmissionPolicyBinding objects,
so those two cannot enforce at any mode, and a `[Deny]` on them would only look like a control. The real control is RBAC on who
may write those objects. Do not change them to `[Deny]`. A global `[Audit, Warn]` would demote the built-in gate to log-only,
so keep the global at `[Deny]`; a single entry that needs a roll-out in audit takes a `validationActions` of its own.

| Value | Default | Meaning |
|---|---|---|
| `enabled` | `true` | render `componentValues.gatedActions` with the list; `false` renders the explicit node `gatedActions: {enabled: false}` (never nothing: the installer merge-patches componentValues, so only an explicit false switches an existing child off) |
| `readerGroup` | `krateo:principal:human` | group bound to read the list in the child; required while on |
| `validationActions` | `[Deny]` | the global mode, written on the child's `gatedActions` node: `[Deny]`, `[Audit]`, `[Warn]` or `[Audit, Warn]`, in that order; `[Warn, Audit]` and `[Deny, Warn]` are refused. `null` or `[]`: not written, and the installer default `[Deny]` applies |
| `actions` | the 15 entries | `capability`, `acr`, `label` (a gerund, the portal uses it as a sentence subject), `match` (`group`, `resource`, `verbs`), `condition` and an optional `validationActions` (same four combinations; wins over the global for that entry only; absent means inherit). `group: ""` is the core group; a subresource is named (`pods/exec`), `*` does not match it |

## Voice UI in the children (`childKrateo.voiceUi.*`)

A child can run the voice UI (the private `krateo-voice-ui` chart), served under the child's portal host at `/voice/`. It is
platform-wide: a node of the `ChildPlatformProfile`, never a composition input, and it is **off** unless the profile's
`childKrateo.voiceUi.enabled` is true. Off, the render is byte-identical to one without the feature. On, the child installer
gets one more component and its values; the table says where each value comes from, and what the chart does not ask for twice.

| profile key | default | effect |
|---|---|---|
| `enabled` | `false` | render the component and its values; off renders nothing. |
| `chartVersion` | `0.1.2` | version of `krateo-voice-ui` the child installs. |
| `provider` | none | `vertex-live` or `openai-realtime`: the realtime protocol the parent LLM gateway speaks upstream. Required when on. |
| `routePath` | none | the path prefix of the parent gateway's realtime relay route, for instance `/live/v1`. Required when on. |
| `maxSessionSeconds` | none | hard cap on one voice session, an integer of at least 60. Required when on. |
| `voice` | unset | optional voice name; unset is the provider's built-in voice. |

`enabled: true` without `provider`, `routePath` or `maxSessionSeconds` fails the render naming the missing key, and the profile's CRD
refuses the object. It also needs, and fails naming each, the agents (the tenant client key), the tenant edge (`ingress.domain`), the
`llm-gateway-url` and the agent registry credential. Derived, never set: `live.upstreamUrl` is `wss://<host of llm-gateway-url><routePath>`;
`llmClientKey` is the child Secret the agent fleet's key is seeded in (`llm-client-credential`, data key `apiKey`, synced from the host Secret `<instanceName>-llm-client`); `authn.jwksUrl` is the child's authn Service
in the child namespace. The chart is pulled with the agent fleet's own pull credential (the same `registryAuth` entry, see [Registry pull credential](#registry-pull-credential-never-in-a-spec)).

**The route is on the host**, like every other browser-facing route: `templates/ingress.yaml` renders an alias Service `<instanceName>-voice` over the synced voice-ui pods
(`app.kubernetes.io/name=krateo-voice-ui`, `vcluster.loft.sh/managed-by=<cluster>`, port 8080) and an HTTPRoute `<instanceName>-voice` on the tenant edge Gateway `<instanceName>-edge`
for the portal host: `/voice` redirects to `/voice/`, and `/voice/` goes to the Service with the prefix stripped. It adds no filter: the pod verifies the portal token itself against the
child's authn JWKS. The child's own `httpRoute` is off (`enabled: false`), since a route created inside the child cannot attach to a Gateway in the host namespace.

**Isolation is the host's.** A NetworkPolicy created inside the child is never applied: vcluster 0.36's `sync.toHost.networkPolicies.enabled` defaults to false and this
chart does not set it, so the voice chart's own policy is off (`networkPolicy.enabled: false`) rather than shipped inert. The synced pod is a pod of the tenant's host namespace and is
covered by `<cluster>-tenant-isolation` (`templates/networkpolicy.yaml`, which selects every pod there): ingress from pods of the namespace (the edge proxy runs there) and from the
allowed namespaces; egress, in full isolation mode, to the namespace (the child's authn, CoreDNS), DNS, the parent gateway pods, and the internet on the listed TCP ports (443 by default,
so a relay on another port needs `internetEgressTCPPorts` to list it). In legacy mode (no `podCIDRs`) egress is open.
The child installer must declare the `voice-ui` component and `componentValues.voice-ui`; an installer that does not refuses the key, so keep the feature off until one does.

## Injected values

| key | note |
|---|---|
| `global.compositionName` | injected by the Composition Dynamic Controller; not set by hand. |

## Rendering invariant

Two renders of this chart must be byte-identical (no `randAlphaNum`/`uuidv4`/`now`
reaching a manifest), no Helm hooks may render (the CDC ServiceAccount cannot get/delete
hook Jobs), and no `kind: Job` may render (the zero-Job design). All three are enforced
in `.github/workflows/lint.yaml`.

## Edge-only exposure

When `childKrateo.ingress.domain` is set, the per-tenant Gateway is the only public entry to a child. The blueprint then passes
the installer `exposure.type: Gateway` (`childKrateo.exposure.edgeType`) instead of `LoadBalancer`: the installer leaves the
child's authn, frontend, snowplow and sse-proxy Services `ClusterIP`, so vcluster syncs no `LoadBalancer` Service to the host
and no extra public address is allocated. The frontend `config.json` URLs are the pinned edge hosts, and with no `gatewayRef`
the installer emits no HTTPRoutes of its own. With an empty `ingress.domain` there is no edge, so `exposure.type` applies
unchanged.

Live check after a roll: `CHILD_EXPOSURE_KUBECONFIG=<file> hack/live-check-child-exposure.sh tenant-<owner> --domain <domain> --raw-ips <file>`
asserts that the only `LoadBalancer` Service is the edge's, the four synced Services are `ClusterIP`, the edge hosts answer 200, and the
addresses recorded before the roll (one per line) no longer answer. `--expect legacy` is the planted control: it passes on a child that
still exposes its own `LoadBalancer`s and fails on an edge-only one. `hack/test-live-check-child-exposure.sh` proves both against
stub Services in CI.
