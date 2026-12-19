---
type: Usage
title: krateo-selfservice-blueprint — usage
description: How to provision a child Krateo — register the vcluster CompositionDefinition, register this blueprint, then create a SelfServiceKrateo CR in a per-tenant namespace.
resource: oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo
tags: [usage, vcluster, compositiondefinition, install]
timestamp: 2026-11-08T00:00:00Z
---

# Usage

## Prerequisites

### The `vcluster` CompositionDefinition (REQUIRED, on the host)

This chart renders a `Vcluster` CR (`composition.krateo.io`). That Kind only exists once
loft/vcluster's own chart is registered as a `CompositionDefinition` on the host, so
core-provider can generate the CRD from its `values.schema.json`. Register it once,
before installing any child:

```yaml
apiVersion: core.krateo.io/v1alpha1
kind: CompositionDefinition
metadata:
  name: vcluster
  namespace: krateo-system
spec:
  chart:
    url: https://charts.loft.sh   # classic Helm repo, not OCI
    repo: vcluster
    version: "0.37.9"
```

**The version must be exactly `0.37.9`.** core-provider names the generated CRD version
after the chart version, and `templates/vcluster.yaml` emits
`composition.krateo.io/v0-37-9`. Registering `0.37.10` yields `v0-37-10`, which the
rendered CR does not match — the CR is silently rejected. If you bump the vcluster
chart, bump the `apiVersion` in `templates/vcluster.yaml` in the same change.

### Kubernetes versions

- **Host cluster ≥ 1.36.** The installer's `krateo-composition-version` policy is a GA
  `admissionregistration.k8s.io/v1` `MutatingAdmissionPolicy`, which needs k8s ≥ 1.36
  (validated on `1.36.2-gke.1346000`).
- **Virtual control plane ≥ 1.34.** `MutatingAdmissionPolicy` was GA'd in 1.34;
  vcluster's default k3s satisfies this. On an older one the child installer's bootstrap
  `helm install` fails with `no matches for kind "MutatingAdmissionPolicy"`.

No host-CIDR configuration is needed — vcluster's syncer does not infer the host CIDR,
so the whole `k3k.serviceCIDR` class of failure is gone.

## Register this blueprint

Apply the `CompositionDefinition` (`chart/compositiondefinition.yaml`) so the host serves the `SelfServiceKrateo`
CRD:

```yaml
apiVersion: core.krateo.io/v1alpha1
kind: CompositionDefinition
metadata:
  name: selfservice-krateo
  namespace: selfservice-krateo-system
spec:
  chart:
    url: oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo
    version: "0.2.6"
```

## Provision a child — one per namespace

Create the `SelfServiceKrateo` CR in a **per-tenant namespace**, never in the platform's
`krateo-system`:

```bash
kubectl create namespace tenant-a
kubectl apply -n tenant-a -f - <<'EOF'
apiVersion: composition.krateo.io/v0-2-6
kind: SelfServiceKrateo
metadata:
  name: tenant-a
  namespace: tenant-a
spec:
  instanceName: tenant-a
  childAdmin:
    username: tenant-a
EOF
```

**This is not tidiness — sharing `krateo-system` silently breaks the parent.** A Krateo
composition renders into its CR's namespace, so a CR in `krateo-system` puts the
`Vcluster` there, and vcluster then syncs the child's workloads into the platform's own
namespace. Parent and child run the same charts under the same release name, so their
pods carry identical labels — and a Service selects any matching pod in its namespace.
The child's pods are added to the **parent's** Service Endpoints, and roughly half the
parent's chart-inspector requests get answered by a pod that knows nothing about the
parent's compositions:

```
generating RBAC using chart-inspector: unexpected status code: 500 -
{"message":"the server could not find the requested resource","code":500}
```

All the parent's edge compositions go `Ready=False` while the site keeps serving traffic
(running workloads never call chart-inspector), so the platform *looks* healthy while
being unable to reconcile itself. A per-tenant namespace makes the collision
structurally impossible. Nothing in the chart needs changing for this — every host-side
reference is already `{{ .Release.Namespace }}`.

### The login

The child portal admin login is always **`admin`** — the portal hardcodes the username and reuses the
`admin-password` Secret, which is synced from the host Secret `<instance>-admin-password` that External
Secrets generates ([child-admin-password](./child-admin-password.md)). No composition holds the password.
`childAdmin.username` is retained for records only.

With parent SSO on, the CR holds no password. The owner signs in through the parent Keycloak and
is admin of the child through the instance's group. `admin` remains a break-glass account, and its
password is generated inside the child, readable only from the child's
`krateo-system/admin-password` ([Tenants with parent SSO](./configuration.md#tenants-with-parent-sso)).

## Reach the child

On a cloud host, set `childKrateo.ingress.domain` (and `childKrateo.ingress.clusterIssuer`)
to get a deterministic HTTPS surface at `<instanceName>.<domain>` with a per-tenant
certificate — the blueprint renders the Gateway/HTTPRoutes/Certificate and pins the
frontend `config.json` to those hostnames automatically ([configuration](./configuration.md)).
With an empty `domain`, the child's browser-facing Services are exposed as
`LoadBalancer` and you use the auto-computed LB IP. With a domain, the edge is the only public entry.

## Self-serve OpenStack

Once the child is up, the tenant admin logs into their own portal and clicks **Install
OpenStack** — the blueprint is pre-registered in the child catalog. The recommended
component scope:

```
enabled: [keystone, glance, horizon, nova, neutron, ironic]
```

`openstackScope: full` in the form maps to the compute tier; the child admin makes the
final selection in their own portal.

## Debugging note

vcluster names synced pods after the ORIGINAL pod with a suffix
(`installer-core-provider-chart-inspector-...-tt-<hash>`), not after the child. Grepping
for the tenant name reports a deletion as clean while synced pods survive in
`krateo-system`. Grep for `-tt-` / `-x-` instead.
