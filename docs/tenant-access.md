---
type: Decision
title: Tenant access (read the resources a tenant's composition manages)
description: How a tenant reads, in its own namespace only, the resources its SelfserviceKrateo composition manages, so the portal Relations graph renders; Secrets are never readable.
tags: [security, rbac, tenant, c2, portal]
timestamp: 2026-10-29T00:00:00Z
---

# Tenant access

## Why

The portal's composition **Relations** graph fetches each managed resource **as the
tenant**. A tenant could read its `SelfserviceKrateo` but none of what it manages, so
the graph was empty (saas#8).

## How

The `tenant-access` chart (in this repo, published as
`oci://ghcr.io/krateo-blueprints/charts/tenant-access`) is a **platform singleton**,
installed once on the parent. It renders one ClusterRole,
`krateo-capability-selfservice-resources-read`. That role is an **unbound rule
template**: this chart never binds it.

- It is a `krateo-capability-roles` capability. Its `rbac.krateo.io/aggregate-to-tenant-reader`
  label folds its rules into the aggregating role `krateo-role-tenant-reader`.
- `krateo-capability-roles` generates one **namespaced RoleBinding** to that role in
  each tenant namespace, for `User:<tenant>`, through a Kyverno GeneratingPolicy.
- A RoleBinding that references a ClusterRole grants its rules **in that namespace
  only**. A tenant gets no ClusterRoleBinding, so it can never read another tenant's
  namespace or anything cluster-wide.

It grants `get`/`list`/`watch` (fixed by the chart) on the kinds a `SelfserviceKrateo`
manages in the tenant namespace:

| API group | Resources |
|---|---|
| core | services, pods, events |
| cert-manager.io | certificates |
| gateway.networking.k8s.io | gateways, httproutes |
| networking.k8s.io | networkpolicies |
| observability.krateo.io | alerts, incidents |
| audit.krateo.io | auditrecords |

- **events** are the core `events` only (not `events.k8s.io`), so a tenant can see why a
  pod or route of its composition is not ready.
- **vclusters** (`composition.krateo.io`) are already readable through the onboarding
  Role.
- **Secrets are never granted.** A tenant namespace holds the TLS private key, the
  child cluster credentials and the admin password (`<instance>-admin-password`). Two layers enforce this:
  - this chart's values schema rejects Secrets and wildcards;
  - the tenant reader guard (a Kyverno ValidatingPolicy in `krateo-capability-roles`)
    denies any role aggregated into the tenant reader that grants Secrets, wildcards,
    or anything but read.

When the blueprint starts managing a new kind in the tenant namespace, add it to
`capability.rules` here.

## Install

Requires `krateo-capability-roles` 0.4.0 or later, and Kyverno 3.9.2 installed with
`policies/kyverno/kyverno-values.yaml` (krateo-platformops/saas).

```sh
helm install tenant-access oci://ghcr.io/krateo-blueprints/charts/tenant-access --version <tag>
```

## Verified

On kind with Kyverno v1.19.2, the tenant reader policies and this chart installed:

- The guard admitted the capability.
- A labeled tenant namespace got `RoleBinding/krateo-tenant-reader` for its user.
- SubjectAccessReviews for that user returned `true` for `list` on every kind above in
  its own namespace, and `false` in another namespace.
- Secrets returned `false`, and so did creating a Service.

`hack/kind-live.sh` renders the chart on a throw-away kind cluster and asks the API server what a
tenant user may do (the tenant reader aggregating role and the per-namespace RoleBinding are
stand-ins for what `krateo-capability-roles` generates): list/get pods in its own namespace
is allowed; pods in another tenant's namespace, cluster-wide pods, Secrets, `pods/log`,
`pods/exec` and deleting pods are not.

`tests/capability_test.yaml` (helm-unittest, run in CI) covers the following:

- the role is unbound and has no `aggregationRule`;
- it grants exactly these kinds, with read verbs only;
- the schema rejects Secrets and wildcards.
