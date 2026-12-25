# krateo-selfservice-blueprint

## What is this

A Krateo blueprint (kind `SelfserviceKrateo`, group `composition.krateo.io`, registered with a `core.krateo.io/v1alpha1` `CompositionDefinition`) that provisions an
**isolated child Krateo** inside a [loft/vcluster](https://github.com/loft-sh/vcluster)
virtual cluster, seeds a **per-tenant admin user** into that child, and pre-registers the
**OpenStack catalog blueprint** so the tenant admin can self-serve an OpenStack install
from their own portal.

The whole virtual control plane and its seeding are declarative — **no Jobs, no container
images of our own**. The chart renders a single `Vcluster` CR (`composition.krateo.io`);
its Composition Dynamic Controller helm-installs loft/vcluster, and the child Krateo
install plus tenant seeding ride vcluster's own init stage
(`spec.experimental.deploy.vcluster.{helm,manifests}`).

Published to `oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo`.

> **Substrate migration (0.2.0):** moved from k3k to vcluster. k3k shared mode on GKE
> Dataplane V2 / Cilium was fundamentally broken (child coredns `0/1`, DNS
> connection-refused, nested apiserver ClusterIP unroutable); vcluster's syncer resolves
> all of it. The k3k CIDR / tlsSANs / mirrorHostNodes / audit-secret machinery is gone.
> See [docs/overview.md](docs/overview.md) and [docs/log.md](docs/log.md).

## Install

### 1. Register the `vcluster` CompositionDefinition (REQUIRED, on the host)

This chart renders a `Vcluster` CR. That Kind only exists once loft/vcluster's own chart
is registered on the host — **at exactly chart version `0.37.9`** (core-provider names the
generated CRD version after the chart version, and the chart emits
`composition.krateo.io/v0-37-9`):

```yaml
apiVersion: core.krateo.io/v1alpha1
kind: CompositionDefinition
metadata:
  name: vcluster
  namespace: krateo-system
spec:
  chart:
    url: https://charts.loft.sh
    repo: vcluster
    version: "0.37.9"
```

### 2. Register this blueprint

The namespace must exist (`kubectl create namespace selfservice-krateo-system`), and `version`
must be a published chart version (the file `chart/compositiondefinition.yaml` carries the
placeholder `CHART_VERSION`). The CRD is then served as kind `SelfserviceKrateo`, plural
`selfservicekrateoes`, at `composition.krateo.io/v<chart version with dots replaced by dashes>`
([docs/usage.md](docs/usage.md)).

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

The **host** cluster must be k8s ≥ 1.36 (the installer's `MutatingAdmissionPolicy`); the
virtual control plane must be ≥ 1.34. Full prerequisites: [docs/usage.md](docs/usage.md).

### After removal

After removal one Lease named `<version>.<plural>.composition.krateo.io` stays in `krateo-system`; it is an expired lock without any function, and it is reused if the package is installed again (core-provider#1076).

## Configure

The portal form fields (declared in `chart/values.schema.json`):

| Field | Required | Description |
|-------|----------|-------------|
| `instanceName` | yes | Name of this instance; derives the `Vcluster` CR name and child release names. |
| `childAdmin.username` | yes, unless parent SSO is on | Login username, retained for records (portal login is always `admin`). |
| `childAdmin.password` | no: deprecated, refused on a new composition | Not an input: the password is generated in the tenant's namespace and synced into the child ([child-admin-password](docs/child-admin-password.md)). With parent SSO on the child admin signs in through the parent Keycloak instead ([configuration](docs/configuration.md#tenants-with-parent-sso)). |
| `childAdmin.displayName` | no | Display name (defaults to username). |
| `datastore` | on create (default `etcd`) | `etcd` is the only value accepted on create; `sqlite` stays valid only on an instance that already has it. Can't be changed later. |
| `openstackScope` | no (`identity`) | Default OpenStack scope offered to the child admin. |

The static substrate/child surface (vcluster resources, the child installer lineage, the
catalog blueprints, per-tenant ingress, SSO federation, and its prereq operators) is in
`chart/values.yaml` and fully documented in
[docs/configuration.md](docs/configuration.md). Notable knobs:

- **Platform-wide settings are not part of the composition.** The vcluster substrate, the child installer lineage
  (it must match the parent's installer and be **≥ 0.3.25**), the catalog blueprints, the operators, exposure, nodes, the
  gated actions and the rest (the list is in [docs/child-platform-profile.md](docs/child-platform-profile.md)) are the spec
  of the cluster-scoped `ChildPlatformProfile` named `default`, shipped by the `child-platform-profile` chart (its CRD by `child-platform-profile-crd`, deployed first). The
  blueprint reads it with `lookup` and **fails to render without it**; its schema holds tenant inputs only, so the portal
  form cannot send a platform key.
- **Per-deployment fields are ignored on a platform.** `tenantIsolation`,
  `childKrateo.ingress.*` and the agents broker URL, client key, key Secret name, broker
  namespace, plan and registry-pull Secret come from the platform's `selfservice-platform`
  ConfigMap, else the chart default; only a standalone install takes them from the CR.
- `childKrateo.ingress.domain` turns on the per-tenant Gateway API HTTPS edge; SSO
  federation additionally needs `childKrateo.ssoFederation.enabled`.

## Rotating tenant AI keys

A tenant's AI (LLM) client key rotates by itself, with no human step and no Helm release change. An External Secrets `Password` generator and
`ExternalSecret` (`<instanceName>-llm-client-next`, in the tenant's host namespace) make the next key every `llm-key-refresh-interval`
(default `720h`); the chart's reconcile has the gateway accept the new key first, then hands it to the child, and stops accepting the old key
after `llm-key-grace-window` (default `24h`). The key the child holds is never refused. Both settings are keys of
`krateo-system/selfservice-platform` (a standalone install uses `childKrateo.agents.keyRotation`).

To rotate one tenant now (for example, its key was exposed), annotate its ExternalSecret; the new key is generated at once and adopted over the next reconciles:

    kubectl -n <tenant-namespace> annotate externalsecret <instanceName>-llm-client-next force-sync="$(date +%s)" --overwrite

Set `llm-key-grace-window` to `0` to refuse the old key at the reconcile after the child moves. Requires External Secrets (v2.x) in the host cluster.
Details, ownership, upgrade sequence and recovery: [docs/llm-key-rotation.md](docs/llm-key-rotation.md).

## Examples

- [examples/tenant-krateo](examples/tenant-krateo/README.md) — a namespace-scoped
  `SelfserviceKrateo` CR provisioning one child Krateo with a tenant admin and the
  pre-registered OpenStack catalog, plus a variant with per-tenant ingress + SSO.

**One child per namespace.** Never create a `SelfserviceKrateo` in `krateo-system`: a
composition renders into its CR's namespace, so a shared namespace makes the child's
synced pods join the parent's Service Endpoints and break the parent's reconcile
([docs/usage.md](docs/usage.md)).

## Docs

- [docs/index.md](docs/index.md) — the doc bundle map.
- [docs/overview.md](docs/overview.md) — the design and the k3k → vcluster migration.
- [docs/usage.md](docs/usage.md) — prerequisites, registration, provisioning a child.
- [docs/configuration.md](docs/configuration.md) — the whole config surface.
- [docs/etcd-backup.md](docs/etcd-backup.md) — snapshots and restore of an etcd child.
- [docs/backup-copy.md](docs/backup-copy.md) — the write-once S3 to S3 backup copier.
- [docs/api.md](docs/api.md) — the `SelfserviceKrateo` CRD, the `CompositionDefinition`,
  and the emitted `Vcluster` CR.
- [docs/examples.md](docs/examples.md) — the runnable examples.
- [docs/release.md](docs/release.md) — how a tag ships the chart.
- [docs/log.md](docs/log.md) — curated history.
- [docs/llms.txt](docs/llms.txt) — the version-pinned LLM doc index.

## Develop & release

The chart lives under `chart/`; `chart/compositiondefinition.yaml` is this component's own
registration. `.github/workflows/lint.yaml` runs `helm lint`, a two-render determinism
gate, a hook-free gate, a zero-Job gate, and assertions that the `Vcluster` CR renders
with its `experimental.deploy` payload (child installer, tenant-admin
`KrateoAuthBasic`/`admin-password`, `registerOnly` catalog blueprints), plus the shared
`lint-docs` check over `docs/**` and `README.md`.

Release with one plain-semver tag (`X.Y.Z`, no `v` prefix): `release.yaml` calls the shared `release-oci`
workflow, which stamps the `CHART_VERSION` placeholders from the tag, pushes every chart to
`oci://ghcr.io/krateo-blueprints/charts/<name>:X.Y.Z`, and publishes `selfservice-krateo`,
`selfservice-status`, `child-parent-sso` and `child-platform-status` to the Marketplace index with the same bytes. Full
procedure: [docs/release.md](docs/release.md).
