---
type: Decision
title: Network rules between the tenants of a customer platform
description: Which pods are tenants of a customer platform, which rules each tenant gets, what the render refuses, the order of switching the platform key on and off, and the checks.
tags: [tenancy, networkpolicy, child, platform-key, vcluster]
timestamp: 2026-12-25T00:00:00Z
---

# Network rules between the tenants of a customer platform

The people of a customer platform run their workloads as pods in the customer's ONE host namespace, next to the platform's own pods. With the platform
key `child-tenancy-tenants` on (the one switch: it also turns on the tenants' identity) and full isolation (`tenantIsolation.podCIDRs` set), these rules
let each tenant reach its own namespace, the platform's DNS, the telemetry collector and the internet, and nothing else inside the platform. Off: nothing changes, the rendered objects are the ones of today.

## Who is a tenant

The syncer writes `vcluster.loft.sh/namespace` (the pod's namespace inside the customer platform) on every pod it creates. A tenant is every pod whose
namespace is NOT one of the platform's own: label present and `NotIn` the list. That fails closed: a platform namespace missing from the list is cut off
from the platform, visibly, rather than left open. The list is `tenantIsolation.tenantPolicy.platformNamespaces`, the two namespaces of incident-provider
(helper `incidentNamespaces`, one place with the namespace the platform creates for the checks) and the service desk's namespace when it is on.

A customer may have namespaces of their own that belong to no tenant. The platform key `child-tenancy-own-namespaces` names them (`<owner>.<instance>/<namespace>`, exact names): they join
the list, so they keep the traffic they have on a platform without tenants. Between such a namespace and a tenant nothing opens, in either direction. Names that start with `tenant-` or `team-`
are not used. Write the key together with `child-tenancy-tenants`, or before it.

The tenant mark (`tenantNamespaceLabel`) is for display and the status only. No rule selects by it (`hack/check-mark-not-in-network-rules.sh`).

## What is rendered

| Object | Selects | Allows |
|---|---|---|
| `<name>-tenant-isolation` and `-unlabelled` | the platform's own pods, and pods without the namespace label | what the single every-pod rule allowed before |
| `<name>-tenant-isolation-tenants` | the tenants' pods | ingress from the gateways; egress to the platform's DNS, the telemetry collector, `allowedCIDRs`, and the internet minus the private ranges |
| `<name>-tenant-model-gateway` (optional) | the tenants' pods | egress to the model gateway only |
| `<name>-<tenant namespace>` on the main cluster (tenant-onboarding, `tenantNetworkIsolation`) | the pods of one tenant namespace | traffic inside that one namespace |

The rules stay when the platform is taken out of `child-tenancy-tenants`, so that the tenants' workloads that still run keep them. They go when the platform key
`child-tenancy-ended` holds `<owner>.<instance>/<uid of <name>-tenant-isolation-tenants>`. Meanwhile:

- `tenantIsolation` without `podCIDRs` or switched off: the tenants' rule stays without its internet part;
- `vcluster.sync.toHost.networkPolicies.enabled` has no effect: it is written off for this platform, and the status names it;
- setting `child-tenancy-tenants` again changes nothing in the rules.

A platform that never had tenants has none of this. The chart reads the rule from the cluster; a render without a cluster (`helm template`) can't, and shows the form without it.

The platform never starts a connection to a tenant: no rule admits a platform pod towards a tenant pod.

## Refused

`vcluster.sync.toHost.networkPolicies.enabled` together with the switch: the render stops. On an update, a release namespace that can't be read: that one render stops, the next one tries again.

## Checks

- `status.tenantIsolation {ok, unknown[], closed[], message}`, its own field, not part of "ready": namespaces that are neither on the list nor carry the tenant label.
  The status reads the list of platform namespaces from the rule `<name>-tenant-isolation-tenants`, found among the composition's NetworkPolicies
  (label `krateo.io/composition-id`). With tenancy off the rule doesn't exist, and that is no error: before the first rule the field is absent. After tenancy is
  switched off, the field keeps its last value and is listed in `status.unrefreshedFields`.
- `status.tenantSeparation {state, endEntry, wouldBeTenants, message}`: `off` (no rules between tenants), `on` (the key names the platform) or `kept` (it doesn't any more and the rules
  stay; or it does, but isolation isn't complete or the parent sign-in is off: no entry ends the rules then, and `endEntry` is empty). `endEntry` is the entry for `child-tenancy-ended`; `message` also names an entry that isn't used and a setting without effect.
  While `off`, `wouldBeTenants` names the namespaces with running pods that aren't the platform's own: read it before the key is written, because they count as tenants
  from then on. The service desk's namespace is named too; it counts as the platform's own when the service desk is on. A namespace without running pods isn't seen, and one that
  `child-tenancy-own-namespaces` names is still listed while the key `child-tenancy-tenants` is absent.
- `hack/check-platform-namespaces.sh <host-namespace>` names them on a running platform.
- `hack/check-platform-namespaces-drift.sh` fails when the two lists (this chart and tenant-onboarding) differ.

## Order of switching

The main cluster's half comes first: `tenant-onboarding` `tenantNetworkIsolation.enabled` (the rule of each tenant's own namespace) and the `tenant-admission` version with
the label rules. Then the key `child-tenancy-tenants`, which needs `tenantIsolation.enabled` and `podCIDRs` (the render stops otherwise). The way back is the reverse order
(see the README). Emptying the key doesn't end sessions that are already open; they run until they expire (`child-session-lifetime`).
