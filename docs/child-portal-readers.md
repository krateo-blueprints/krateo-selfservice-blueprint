---
type: Configuration
title: Readers of a tenant's own portal
description: Accounts that may sign in at one tenant's own portal and only read there; the platform key, what the chart renders, what a reader sees, and why the platform's own portal refuses them.
resource: oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo
tags: [sso, keycloak, rbac, portal, readers]
timestamp: 2026-12-22T00:00:00Z
---

# Readers of a tenant's own portal

A tenant can have accounts that read its portal and nothing else: an auditor, a colleague, a monitoring job. Today the one group that
may sign in at a tenant's portal is also its administrator (`child:<owner>.<instance>:member`, cluster-admin inside the child). The
readers are a second group with no write right.

The platform decides, not the tenant: the platform key `parent-sso-readers` in `krateo-system/selfservice-platform`
(see [configuration.md](configuration.md)), `<owner>.<instance>=<username>`, comma-separated. There is no composition value, so a tenant
cannot give itself a reader. Needs parent SSO (`parent-sso-enabled`).

## What is rendered, for a tenant that has an entry

On the platform, in the tenant's host namespace (`parent-sso.yaml`):

- a Keycloak group `child:<owner>.<instance>:reader`, a top-level group in the same realm as the member group;
- one `GroupMembership` per listed username (identity-lifecycle, the same hook as the owner's membership). The account itself is not
  made here: it lives in the realm, and a membership for an account that does not exist yet waits until it does.

Inside the child (`child-parent-sso`, one release with the OIDCConfig):

- the OIDCConfig admits the reader group (`allowedGroups`: member and reader); `adminGroups` is unchanged, so a reader is never an admin;
- a ClusterRole `parent-sso-reader` of the chart's own and a ClusterRoleBinding `parent-sso-readers` to it. The role lists its
  resources one by one with the verbs `get`, `list`, `watch`. There is no `*`, no Secret, no exec, no logs, no proxy, nothing that
  writes, and none of the cluster's `view`, `edit` or `admin` (those grow with every CRD; this list does not). The compositions
  themselves (`composition.krateo.io`) are not in it: a composition's spec holds what its tenant typed, which can include a
  password. `hack/check-reader-role.py` fails CI on a Secret, a `*` or any other verb, and `child-parent-sso/tests/reader_role_test.yaml` pins the whole list;
- in the child installer's componentValues, `readerGroups` for the portal shell and for exactly these pages: dashboard, compositions,
  marketplace, blueprints, observability, incidents, alerts, audit. Not settings, onboarding, reviews, builders, access requests or the
  service desk. The list is the child's `admins`, the member group and the reader group. A page needs three grants for a reader (the
  shell floor, the page's own `readerGroups`, and the reads its RESTActions make as the caller); the three are these.

Nothing is rendered without an entry: the platform key absent, empty, or naming only other tenants leaves the render as it was
(`chart/tests/parent_sso_readers_absent_test.yaml`, `..._other_tenant_test.yaml`).

## The platform's own portal refuses a reader

The platform's authn lists the groups it admits (on OVH `/admins`, `/devs`, `/sre`, `/tenants`). An account that is only in
`child:<owner>.<instance>:reader` is refused there with `GroupNotAllowed`. That is intended: the account reads one tenant and has no
namespace, trial or tenant on the platform (tenant onboarding acts only on sessions in `tenants`). Do not add the reader group to the
platform's `allowedGroups`.

## What a reader sees

The pages whose data the role reaches show it; the others render and refuse the part they cannot read. Which is which, as measured in
a real child: see the measurement section below once it has been filled in. The compositions page lists no composition: compositions
are not readable (above).

## Upgrading a tenant

Setting the key for a tenant changes that tenant's Installer values and the `parent-sso` release, so its control plane restarts once
(about a minute; etcd and data untouched), the same restart every selfservice upgrade of a tenant causes. Removing the entry reverses it
the same way: the reader group stops being admitted at the next restart of that release. The Keycloak group and the memberships are
deleted with their objects.
