---
type: Architecture
title: krateo-selfservice-blueprint — overview
description: What the blueprint does and how it is built — the zero-Job vcluster substrate, the child-installer catalog registration, the one-namespace-per-tenant rule, and the k3k → vcluster migration.
resource: oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo
tags: [blueprint, vcluster, architecture, openstack, multitenancy]
timestamp: 2026-08-11T00:00:00Z
---

# Overview

krateo-selfservice-blueprint hands a tenant admin their **own** Krateo. From a single
`SelfserviceKrateo` CR it provisions an isolated child Krateo inside a vcluster virtual
cluster, seeds the tenant admin, and pre-registers the OpenStack catalog blueprint —
so the admin can log into their own portal and self-serve an OpenStack install without
touching (or being able to see) the host platform.

Two design decisions define it.

**Everything is declarative — no Jobs, no images of ours.** The chart renders one
`Vcluster` CR (`composition.krateo.io`, Kind `Vcluster`); the child Krateo install and
the tenant credential ride vcluster's own init stage. There is nothing here to build
and nothing to schedule as a Job — the constraint that shaped the whole design (a
Krateo composition's Composition Dynamic Controller cannot get/delete hook Jobs, and
the chart ships no image).

**One child per namespace — structurally, not by convention.** A `SelfserviceKrateo`
CR renders into its own namespace, and a Service only selects pods in its own
namespace, so putting each child in a per-tenant namespace makes the parent/child
collision impossible rather than relying on label uniqueness between two installs of
the same chart.

## What the chart renders

`helm template` produces one always-present document plus an optional edge block
(`chart/templates/`):

| manifest | kind | role |
|---|---|---|
| `vcluster.yaml` | `Vcluster` (`composition.krateo.io/v0-37-9`) | the whole substrate: its `spec` **is** the loft/vcluster values tree, plus `spec.experimental.deploy.vcluster.{helm,manifests}` carrying the child installer and the tenant-admin Secret |
| `ingress.yaml` | `Gateway` + `HTTPRoute`s + alias `Service`s + `Certificate` | the per-tenant HTTPS edge — rendered **only** when `childKrateo.ingress.domain` is set |

The `Vcluster` CR's own Composition Dynamic Controller helm-installs loft/vcluster from
that spec; vcluster's syncer runs the child control plane and schedules child pods onto
the host node(s).

## The zero-Job seeding path

Per-tenant seeding rides vcluster's init stage, so nothing here needs a Job:

- `spec.experimental.deploy.vcluster.helm[]` installs the **child Krateo installer**
  chart *inside* the virtual cluster, with `installDefinitions: true` and
  `bootstrap.coreProvider.enabled: true` so the child self-bootstraps core-provider.
  Its `.Values.components[]` appends OpenStack and krateo-auth-basic as
  `registerOnly: true` + `tier: catalog` — each CompositionDefinition is registered and
  its CRD served, but no Composition is auto-emitted. The node-level OTel agent
  (`otel-collector-daemonset`) is demoted to `registerOnly` too — its hostPorts are
  node-global and vcluster schedules child pods onto host nodes where the parent's
  agent already holds them.
- `spec.experimental.deploy.vcluster.manifests` applies the `krateo-system` namespace.
  The child portal always creates a cluster-admin User named `admin` and **reuses** an
  existing `admin-password` Secret, so that exact Secret makes the portal's built-in
  admin the tenant admin. It is synced into the child from the host Secret
  `<instance>-admin-password` (`sync.fromHost.secrets`), which External Secrets generates
  in the tenant's namespace: no value of the chart and no field of the composition holds
  it ([child-admin-password](./child-admin-password.md)). The login username is always
  `admin`; `childAdmin.username` is retained for records.

## The substrate: k3k → vcluster (0.2.0)

Up to 0.1.x the substrate was **k3k**. On GKE with Dataplane V2 / Cilium, k3k shared
mode was fundamentally broken: child coredns came up `0/1`, DNS connection-refused, and
the nested apiserver ClusterIP was unroutable. GKE ≥ 1.36's MultiCIDR allocator also
changed the "invalid ClusterIP" error text that k3k parsed to auto-detect the host
service CIDR, so the nested k3s fell back to `10.43.0.0/16` and every child ClusterIP
became unroutable.

**0.2.0 migrated to loft/vcluster**, whose syncer resolves all of it: child pods run on
real host nodes, and vcluster does not need to infer the host CIDR. The entire k3k CIDR
/ `tlsSANs` / `mirrorHostNodes` / node-ipam / audit-secret machinery is gone. The k3k
gotchas are kept in [log](./log.md) for the reasoning, not as evidence for the shipping
chart.

## The child is the same product

The child installer is pulled from the **same installer lineage as the parent
platform** (`oci://ghcr.io/krateo-platformops/charts`, chart `installer`), so a child
Krateo is not a different product from the host that provisioned it. This chart only
ever **appends** the two `registerOnly` catalog blueprints and never references a core
installer component by name — which is precisely what `.Values.components` permits, so
the two lineages naming their core components differently cannot bite.

The child installer must be **≥ 0.3.25**: that is the release where `.Values.components`
began honouring `registerOnly` and `tier` for a *pinned* component. Before it, only the
version was read and the catalog registration was silently ignored.

## Optional per-tenant edge and SSO federation

Two features activate only when `childKrateo.ingress.domain` is set:

- **Per-tenant ingress (`templates/ingress.yaml`)** — a Gateway API edge
  (`gatewayClassName` default `agentgateway`) with HTTPS listeners for
  `<tenant>.<domain>` and its wildcard, stable alias Services in front of vcluster's
  synced pods, one HTTPRoute per browser-facing component, and a cert-manager
  Certificate (ACME DNS-01 via `childKrateo.ingress.clusterIssuer`). The child
  frontend's `config.json` backend URLs are pinned to these per-tenant HTTPS hostnames.
- **SSO federation (`childKrateo.ssoFederation`, active with a non-empty domain)** —
  folds the `child-sso-federation` chart (Keycloak IdP + Keystone OIDC + Horizon WebSSO
  + basic-auth token-bridge) and its prereq operators (CloudNativePG, External Secrets,
  Keycloak Operator) into the vcluster init as ordered extra helm releases, and merges a
  per-tenant `AuthenticationConfiguration` (step-up MFA) onto the child apiserver. Every
  host and the OIDC issuer derive from `<instanceName>.<ingress.domain>`, so there are
  no new form fields.

The generated CRD and both of these surfaces are specified in [api](./api.md); every
knob is in [configuration](./configuration.md).

## Version-pinning invariant

core-provider names the generated `Vcluster` CRD version after the **chart version** of
the registered `vcluster` CompositionDefinition. `templates/vcluster.yaml` emits
`composition.krateo.io/v0-37-9`, so the `vcluster` CompositionDefinition on the host
**must be registered at exactly chart version `0.37.9`**. Registering `0.37.10` yields
`v0-37-10`, which the rendered CR does not match — the CR is rejected and nothing tells
you why the child never appears. Bumping the vcluster chart means bumping the
`apiVersion` in `templates/vcluster.yaml` in the same change ([usage](./usage.md)).
