---
type: API
title: krateo-selfservice-blueprint — API
description: The SelfserviceKrateo CRD generated from values.schema.json, the CompositionDefinition that registers this blueprint, and the Vcluster CR the chart emits.
resource: oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo
tags: [api, crd, compositiondefinition, vcluster]
timestamp: 2026-11-08T00:00:00Z
---

# API

## The `SelfserviceKrateo` CRD

This blueprint is a Krateo composition. core-provider derives its CRD from
`chart/Chart.yaml` and `chart/values.schema.json`:

- **Kind** from `Chart.yaml` `name` (`selfservice-krateo`): each dash-separated word is
  capitalised and the dashes are dropped, so `selfservice` stays one word →
  `SelfserviceKrateo` (not `SelfServiceKrateo`). The **plural** is `selfservicekrateoes`
  (`kubectl get selfservicekrateoes`), the singular `selfservicekrateo`.
- **apiVersion group** `composition.krateo.io`; the **version** from `Chart.yaml`
  `version` with the dots replaced by dashes and a `v` in front (chart `1.2.3` → `v1-2-3`), so a
  `SelfserviceKrateo` CR is `composition.krateo.io/v1-2-3`.
- **Schema** from `values.schema.json`: `spec` mirrors the schema's `properties`, with
  only `instanceName` required (`childAdmin` is required by the template unless parent SSO is
  on, see [Tenants with parent SSO](./configuration.md#tenants-with-parent-sso)). The top level is closed
  (`additionalProperties: false`): unknown keys are pruned. The platform-wide settings (`vcluster`,
  `nameOverride`, the child installer lineage, ...) are not in the schema: they are the spec of the
  `ChildPlatformProfile` (see [child-platform-profile](./child-platform-profile.md)). `global` is declared
  because Helm and the Composition Dynamic Controller inject it.

### `spec` fields

| field | type | required | description |
|---|---|---|---|
| `instanceName` | string | yes | Name of this self-service Krateo instance; derives the `Vcluster` CR name and the child release names. Lower-case letters, digits and `-` (DNS label), at most 40 characters. Can't be changed after creation (refused). |
| `childAdmin` | object | yes, unless parent SSO is on | The tenant administrator of the child (`additionalProperties: false`). A CEL rule refuses `childAdmin.password`. |
| `childAdmin.username` | string | yes, unless parent SSO is on | Login username, retained for records (portal login is always `admin`). |
| `childAdmin.password` | string | no: deprecated, refused | Refused on a new composition (`childAdmin.password is no longer accepted`). A composition that already carries it keeps working while `childAdmin` is unchanged; the value is read once to carry the password over and is never rendered. The password is generated, see [child-admin-password](./child-admin-password.md). |
| `childAdmin.displayName` | string | no | Human-friendly name (defaults to the username). |
| `datastore` | string (`etcd`; `sqlite` only on an existing instance) | on create only (default `etcd`) | Where the child's control plane keeps its data. A create accepts `etcd` only; changing, adding or removing it later is refused. An instance that already has `sqlite`, or none (older than the field, it runs on SQLite), keeps working and can be updated. |
| `openstackScope` | string enum(`identity`,`full`) | no (`identity`) | Default OpenStack scope offered to the child admin. |
| `childKrateo.ingress.domain` | string | no | External DNS domain for the child's per-tenant hostnames; when set, renders the Gateway/HTTPRoutes/Certificate and pins the frontend `config.json`. Honoured only by a standalone install; on a platform the CR value is ignored. |
| `childKrateo.ingress.clusterIssuer` | string | no | cert-manager ClusterIssuer for the per-tenant wildcard cert (required when `domain` is set). Standalone install only, like `domain`. |
| `childKrateo.ingress.gatewayClassName` | string | no (`agentgateway`) | Gateway API GatewayClass of the per-tenant edge. Standalone install only. |
| `childKrateo.ssoFederation.enabled` | boolean | no | Auto-provision a fully SSO-federated child (active only when `enabled` AND an `ingress.domain` are in effect). |
| `childKrateo.openstackSso.enabled` | boolean | no (off) | OpenStack sign-in through the platform's own Keycloak; permitted only for a tenant the platform lists for it (otherwise the render fails). Can't be changed after creation. |
| `childKrateo.openstackSso.project` | string | no | Keystone project of this tenant's users; empty = `instanceName`. Can't be changed after creation while `enabled` is on. |
| `childKrateo.ssoFederation.username` | string | no | The tenant's login username: the portal (basic-auth) user and the step-up user. Empty = the `krateo.io/tenant-username` annotation on the composition's namespace, then `childAdmin.username`; none of them = the render fails. |
| `childKrateo.ssoFederation.adminGroup` | string | no | Keycloak group allowed to delete Compositions after a step-up. Empty = the parent SSO instance group, else `<instanceName>-admins`. |
| `childKrateo.ssoFederation.openstackProject` | string | no | Keystone project the tenant's federated users are provisioned into. Empty = `instanceName`. |

The full surface below `childKrateo` is in [configuration](./configuration.md). The schema
types every `childKrateo` key and closes every object below it (`additionalProperties:
false`, so unknown keys are pruned). The platform-wide keys (installer lineage, catalog
blueprints, operators, exposure, nodes, the SSO chart coordinates and Keystone image, the
agent registry `repo`/`username`, the settle image, ...) are not declared: they are the
`ChildPlatformProfile`'s ([child-platform-profile](./child-platform-profile.md)). Per-deployment keys (`ingress.*`, the agents broker and key settings, and the
top-level `tenantIsolation`) are accepted but ignored on a platform.

### Creating a CR

```yaml
apiVersion: composition.krateo.io/v1-2-3
kind: SelfserviceKrateo
metadata:
  name: tenant-a
  namespace: tenant-a
spec:
  instanceName: tenant-a
  childAdmin:
    username: tenant-a
  datastore: etcd
  openstackScope: identity
```

Replace the `apiVersion` with the one your host serves for the chart version you registered
(`kubectl get crd selfservicekrateoes.composition.krateo.io -o jsonpath='{.spec.versions[*].name}'`).

## The `CompositionDefinition`

`chart/compositiondefinition.yaml` registers this blueprint with Krateo. It sits beside `Chart.yaml`,
outside `templates/`, so it is packaged but never rendered:

```yaml
apiVersion: core.krateo.io/v1alpha1
kind: CompositionDefinition
metadata:
  name: selfservice-krateo
  namespace: selfservice-krateo-system
spec:
  chart:
    url: oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo
    version: "<published chart version, e.g. 1.2.3>"
```

The file in the chart carries the placeholder `CHART_VERSION` there, and the namespace
`selfservice-krateo-system` must exist. `spec.chart.version` must be the chart's published version; core-provider pulls that
chart, generates the `SelfserviceKrateo` CRD from it, and its Composition Dynamic
Controller reconciles each `SelfserviceKrateo` CR by helm-installing the chart.

## The `Vcluster` CR the chart emits

For each `SelfserviceKrateo`, the chart renders exactly one `Vcluster` CR
(`composition.krateo.io/v0-37-9`, Kind `Vcluster`). That CRD is generated on the host by
a **separate** `vcluster` CompositionDefinition from loft/vcluster 0.37's own
`values.schema.json` (which must be registered first — [usage](./usage.md)), so the
`Vcluster` CR's `spec` **is** the loft/vcluster values tree. Two things it carries beyond
the static vcluster values:

- `spec.experimental.deploy.vcluster.helm[]` — ordered helm releases installed *inside*
  the virtual cluster: (when SSO federation is active) the CNPG / ESO / Keycloak
  operators, then the child Krateo `installer`, then `child-sso-federation`; otherwise
  just the single `installer` entry. Each entry is `{chart:{name,repo,version},
  release:{name,namespace}, values, timeout}`.
- `spec.experimental.deploy.vcluster.manifests` — a raw manifest string applied inside
  the child: the `krateo-system` Namespace. The tenant `admin-password` Secret is not in it: it is the
  host Secret `<instance>-admin-password`, synced into the child by `sync.fromHost.secrets`
  ([child-admin-password](./child-admin-password.md)).

When SSO federation is active the chart also emits a host-namespace `auth-config`
ConfigMap (the child apiserver's `AuthenticationConfiguration`), mounted onto the
vcluster control-plane pod.

The `Vcluster` CR carries `krateo.io/release-name: <clusterName>` to pin the
loft/vcluster helm release name (so vcluster tags its synced host pods
`vcluster.loft.sh/managed-by=<clusterName>` and the ingress alias-Service selectors
resolve).

## The per-tenant edge (`templates/ingress.yaml`)

Rendered only when `childKrateo.ingress.domain` is set:

| kind | apiVersion | role |
|---|---|---|
| `Certificate` | `cert-manager.io/v1` | `<tenant>.<domain>` + wildcard, via the `clusterIssuer` |
| `Gateway` | `gateway.networking.k8s.io/v1` | HTTPS listeners for apex + wildcard, TLS terminate |
| `Service` (alias, ×N) | `v1` | ClusterIP selecting the tenant's synced pods (`app.kubernetes.io/name` + `vcluster.loft.sh/managed-by`) |
| `HTTPRoute` (×N) | `gateway.networking.k8s.io/v1` | one per browser-facing component, each at its own hostname: frontend, authn, snowplow, sse always; `agent` when agents are on; keycloak, keystone, horizon, sso-bridge, skyline with SSO federation; keystone and horizon only with `openstackSso`; the voice UI is a path on the portal host |
| `AgentgatewayPolicy` | `agentgateway.dev/v1alpha1` | only when the platform sets an HSTS max-age above 0 and the cluster serves this API (otherwise the render fails and says so) |

The keystone/horizon/sso-bridge/skyline routes add a `RequestHeaderModifier` stamping
`X-Forwarded-Proto: https` so those apps build correct `https://` self-URLs behind the
TLS-terminating edge.
