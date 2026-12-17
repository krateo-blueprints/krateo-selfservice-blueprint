---
type: Example
title: tenant-krateo — provision a child Krateo
description: A namespace-scoped SelfServiceKrateo CR that provisions one isolated child Krateo in a vcluster with a tenant admin and the pre-registered OpenStack catalog, plus the ingress/SSO variant.
resource: oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo
tags: [example, selfservice, vcluster, openstack]
timestamp: 2026-08-11T00:00:00Z
---

# tenant-krateo

Two ready-to-apply `SelfServiceKrateo` CRs, each in its **own namespace** — the one rule
that matters most here (see below).

- [`selfservicekrateo.yaml`](./selfservicekrateo.yaml) — the minimal child: a tenant
  admin and the pre-registered OpenStack catalog, on the substrate-only profile (no
  external domain, browser-facing Services exposed as `LoadBalancer`).
- [`selfservicekrateo-ingress.yaml`](./selfservicekrateo-ingress.yaml) — the same child
  with `childKrateo.ingress.domain` set, which turns on both the per-tenant Gateway API
  HTTPS edge (`<instanceName>.<domain>`) and full SSO federation.

## Prerequisites

The `vcluster` CompositionDefinition must be registered on the host at chart version
**exactly `0.36.0`**, and this blueprint's own `CompositionDefinition` applied — see
[usage](../../docs/usage.md). The host cluster must be k8s ≥ 1.36.

## Apply

```console
$ kubectl apply -f selfservicekrateo.yaml
```

This creates the `tenant-a` namespace and a `SelfServiceKrateo` CR in it. core-provider's
Composition Dynamic Controller helm-installs the chart, which renders a `Vcluster` CR;
vcluster then brings up the child control plane and, via its init stage, installs the
child Krateo installer. The child's `admin-password` Secret is synced from the host Secret
`tenant-a-admin-password` that External Secrets generates in the `tenant-a` namespace; no
composition holds the password (`childAdmin.password` is refused). Log into the child portal
as **`admin`** with the password the platform operator hands over from that Secret, see
[docs/child-admin-password.md](../../docs/child-admin-password.md).

## One child per namespace — do not skip this

Both CRs create their own namespace deliberately. Never create a `SelfServiceKrateo` in
the platform's `krateo-system`: a composition renders into its CR's namespace, so the
child's synced pods would join the **parent's** Service Endpoints (parent and child run
the same charts under the same release name and carry identical pod labels), breaking the
parent's ability to reconcile itself while the site still serves traffic. A per-tenant
namespace makes the collision structurally impossible.

## Reachable variant

```console
$ kubectl apply -f selfservicekrateo-ingress.yaml
```

Replace `example.com` with your real domain and `letsencrypt-staging` with a real
cert-manager ClusterIssuer. The child becomes reachable at `tenant-b.example.com` with a
per-tenant certificate, and the SSO stack (Keycloak + Keystone OIDC + Horizon WebSSO)
comes up federated. See [configuration](../../docs/configuration.md) for every ingress
and SSO knob.
