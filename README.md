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

## Several tenants inside one customer platform (platform key `child-tenancy-tenants`)

Off by default. For a platform listed in `child-tenancy-tenants` (`<owner>.<instance>`), the customer's own platform holds two Keycloak groups:
`child:<owner>.<instance>:member` and `child:<owner>.<instance>:tenant`. **`member` is the administrators' group of the customer's platform;
ordinary people belong in `tenant`.** Everyone in `tenant` signs in, gets a namespace `tenant-<username>`
of their own with a role, a limit range and a quota, and has no right outside it. See `docs/configuration.md` and `hack/kind-child-tenancy.sh`.

What the key also does to the customer's platform: its authn names each person's session Secret after the exact username (`exactUsernames`, which tenant onboarding
needs to recognise a person), the `tenant` group reads the portal shell, the compositions page, the dashboard and the blueprints page with its create form, and nothing
administrative, and the control plane restarts once. Switching the key off later does not turn exact names off.

The compositions page and the dashboard filter per person, and the create form offers only the namespaces where the person may create that blueprint. The blueprint
records don't filter: once the customer's administrator opens the blueprints in `krateo-catalog` to the group (`readerGroups` of a component), every member reads all
records there in full, with the chart's address and the names of the Secrets a record refers to. What those Secrets contain isn't part of a record.

### Switching it on: runbook

0. **On the main cluster first, before the key.** (a) Install the `tenant-admission` version that carries the label rules (it also refuses the labels the platform
   keeps for itself, on every platform that installs it). (b) Set `tenant-onboarding` `tenantNetworkIsolation.enabled: true`: it generates, for each tenant
   namespace, the one rule that lets a tenant reach its own namespace. Without it a tenant is cut off from its own namespace, and `status.tenantIsolation`
   reports `missingRule`. (c) The key needs full tenant isolation: `tenantIsolation.enabled` and `tenantIsolation.podCIDRs`. Without it the render stops with
   "child-tenancy-tenants needs full tenant isolation (tenantIsolation.enabled and podCIDRs)".
1. List who is in `child:<owner>.<instance>:member` in Keycloak. Everybody in it keeps the administrators' role: confirm each, and move anybody who
   should be an ordinary person into `tenant`, **before** the key is set.
2. Members of `tenant` are managed only by the platform's administrators (in Keycloak); the customer's own administrators cannot add people to either group.
3. Do not strip credentials (authn `expiredCredentials.strip`) while exact names are off; switch exact names on first. This chart never sets it.
4. Set the key and check that it stands in the ConfigMap `selfservice-platform`: on an installation that already exists, a Helm value may not arrive (`docs/configuration.md`, "Platform settings"). Nobody has to sign in again and nothing is deleted: authn restarts once, adds the marks to the existing session Secrets, tenant onboarding then creates one
   namespace for each person in `tenant` who has a session. The owner keeps the administrator right throughout (`member` stays the administrators' group). The control plane
   restarts once.
5. What tenants may create: the platform key `child-tenancy-compositions` (comma-separated plurals of the `composition.krateo.io` group, never `*`, empty by default
   = nothing). Every blueprint added there is checked first for rights beyond the namespace.

### Switching it off: the reverse order

1. Take the platform out of `child-tenancy-tenants` (an empty value is fine). The tenants' group goes, and with it every new sign-in as a tenant. The network rules between
   the tenants stay, and `status.tenantSeparation` says `kept`. Tenant onboarding stays on inside the platform, and the
   tenants' namespaces and workloads stay. Nobody signs in as a tenant after that, but a session that is already open runs until it expires (`child-session-lifetime`).
   To end somebody's access to a team at once, take the person out of it first (`members` of the `Tenant`), then change the key.
2. When the tenants' workloads are gone, copy `status.tenantSeparation.endEntry` into the platform key `child-tenancy-ended`. The status then says `off`.
3. Then set `tenantNetworkIsolation.enabled: false` in `tenant-onboarding` (the generated own-namespace rules stay until their namespaces go; nothing selects them any more).
4. Last, if no other platform needs it, the `tenant-admission` version: the label rules act on every platform that installs it, with or without the key.
