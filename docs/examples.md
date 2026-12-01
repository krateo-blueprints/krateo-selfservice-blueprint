---
type: ExampleIndex
title: krateo-selfservice-blueprint — examples
description: Index of the runnable examples under examples/.
resource: oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo
tags: [examples, selfservice, vcluster]
timestamp: 2026-08-11T00:00:00Z
---

# Examples

- [examples/tenant-krateo](../examples/tenant-krateo/README.md) — a minimal,
  namespace-scoped `SelfServiceKrateo` CR that provisions one child Krateo with a
  tenant admin and the pre-registered OpenStack catalog. It shows the one-child-per-
  namespace rule in practice and the optional per-tenant ingress/SSO block you add for a
  browser-reachable child on a cloud host.
