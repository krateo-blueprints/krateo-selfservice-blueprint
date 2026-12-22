---
type: Configuration
title: OpenStack sign-in through the platform's own Keycloak
description: One dedicated tenant signs in to OpenStack at the platform's Keycloak instead of one of its own; what the chart renders, the network rules it relies on, what to check on the first real tenant.
resource: oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo
tags: [openstack, sso, keycloak, networkpolicy]
timestamp: 2026-12-22T00:00:00Z
---

# OpenStack sign-in through the platform's own Keycloak

Switch: `childKrateo.openstackSso.enabled` (tenant, default false) and the platform key `openstack-sso-tenants` (the tenants that may,
`<owner>.<instance>`; absent or empty: nobody). Needs `parent-sso-enabled`. A tenant that enables it without being listed, or on a platform
without parent SSO, fails the render. `childKrateo.openstackSso.project` is the Keystone project (default the instance name).

For a listed tenant:

- the parent realm gets a second public client `child-<owner>.<instance>-os` (PKCE S256, no secret, redirect URI Keystone's, back-channel
  logout URL Horizon's, the tenant's own group in the groups claim) next to the portal's client (`parent-sso.yaml`);
- the `sso-federation` release is child-sso-federation in `identityProvider.mode: external` (issuer = the platform's, client, group).
  The chart refuses a pin older than 0.3.0, the first release with that mode. `moduleSessionSeconds` and `jwksUri` are not tenant
  settings: the release keeps its defaults (60 s; the key set derived from the issuer, which is Keycloak);
- the child runs no Keycloak, database operator, step-up bootstrap or basic-auth bridge for OpenStack, and the tenant's edge routes only
  `keystone.<host>` and `horizon.<host>`.

## The mode is set at creation

A tenant keeps the sign-in mode it was created with. `childKrateo.openstackSso.enabled` can't be switched on an existing tenant, in either direction: the API server refuses the change (a transition rule on the instance's schema, the same kind as the one for `datastore`) with a message that names the key. The reason is that the tenant's OpenStack object is applied once, when it is created, and is never patched afterwards, and the mode (the platform's Keycloak, or a Keycloak of its own) is part of it. Switching `enabled` off would also start the own-Keycloak federation beside an object that still trusts the platform's issuer, whose client for it would be gone, so OpenStack sign-in would stop.

- An instance that predates the feature has no key. An absent key counts as `false`, so writing `false` is accepted and `true` is refused.
- Writing the same value again, and an ordinary update that does not touch the key, are accepted.
- The rule cannot see whether a federation exists, so it also refuses switching on for a tenant that has no federation. The way to change the mode is a new instance, in either direction.
- Deleting an instance is not an update and stays possible.
- Taking the tenant off the platform's list (`openstack-sso-tenants`) while `enabled` is still `true` is refused by the render, naming the key. Delete the instance first, then edit the list.
- `childKrateo.openstackSso.project` can't change while `enabled` is `true`: the API server refuses it, naming the key. The project is written into the tenant's Keystone project and the sign-in mapping at every reconcile, and a change has not been proven on a tenant that already has users (the likely result is a second project, with the users mapped to it and the first one's resources left behind). What counts is the effective project: the key, or the instance name when it is absent. So leaving the key out and setting it to the instance name are the same, in either direction. While `enabled` is `false` nothing uses the project and it can change. This is not a statement that a change is impossible, only that it is unproven; the rule can be relaxed once it has been tried.

## Who gets in, and for how long

Everyone in the tenant's own group at the platform's Keycloak (`child:<owner>.<instance>:member`) gets an OpenStack account at their first sign-in, with the role `member` in the tenant's project and nothing more: nobody gets an administrator role in OpenStack this way. After someone is removed from the group their access ends within one hour plus one minute at most (the Keystone token's life, 3600 s, plus the Apache module's own session, 60 s), and at once when their session at Keycloak is ended and Keycloak's logout reaches Horizon (details in child-sso-federation's README, "Signing out everywhere").

## Network rules (tenantIsolation, `networkpolicy.yaml`)

The feature adds no rule and no policy: a tenant with an edge has the same two policies (`tenant-isolation`, `<cluster>-edge-ingress`) with
or without it (`openstack_sso_network_test.yaml`). It relies on these:

| flow | rule |
|---|---|
| Keycloak (a parent pod) calls Horizon's back-channel logout URL by its public name, through the tenant's edge on 443 | `<cluster>-edge-ingress`: TCP 443 from anywhere, to the edge gateway's pods only (label `gateway-name`, and `vcluster.loft.sh/managed-by` absent). From the gateway the proxy reaches Horizon (and Keystone) as pods of the same namespace, admitted by the first ingress rule of `tenant-isolation` (the tenant's own pods) |
| Keystone and Horizon call Keycloak by its public name on 443 (discovery, token, key set) | `tenant-isolation` egress: the internet, TCP 443 only, minus the pod, service and node ranges |
| the same, where the balancer's address is short-circuited to the gateway pods (the call then looks like pod to pod) | `tenant-isolation` egress: the parent gateway pods (`tenantIsolation.parentGateway`: namespace and gateway names), every port, selected for EVERY pod of the tenant. The portal's sign-in uses the same rule |

The API server rule is not needed: Keystone and Horizon are synced pods, and where the API server is allowed only by port, that is for
platform pods. Keycloak's call needs nothing from the network of the platform's namespace for the inbound side, because it ends at the edge.

Limit of that reading, for the first real tenant: the egress rule for the parent gateway pods covers Keycloak only if its route hangs
off one of the listed gateways (`krateo-gateway`, `krateo-agent-gateway`, `krateo-agent-gateway-platform`).

## What the sign-in proof ran, and what a tenant gets

The proof of the sign-in (in the child-sso-federation repository) runs Keystone and Horizon from the charts of the OpenStack blueprint, rendered for the Openstack object that the federation chart builds. A tenant gets the same charts through the platform. Compared:

| what | proof | tenant | same |
|---|---|---|---|
| OpenStack umbrella version | the blueprint at one commit, one documentation commit after tag 0.3.77 | `childKrateo.openstack.version`, 0.3.77 | yes for Keystone, Horizon, the umbrella, the cache and the database charts (diffed); the proof's checkout differs by one helper file of the compute and network agents, which this tenant does not install |
| Keystone image | `keystone-oidc:2026.1-ubuntu_noble-0.2.0`, by digest | the image the pinned federation chart names (`keystoneImage` is empty in the profile), the same one | yes |
| Horizon image | `horizon:2026.1-ubuntu_noble-20261117`, by digest | the same tag from the umbrella's Horizon chart, without a digest | same today (the tag resolves to the proof's digest); a tag can move |
| Back-channel logout receiver | the Horizon chart's | the same chart, switched on by the federation chart's Openstack object | yes |
| Keystone chart and Apache settings | rendered from the same chart | the same chart | yes, except the overlays listed in the federation README |
| Operators | keystone 0.5.0, neutron 0.4.1 (pinned by the federation chart) | the same pins | same pins; the proof starts no operator and Neutron is never run |
| Platform values (hosts, issuer, client, group, interface, MTU) | set by the proof from the same names | set by the platform from its keys | not compared byte for byte |
| Installer, core-provider and other component pins | not part of the proof | as pinned by their owners | not covered |

Not covered by the proof and checked on the first real tenant: the umbrella's mapping from the Openstack object to the Keystone and Horizon values, the real HTTPS route from Keycloak to Horizon, a sign-out started at the portal, and two Keystone pods with a shared cache.

## To check on the first real tenant

1. child-sso-federation's mapping from its Openstack object to the Keystone and Horizon charts (see that repository's README).
2. Keycloak's back-channel call reaches Horizon through the tenant's edge on 443 (the ingress row above), and the signed-in user's
   sign-out at the portal ends the Horizon session.
3. Keystone and Horizon reach Keycloak by its public name (both egress rows), including on a cluster that short-circuits the balancer.
4. The second client appears in the parent realm with the right redirect URI and logout URL and nothing else changes in it.
5. Own-Keycloak tenants are unchanged on a platform that also lists a tenant for this feature.
