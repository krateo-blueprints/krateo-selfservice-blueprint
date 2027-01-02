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

## The console asks for a second factor (platform key `openstack-console-requires-acr`)

Unset by default. One platform value, a level of the step-up ladder, drives three things for every tenant that has this sign-in: the OpenStack client's
`minimum.acr.value` in the platform's Keycloak, a `KeycloakClientFlowBinding` that binds the same step-up flow the portal's client has, and the federation
release's `openstack.consoleRequiresAcr`, where Keystone's two browser sign-in locations ask for the level and Horizon accepts only a token. The client
declares every grant it does not use as off (implicit flow, direct-access, service account, device, CIBA). It carries the label
`krateo.io/console-client: "keystone"`, and no scope or mapper beyond the groups mapper. The check is at the sign-in of the console, not in the portal.
The check applies to sign-ins through the console's own sign-in address. Tokens issued by other means, for example to service accounts, are not covered by
this setting. Switching it on restarts Keystone and Horizon and ends the open Horizon sessions once.

**The level must exist in the realm's ladder.** The chart cannot read the realm, so an unknown name is not refused here; Keycloak refuses it when the client
is saved. The ladder is the realm attribute `acr.loa.map`; to see it:
`kubectl -n <namespace> get keycloakrealms.keycloak.ogen.krateo.io <realm> -o jsonpath='{.spec.attributes.acr\.loa\.map}'` (JSON text; it shows what is
declared, so check also Ready=True and status.observedGeneration equal to metadata.generation).

**Needs step-up on for the platform.** A level with `parent-sso-step-up: "false"` is refused. Either set `parent-sso-step-up` to `"true"` or empty
`openstack-console-requires-acr`. A level also needs `parent-sso-step-up-flow-alias`, and it needs the sign-in flow with levels
(`krateo-portal-stepup-levels`); the chart never binds to a flow of its own.

**Release floor.** A level needs `childKrateo.ssoFederation.chart.version` 0.5.3 or later, the first child-sso-federation release that takes the value;
with an earlier one it is refused. An empty key is accepted. A level is also refused with an OpenStack blueprint older than 0.3.83.

**Order of switching (the rule; one step per pass, read from the live objects).** The minimum level is set before the flow binding and removed after it;
each step waits until the provider confirms the one before.
- Switch on: pass 1 sets the minimum level. Pass 2 adds the binding, once the live client holds the level, is Ready and its `status.observedGeneration` is at
  least its `metadata.generation`. Once the binding exists it stays rendered. A binding that is still being deleted counts as not there yet.
- Switch off: pass 1 stops rendering the binding and leaves the minimum as it is. Pass 2 empties the minimum once the binding object no longer exists. The
  console's own Apache check is switched off last.
- Changing the level while the binding exists changes only the minimum level; the binding stays.
- With no cluster to read, or a new client, both come together.
- The chart never sets the orphan deletion policy on the binding.

**Switch it off by setting the key empty (`""`); do not remove the key.** Present and empty: the empty minimum stays written and no binding is rendered.
Absent, and nothing of the console check was ever there: nothing is written and nothing changes. Absent while a client still holds a minimum level or a
binding: the render stops with a sentence, because removing the key would leave the console half switched off.

**Existing customers.** The child's federation release gets `reconcileConsole: true` whenever the platform key exists, also empty: an empty value puts the
old text back.

### A level from an approved blueprint version

Off by default. With `consoleLevels.apply: always` of the `gate-writer` chart, an approved version of the OpenStack blueprint that names a level for its console switches it on for
every tenant with this sign-in, as if the platform key named it: the same minimum level, binding and console check, in the same order. The rules and the way back are in
[docs/gate-writer.md](gate-writer.md#the-levels-of-the-consoles). The chart reads the key `openstack` of the ConfigMap `krateo-system/blueprint-console-levels`.

| Platform key | The ConfigMap says | The console asks for |
|---|---|---|
| a level | anything | the platform key's level |
| empty or absent | `applies: no` | what the platform key says, as without this feature |
| empty or absent | `applies: yes` and a level | that level |
| empty or absent | `applies: yes` and `none` | no level, if an approval had set it; otherwise what the platform key says |
| empty or absent | nothing usable, or `applies: notSet` | what an approval had set before, unchanged; otherwise what the platform key says |

- **The ConfigMap is usable** only while the policy `krateo-console-levels-writer` of the `gate-writer` chart and its binding are there, and only with an answer written since. The chart reads both kinds as lists; the controller gets no right to
  change a policy from it.
- **A level from the platform key needs the key.** If the key is absent while the console still asks for a level that no approval set, the render stops and names the key, whatever the ConfigMap says.
- The OpenStack client carries the annotation `krateo.io/console-level-from: approval` while its level, or the withdrawal of one, comes from an approval. The annotation belongs to the chart,
  which reads it at every render.
- **A level is not applied** while `parent-sso-step-up` is `"false"`, `childKrateo.openstack.version` is below 0.3.83 or `childKrateo.ssoFederation.chart.version` is below 0.5.3. The render goes on without it. Once a level
  is in force, such a setting stops the render with a sentence instead, because going on would switch the level off: set the value back. Before the step-up is switched off, take the level away first
  ([the way back](gate-writer.md#the-levels-of-the-consoles)).
- **Restore the ConfigMap before creating a tenant.** A new tenant gets the approved level with its first render after that.

`hack/kind-console-sign-in.sh` proves the sign-in with a real Keycloak: without a level the password is enough; with an approved one, a person gets no token for the console without the one-time code, somebody already signed in at the
portal is asked for the code alone, and a person without a code app has to set one up first. It goes through both ways back. It ends at the token: Keystone and Horizon do not run there.
