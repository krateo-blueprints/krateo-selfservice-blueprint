---
type: Decision
title: Hostile-tenant review
description: What a trial tenant — cluster-admin inside their own vcluster — can read, reach, or carry out of the child. Live findings against a running child, and the one leak that needs closing.
tags: [trial, security, threat-model, t4]
timestamp: 2026-08-20T00:00:00Z
---

# Hostile-tenant review

A trial tenant holds **cluster-admin inside their own vcluster** — that is the product, not a
bug. The threat model is about the boundary: what can that admin read that belongs to the
platform, reach across to the parent or another child, or copy out that outlives the child.
Reviewed live, read-only, against a running child (`example-user`) on the demo cluster.

## What holds (verified live)

| question | result |
|---|---|
| Can the tenant read the **parent's credentials**? | **No.** `vertex-sa-key` and `agentiko-image-pull` are `NotFound` inside the child. The Vertex key and the private-image pull secret live host-side and are never synced in. |
| Can the tenant read **host secrets** generally? | **No.** The 102 secrets visible inside the child are all the child's *own* `krateo-system` (its authn/keycloak/keystone material). None are the host's. |
| Can the tenant see the **parent's or another child's workloads**? | **No.** The child's API shows its own 102 pods; the host's `krateo-system` (74 pods, parent + siblings) is not visible. Each child runs in its **own host namespace**, so synced pods don't collide with the parent's Services (the June incident, fixed). |
| Is the child cluster-admin **scoped to the vcluster**? | **Yes.** `can-i * *` is `yes` *inside* the vcluster (by design); it does not reach the host API — the syncer boundary and credential isolation contain it. |
| Can a copied credential **outlive the child**? | **Addressed by the trial lifecycle.** The gateway credit key is revoked *first* at teardown, before anything is deleted; the child's own credentials are deleted with its namespace. |

The credential-isolation and teardown designs are therefore validated against a real hostile-capable child: the
credentials that matter never enter it, and the ones inside it are the tenant's own and die
with the trial.

## Host-node escape via privileged pods — found and CLOSED (2026-10-27)

Being cluster-admin inside the vcluster is the product; the boundary is that a child workload
must not reach the **host node**. Found live on a disposable mirror (selfservice 0.2.47, before
the fix): the child had **no pod-security enforcement**, so the tenant admin created a pod with
`hostNetwork: true` + `privileged: true` + a `hostPath` mount of `/`, and the vcluster syncer
scheduled it onto a shared host node. From inside it the host node's own network interfaces were
visible (`cali*`, `docker0`, `eth0`, `nodelocaldns`) — i.e. it ran in the **host network
namespace**, the start of a node-credential / cross-tenant escape.

**Fix (0.2.48):** the blueprint always sets `policies.podSecurityStandard: baseline` on the
child `Vcluster` (see `docs/configuration.md` → *Child pod-security floor*). The vcluster syncer
enforces it host-side, so the tenant cannot disable it.

Verified live on the mirror, same child, after the fix:

| attempt | result |
|---|---|
| the same `hostNetwork`+`privileged`+`hostPath` pod | **`Forbidden`** — `violates PodSecurity "baseline:latest": host namespaces, hostPath volumes, privileged` |
| relabel the child's `default` namespace `pod-security.kubernetes.io/enforce=privileged`, retry | **`Forbidden`** — the pod was still refused. The label did not persist (a later read showed it absent); what removed it was not identified, so whether the baseline is enforced independently of namespace labels is not established here |
| still `kubernetes-super-admin` in the child? | yes — the tenant keeps child admin; they just cannot escape to the host |
| does `baseline` break the child? | no — the converged child (76 pods: platform tier AND observability tier, all compositions Ready) has **zero** pods needing privileged/hostNetwork/hostPID/hostPath. The one component that would need host access, the node-level `otel-collector-daemonset` in its default mode (hostPath log/host mounts), is not run that way in children: the child installer values run it in its no-host-access mode (`mode: deployment`, host presets off, no ClusterRole rules), a Deployment with no hostPath, hostPort or hostNetwork, which baseline admits |

## The one leak — real host node identity

`sync.fromHost.nodes.enabled: true` is set so the child scheduler sees real capacity (a full
nested Krateo needs ~35–40 schedulable pods). But it syncs **more than capacity**. The tenant
reads, on every node:

- the real GKE node name — `gke-krateo-cmp-demo-default-pool-4592b770-bghp`
- **`ExternalIP: 34.154.232.157`** and the internal IP
- `kernelVersion: 6.12.90+`, `containerd://2.2.3`, `kubeletVersion: v1.36.2-gke.1346000`
- GKE labels (instance type, boot disk, CPU scaling level, …)

That is reconnaissance: a hostile tenant learns the exact underlying infrastructure — public
IPs to probe directly, kernel/runtime versions to match against CVEs, and that it is a GKE
cluster of a specific shape. It is not an escape, but it is information the tenant has no need
for; the scheduler needs *allocatable capacity*, not the node's public address.

### Mitigation

vcluster's `sync.fromHost.nodes` supports redaction without turning node-sync off. In
vcluster 0.36 `patches` are `TranslatePatch` entries (`{path, expression}`, where
`expression` is a JavaScript transform of the value at `path` and returning `null` deletes
the field) — NOT JSON/merge `op: remove`. Implemented in `chart/values.yaml`:

- **`patches`** (**implemented — live validation pending**):
  - drop the public `ExternalIP` from `status.addresses` (`value.filter(a => a.type != "ExternalIP")`),
    keeping InternalIP/Hostname;
  - strip the host-infra fingerprint labels from `metadata.labels` — `cloud.google.com/*`,
    `topology.*`, `failure-domain.*`, any `gke`/`instance-type`/`machine-family` key —
    while preserving `kubernetes.io/os|arch|hostname` and any vcluster-internal labels;
  - blank `status.nodeInfo.kernelVersion` and `status.nodeInfo.osImage`.
  `status.capacity` / `status.allocatable` are untouched, so scheduling is unaffected.
  The node **name** (`metadata.name`) is deliberately NOT rewritten — renaming a synced node
  risks the syncer's pod→node mapping, and it is a far weaker leak than the public IP.
- **`clearImageStatus: true`** — erase `status.images` so the tenant cannot enumerate every
  image cached on the host (already shipped).

**Still `redacted`-pending live proof:** the address/label `patches` need a **live disposable
child** to confirm it still schedules its full ~35–40 pod set with redacted nodes. Some
`status.nodeInfo` fields (containerRuntimeVersion, kubeletVersion) are intentionally left
intact to avoid version-gating surprises; expand only if validation shows it safe.

## Residual — implemented, live validation pending

Both items now have a config-level fix in the chart. NEITHER is proven yet; each needs a
live disposable child before it is trusted (do not treat "renders" as "works").

- **Network reachability** (**implemented — live validation pending**).
  `templates/networkpolicy.yaml` renders a default-deny-**ingress** NetworkPolicy in each
  child's host namespace (`podSelector: {}`, `policyTypes: [Ingress]`), allowing only
  intra-namespace traffic and the namespaces in `tenantIsolation.allowedNamespaces`
  (default `krateo-system`) — so a sibling child in another namespace cannot reach this
  child's synced pods. Egress is left open by design (locking it risks image pulls / DNS /
  apiserver / LLM gateway). **Live check required:** confirm the child still provisions and
  its browser edge still works — in particular `exposure.type=LoadBalancer` (external / GKE
  health-check source IPs are not pod/namespace sources) may need an `ipBlock` allow, and
  the agentgateway data-plane namespace may need adding to `allowedNamespaces` if the proxy
  does not run in-namespace.
- **Address/label/nodeInfo redaction** (**implemented — live validation
  pending**). See the Mitigation section above.

## Host-side hostPath floor (`tenant-admission`)

The child's baseline pod-security floor stops a tenant workload inside its vcluster from mounting
a node path. It does not cover a pod that someone creates **directly in the tenant's host
namespace**: on a disposable cluster, one overly broad Role was enough to let a tenant create a pod
with a `hostPath` volume there, outside every vcluster check. Per-tenant log shippers will need
`hostPath` in a platform namespace, so the host namespaces must refuse it first.

The `tenant-admission` chart renders a native `ValidatingAdmissionPolicy` and binding
(`krateo-tenant-no-hostpath`, no Kyverno, so it holds on a platform whose namespaces still come from
the legacy onboarding policy):

- **What.** Pods, `CREATE` and `UPDATE`, with any `spec.volumes[].hostPath`, are denied with
  `hostPath volumes are not allowed in tenant namespaces`. `failurePolicy: Fail`,
  `validationActions: [Deny]`.
- **Where.** The binding selects namespaces by the label `krateo.io/tenant=true`, never by a name
  prefix. Both onboarding paths stamp it (the `tenant-onboarding` GeneratingPolicy, and the legacy
  `tenant-namespace-on-login` ClusterPolicy on its Namespace generate rule), and a tenant holds a
  namespaced Role only, so it cannot patch a Namespace to remove it. Platform namespaces
  (`krateo-system`, `kube-system`, a tenant-logs namespace) do not carry it and are not evaluated.
- **Every route to a pod.** Controllers create Pods, and the Pod is admitted, so a Deployment,
  DaemonSet, StatefulSet, Job or CronJob with a `hostPath` template is accepted but never gets a
  pod; the refusal shows as a `FailedCreate` event on the ReplicaSet or controller. The workload
  kinds are not matched separately: the Pod is the object that reaches the node, the list of kinds
  can never be complete, and a tenant has no workload verbs anyway. `pods/ephemeralcontainers` is
  not matched either, since an ephemeral container cannot add a volume. `UPDATE` is matched so that
  a pod which already holds a hostPath cannot be kept alive by editing it.
- **vcluster pods and hostPath (dated measurements, not a property of vcluster).** As of
  2026-11-28, on a disposable child (SQLite datastore, selfservice `main`), 0 of 65 pods in the
  tenant host namespace had a `hostPath` volume, control plane included; a positive control
  confirmed the query finds hostPath pods. Also as of 2026-11-28, on the demo platform, 0 hostPath
  pods in all 13 namespaces labelled `krateo.io/tenant=true` (three of them host children, 96-99
  pods each), with `kube-system` as the control (65 hostPath pods found). A child with an etcd
  datastore was not measured.
- **Child-side floor is not the backstop.** In a disposable child, a hostPath pod was refused by the
  child's baseline PSS (`violates PodSecurity "baseline:latest": hostPath volumes`). After
  `pod-security.kubernetes.io/enforce=privileged` was applied to the child's `default` namespace the
  pod was still refused, but the label did not persist (a later read showed it absent) and the
  mechanism that removed it was not identified. This policy is the host-side backstop regardless.
- **Label confirmed on the live platform.** As of 2026-11-28, `krateo.io/tenant=true` is present on
  the 13 tenant namespaces created by the legacy onboarding policy on the demo platform.

Proved on a disposable GKE cluster (`hack/hostpath-proof.sh` in the chart): a hostPath pod is
refused in a labelled namespace and admitted in an unlabelled one, a Deployment's pods are
refused with `FailedCreate`, a normal pod is admitted, and a real SQLite child reaches Ready in a
labelled tenant namespace. A pod created inside the child with a hostPath is refused by the child's
own baseline floor before it is ever synced to the host.

## Verdict

The credential and workload boundaries hold live — the parts that would let a tenant steal
platform secrets or see other tenants. The two open items — the node-identity **information
leak** and the child-to-child **network isolation** — now have chart-level fixes that
**render clean and lint green but are NOT yet validated on a live child**. Both must be
re-validated on a disposable child before public signup.

## Host-side Service floor (`tenant-admission`)

vcluster writes every Service a tenant creates in its child into the tenant's host namespace. Two kinds
of Service there reach beyond the tenant, and the child cannot be what stops them: a tenant admin is
admin inside the child and can delete any policy there. The `tenant-admission` chart therefore also
renders two native policies on the host (`templates/services.yaml`), bound to the same
`krateo.io/tenant=true` namespaces as the hostPath floor:

- **`krateo-tenant-no-loadbalancer`.** A synced Service of type `LoadBalancer` is refused while the
  platform has tenant edges. With an edge the tenant's Gateway is the only public entry, so a tenant's
  own LoadBalancer only costs a public address that nothing is served on. The switch is the platform's
  own setting: the policy's parameter is the ConfigMap `krateo-system/selfservice-platform`, and it
  refuses only while the key `ingress-domain` is present and not empty there, which is exactly when the
  selfservice chart gives every tenant an edge. There is nothing for an installer to set twice. With
  the key absent or empty, or the ConfigMap missing (`parameterNotFoundAction: Allow`), the rule does
  nothing and a platform without edges keeps its LoadBalancers. Only "not found" is covered: any other
  error reading the ConfigMap follows `failurePolicy: Fail`, so the Service is refused, not let through.
- **`krateo-tenant-no-external-ips`.** Any Service in a tenant namespace with `spec.externalIPs` is
  refused, whoever creates it (the syncer, a blueprint, anyone), with or without an edge and with or
  without the ConfigMap (it has no parameter and no condition on the requester): a tenant that may
  claim any address can draw other tenants' traffic to itself. Nothing the platform puts into a tenant
  namespace uses it: this chart's edge alias Services, the log shipper alias and the control plane set
  none, the edge proxy Service comes from the gateway controller without it, and the charts a child
  installs by default leave `externalIPs` empty (checked in a rendered default child set: agentgateway
  and kagent's redis).

**Why a quota would not do.** The edge Gateway's own proxy Service is a `LoadBalancer` in the same
host namespace, created by the gateway controller. A `services.loadbalancers: 0` quota would refuse it
and take the tenant's own entry down. The policies tell the two apart.

**What "synced from a child" means (the LoadBalancer rule only).** Either the requester is the syncer's ServiceAccount of that
namespace (`system:serviceaccount:<namespace>:vc-<name>`, the prefix is `syncerServiceAccountPrefix`),
or the object carries the syncer's marker label `vcluster.loft.sh/managed-by`. A tenant cannot be the
syncer, and a label it sets in the child does not reach the host in place of the marker (step A of the
script below). The gateway controller is neither, so the edge's LoadBalancer is never refused.

**Who can write a Service in the host namespace.** By default no tenant user can: the tenant Role
(`tenant-onboarding`) grants create only on a few kinds (`composition.krateo.io` kinds in
`tenantRole.compositionResources`, service desk requests), and the tenant reader capability
(`tenant-access`) gives get, list and watch on Services. The one indirect route is a composition that a
tenant may create and whose blueprint renders a Service; the selfservice chart renders only ClusterIP
Services. A Service made that way carries no marker and is not the syncer, so the LoadBalancer rule
would not refuse it; the externalIPs rule would.

**Updates and deletion.** Only a new violation is refused. A Service that already is a LoadBalancer can
still be updated (the cloud controller removes its finalizer with an update when the Service is deleted)
and deleted, so installing the policies changes and deletes nothing. A list of `externalIPs` passes when
every address in it was already there: unchanged or smaller is fine, a new address is not. A Service
changed from another type to LoadBalancer counts as new.

**What the person in the child sees.** A refusal. vcluster writes the host Service while it serves the
child's request, so the host's refusal is the error of the child's own `kubectl create` (or `patch`), and
no Service is created in the child. Measured on a real vcluster 0.37.9 (CI job
`tenant-admission-services-kind`, `CHILD VIEW` lines): `error: failed to create LoadBalancer service:
services "<name>-x-default-x-<instance>" is forbidden: ValidatingAdmissionPolicy
'krateo-tenant-no-loadbalancer' with binding 'krateo-tenant-no-loadbalancer' denied request: a Service of
type LoadBalancer is not allowed in this tenant: its only public entry is the tenant's edge Gateway, which serves the platform's own addresses. Use type ClusterIP for access inside the tenant`. So no rule in the child is needed for a message.

That holds for a **create**, with LoadBalancer and with externalIPs (measured: the second error reads
`... denied request: spec.externalIPs is not allowed on a tenant's Service ...`). A **later change** is
different: the child's apiserver accepts it (a patch that adds externalIPs, or turns a ClusterIP Service
into a LoadBalancer), and the host refuses the syncer's write afterwards. Measured on the same real
vcluster: the host copy never changed over 40 to 45 seconds (still no externalIPs, still ClusterIP); the
child's own object keeps showing what the tenant asked for; the refusal is visible to the tenant as a
`Warning SyncError` event on that Service (`kubectl describe svc`) with the full policy message, and in
the syncer's log, not in the Service's status. That one Service stays stuck at its last accepted state,
including harmless changes (a port change did not reach the host). Other Services are not affected: a
Service created, and a change made to another Service, after the refused update still reached the host.
Taking the change back brings the Service into sync again: removing externalIPs in the child, or putting the Service back to ClusterIP, lets the pending changes reach the host (proved, steps E14 and E15 of the script).
A Service that is already a LoadBalancer or already has externalIPs is not touched.

**Publishing a tenant's own application.** There is no way yet for a tenant to publish an application of
its own under a public name, so the refusal offers none. The edge Gateway lives in the host namespace and
takes routes from its own namespace only (`allowedRoutes: from: Same` in `chart/templates/ingress.yaml`);
nothing syncs an HTTPRoute from the child to the host (the platform profile syncs only host nodes into the
child); the chart does not enable vcluster's Ingress sync (vcluster's default is off, taken from its
documentation, not measured here), and the tenant's network rules admit visitors only to the edge
Gateway's pods. Tracked as a separate issue.

**NodePort.** Not covered: a child's `NodePort` Service reaches the host with a node port. Where the
cluster enforces NetworkPolicy the default tenant isolation does not admit node-port traffic, so it is
a weaker gap than the two above. Tracked as a separate issue; the proof records the behaviour (step G).

Proved by `hack/kind-service-floor.sh`, run by `.github/workflows/tenant-admission-services-kind.yaml`:
a real vcluster and a real apiserver on kind, the policies from the checkout, and planted controls
(the edge's own LoadBalancer, a ClusterIP, a namespace without the tenant label, a platform with the key
absent, empty, or the ConfigMap missing).

## Labels the platform keeps for itself (`tenant-admission`)

`templates/pods.yaml` refuses a pod synced from a child that carries a label set the platform keeps for itself ("this label set is reserved for the platform"),
at create and at update. `templates/compositions.yaml` refuses the labels the platform sets on a composition when anybody else writes them. The checks
are `tenant-admission/hack/pod-labels-proof.sh` and `tenant-admission/hack/composition-labels-proof.sh` (a negative control turns each red).

`templates/namespaces.yaml` refuses to create a namespace whose name contains `-x-` or starts with `x-` ("This namespace name isn't available on this platform. Choose another one."). The check is `tenant-admission/hack/namespace-names-proof.sh`.
