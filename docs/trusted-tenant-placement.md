---
type: Decision
title: Trusted tenant placement (dedicated node pools for host-level workloads)
description: How an admin-designated tenant gets a child that may run host-level pods (OpenStack compute, ironic) on nodes that are its alone, and why nothing can schedule across that boundary.
tags: [trial, security, threat-model, t4, openstack]
timestamp: 2026-10-27T00:00:00Z
---

# Trusted tenant placement

## Why

Every tenant child runs under the pod-security floor `baseline` (see
[configuration](configuration.md) → *Child pod-security floor*, 0.2.48). A tenant is
cluster-admin inside their own vcluster, and without the floor a host-level pod lands on a
**shared** host node.

Some workloads genuinely need host-level access: OpenStack compute (`neutron` → `openvswitch`,
`nova` → `libvirt`) and therefore `ironic`, which depends on `neutron` in
krateo-openstack-blueprint 0.3.6. They cannot run under `baseline`, and they must never run on
shared nodes.

The answer is **placement, not a hole in the policy**. Such a tenant gets nodes that are its
alone, and only there is its floor lowered. The floor stays absolute for everyone else.

## Decisions (2026-10-27)

| question | decision |
|---|---|
| who is trusted | **Admin-designated only**: listed in the admin-owned ConfigMap `krateo-system/tenant-trust` (`<tenant namespace>: <pool id>`). Never self-service, never a trial. Same trust anchor as `tenant-plans`. |
| where its nodes come from | **The admin pre-creates** a dedicated GKE node pool per trusted tenant, tainted `krateo.io/trusted-tenant=<ns>:NoSchedule` and labelled `krateo.io/trusted-tenant=<ns>`, plus, for OpenStack, the labels its DaemonSets select on (`openstack-control-plane=enabled`, `openstack-compute-node=enabled`, `openvswitch=enabled`, `openstack-network-node=enabled`). The platform holds no node-pool rights in the cloud. |
| its pod-security level | **`privileged`, only on its own pool.** If the designation, the pool or the host-side enforcement is missing, the render fails closed and the child stays `baseline`. |

## The boundary: why nothing schedules across it

A placement that allows host-level pods is only better than a policy hole if **no pod crosses
the boundary in either direction**. vcluster cannot hold that boundary by itself. In vcluster
OSS 0.36 a synced pod's `nodeSelector`, `affinity` and `tolerations` come from the pod spec the
tenant writes inside the child. `sync.toHost.pods.enforceTolerations` can *add* tolerations,
but nothing *forces* a node selector or *removes* a toleration the tenant wrote. So the boundary
is enforced **host-side, at admission**, where the tenant has no rights.

Every path across it, and what closes it:

1. **The trusted tenant's pods leaving its pool** (a host-level pod landing on a shared node).
   *Closed by a mutating admission policy* on pods in the trusted host namespace. It overwrites
   `nodeSelector` with `krateo.io/trusted-tenant=<ns>` and strips any `affinity` that could
   widen placement, so a pod can only run on the tenant's own pool, whatever the child wrote.
   A *validating* policy then rejects any pod in that namespace whose final `nodeSelector` is
   not exactly that. The pair is belt and braces: if the mutation were ever skipped, the pod is
   refused rather than placed.
2. **Other tenants' pods entering the pool** (a baseline pod colocated with a privileged one,
   which could then attack it). *Closed by the taint plus a validating policy*. The pool is
   tainted, and a tenant can write any toleration in its child, so the taint alone is not
   enough: the host must refuse the toleration. Admission sees a pod's tolerations, not where it
   will land, so the predicate is keyed on **who** created the pod and **whether it is already
   bound**, never on a name list:
   - **In any tenant host namespace other than `<ns>`** (label `krateo.io/tenant=true` or prefix
     `tenant-`): refuse any pod that tolerates `krateo.io/trusted-tenant=<ns>`, **bound or not**.
     Every pod the vcluster syncer creates lives in its tenant's host namespace, which the tenant
     cannot choose, so this holds whatever the syncer does with a tenant-written `nodeName`.
   - **In any other namespace** (platform, `kube-system`, GKE's own): refuse such a pod unless it
     is **pinned to exactly one named node**: either already bound (`spec.nodeName`, as for static
     pods) or every required node-selector term carries `matchFields metadata.name In [<one node>]`.
     That is how the DaemonSet controller creates its pods, so the scheduler has no choice and the
     pod's tolerations are not how it gets there. DaemonSet pods are created **unbound**:
     `spec.nodeName` is set by the scheduler afterwards. A first version keyed on `spec.nodeName`
     alone, and on the mirror it refused every recreated platform DaemonSet pod (8 of 8 on the
     pool node), which is the outage this rule exists to avoid. All 42 DaemonSet pods measured
     there carry the one-node `matchFields` pin.
     Tolerate-everything DaemonSets (`operator: Exists`; 32 on krateo-057, most of them GKE's own
     and renamed by Google at will: kube-proxy, node-local-dns, pdcsi-node, metadata-proxy,
     fluentbit-gke ×5, gke-metrics-agent ×8, …) are therefore exempt **structurally**, with no
     list to maintain and nothing to exempt by namespace.
   Without this split the rule would refuse kube-proxy, DNS and the CSI driver on **every** node
   the moment it is bound: a cluster-wide outage, not a gap on the pool.

   **What makes a pod "tenant-originated"** is the trust anchor of this rule, so it is defined
   to have no window and to be out of a tenant's reach. A pod is treated as tenant-originated,
   and refused the toleration bound or not, if **any** of these holds:
   - it carries `vcluster.loft.sh/managed-by`. The vcluster syncer sets this on every pod it
     creates on the host, and the tenant cannot remove it: whatever the child pod says, the
     syncer writes the host pod. This marks the pod itself, wherever it lands.
   - its namespace name starts with `tenant-`. A name is fixed at creation, so there is no window
     in which a tenant namespace exists unclassified, even for a Kyverno-generated namespace whose
     labels `synchronize` rewrites.
   - its namespace carries `krateo.io/tenant=true`. This covers admin-named tenant namespaces.
     Where onboarding sets it, the label is security-relevant and is documented as such there.

   The exemption is deliberately **not** a positive allowlist of platform namespaces. That would
   rebuild the problem above in another form: GKE adds namespaces (`gke-managed-*`, `gmp-*`) as it
   adds DaemonSets, and each new one would fail closed into an outage. Only platform actors can
   create pods outside tenant namespaces (tenants hold a namespaced Role in their own namespace
   only, and reach the host solely through the syncer), so "pinned to one node, outside every tenant marker"
   is the platform's own class. A tenant-originated pod is refused whether or not it carries the
   one-node pin, so a tenant cannot borrow the platform's exemption by writing that affinity.

   Measured on the demo (2026-10-27), read-only and host-side:
   - **Marker coverage.** In each tenant namespace, 98 of 100 host pods carry
     `vcluster.loft.sh/managed-by`, which is every pod the syncer wrote. The two without it are the
     vcluster control plane (`<t>-0`) and the per-tenant edge (`<t>-edge-*`), both rendered by this blueprint,
     not by the tenant, and both in a `tenant-` namespace. Re-assert this equality in every
     verification run: it is the one universal, pod-level term, and a vcluster bump could change it.
   - **What a tenant's host Role grants.** Only `composition.krateo.io/*` (CRUD) and read on
     `templates.krateo.io`, so no `create` on pods, workloads, jobs or `pods/binding`. A tenant
     therefore cannot write a host pod directly. The one indirect path is a composition whose blueprint
     renders host workloads; those land in the tenant's own namespace (term 2). A blueprint that lets a
     CR choose a **different** target namespace is the #86 class of bug and must be fixed in that
     blueprint, not tolerated here.
3. **Platform pods entering the pool.** *Closed by the taint* for anything the scheduler places.
   Platform DaemonSets that tolerate everything do land on the pool. They are the platform's own,
   bound by the DaemonSet controller and not by a tenant, which is exactly the class the bound
   exemption in (2) admits.

Pod security inside the trusted child is `privileged` only once the boundary provably exists.
The render requires **all three**:
- the tenant is designated in `tenant-trust`;
- a node labelled for it exists (`lookup` of `v1/Node` by label);
- **all three admission policies exist by name**: the MutatingAdmissionPolicy that pins the pool
  and the two ValidatingAdmissionPolicies that guard it (`krateo-trusted-tenant-guard` and
  `krateo-trusted-tenant-guard-labelled`, the namespace-label arm), each with its binding: six
  objects. A missing labelled guard leaves the floor at `baseline`.

Only then does it set the Vcluster's `podSecurityStandard` to `privileged` and sync the pool's
real nodes (selected by the label `krateo.io/trusted-tenant=<namespace>`) into the child. The
chart sets no toleration: the pool's toleration is added on the host by the `krateo-trusted-tenant-pin`
policy. Otherwise the child stays at the
`baseline` floor (fail closed). Checking the policies matters most: without that check, a
cluster where the platform chart was never installed would see a designation and a labelled
node and grant `privileged` with **no boundary at all**.

MutatingAdmissionPolicy is `admissionregistration.k8s.io/v1` and is served only from
Kubernetes 1.36. Below that, trusted placement isn't available: the tenant-placement chart
cannot install, and a tenant designated anyway gets a render that fails loudly instead of a
silent grant.

Every lookup in the gate is a **collection** read filtered by name in the template.
chart-inspector derives the selfservice controller's RBAC from the calls a render makes: a
collection read is granted get/list/watch, while a named lookup is granted the full verb set,
because under dry-run it cannot tell a named read from a create. A named lookup of the policies
would hand the controller write access to the very objects that hold the boundary. The CI render (`helm template`, lookup
disabled) also finds nothing and stays `baseline`: closed in the one environment that cannot
see the cluster.

## Where each piece lives

| piece | home | why there |
|---|---|---|
| `tenant-trust` ConfigMap | `krateo-system`, written by an admin | the same anchor as `tenant-plans` and `selfservice-platform`; tenants cannot write there |
| node pool | the cloud project, created by an admin | no cloud credentials in the platform |
| admission policies (1)+(2) | a **platform chart**, installed once in `krateo-system` (like `trial-reaper`) | cluster-scoped and shared, so never rendered per tenant; native `MutatingAdmissionPolicy` + `ValidatingAdmissionPolicy` (CEL), so no Kyverno dependency and nothing touching the onboarding policy |
| privileged floor + tolerations | the selfservice chart, gated on the designation and a matching node | the chart already owns the Vcluster spec and its pod-security floor |

## Residuals, stated

- **A privileged pod on its own pool can still reach that node's identity**: the kubelet
  credential, and the GKE node service account through the metadata server. With
  `NodeRestriction` the kubelet credential only reaches objects bound to that node, which are
  the tenant's own. The node pool must use a **dedicated, permission-less service account**
  and `GKE_METADATA` (Workload Identity metadata server), as the demo's pools already do.
  This is an admin step at pool creation and is in the runbook.
- **Host network on a dedicated node still reaches the cluster network.** Tenant
  NetworkPolicies select pods, not host-network traffic. A trusted pool's nodes therefore
  need their own firewall rules (GCE/VPC level) limiting what the pool can reach. Admin step,
  in the runbook.
- **Platform DaemonSets on the pool expose their own credentials to the trusted tenant.**
  Tolerate-everything DaemonSets (32 on the mirror, plus kube-proxy as Node-owned static pods;
  all bound, so admitted by design) run on the trusted pool too. A privileged tenant pod on that
  node can read the service-account tokens those pods mount. So every DaemonSet that lands on a
  trusted pool must run with a service account whose rights are acceptable to hand to that
  tenant, or be kept off the pool. GKE's own DaemonSets are outside our control, so before a
  tenant is designated, audit the rights of each DaemonSet service account. This is an admin step
  in the runbook and part of what "trusted" means commercially.
- **Trust is a commercial decision recorded by an admin.** Nothing here makes a hostile tenant
  safe on a privileged pool; it confines whatever they do to nodes that are theirs.

## Verification plan (before it is called done)

On a disposable mirror, never the demo:

1. Designate tenant A with a pool; tenant B stays untrusted.
2. In A's child, create a host-level pod with **no** selector, and one with a selector naming a
   **shared** node. Both must run only on A's pool.
3. In B's child, create a pod that tolerates A's taint and selects A's pool. The host must
   refuse it.
4. Remove A's pool. A's next render must fail closed back to `baseline`.
5. Deploy the OpenStack blueprint with `enabled: [keystone, glance, horizon, ironic]` in A's
   child: ironic and its neutron/OVS dependency run, on A's pool only.
6. With the platform chart **not** installed (designation and pool present, policies absent),
   the render must stay `baseline`.
7. A tolerate-everything DaemonSet outside `<ns>` (bound by the DaemonSet controller) is still
   **admitted**, and its pod on the pool runs. Also verify no `kube-system` / GKE DaemonSet pod is
   refused cluster-wide after the policies are bound (compare DaemonSet desired vs ready before
   and after).
8. A non-exempt **unbound** pod outside `<ns>` tolerating the taint is **refused**, and so is a
   pod in another tenant's host namespace tolerating it **even if bound**.
9. A mutation check: the new tests against the old templates must fail, as for #86 and #88.

## Verification results (mirror, 2026-10-27)

Run on a disposable GKE 1.36 cluster with installer 0.3.461, a dedicated pool
(`krateo.io/trusted-tenant=tenant-probe`, tainted NoSchedule) and `tenant-probe` designated.
Admission was checked with server-side dry-runs of ordinary, non-privileged test pods, plus one
real pod for placement.

| step | result |
|---|---|
| 2: trusted tenant's own pods | **pass.** A syncer-marked pod in `tenant-probe` with no selector gets `nodeSelector: krateo.io/trusted-tenant=tenant-probe`. One that asked for a shared node, with its own affinity, has both replaced, and a real pod **ran on the pool node**. The pool toleration is added once; the patch is idempotent under reinvocation. |
| 3 / 8: others tolerating the pool | **pass.** Refused: another tenant's synced pod that tolerates the pool **and** carries the one-node pin; another tenant's pod tolerating everything (`operator: Exists`); an unpinned platform pod tolerating the pool; a pod outside tenant namespaces that carries the syncer marker. Admitted: a platform pod pinned to one named node; a tenant pod with no pool toleration (control). |
| 4: designated, no pool | **pass.** `baseline`. |
| 6: policies incomplete | **pass.** With the guard binding removed, the gate renders `baseline`. |
| gate granted | `privileged` only for the designated tenant with its pool and all six policy objects (pin, guard and guard-labelled, each with its binding); an undesignated tenant gets `baseline`. |
| 7: platform DaemonSets | **first run FAILED, fixed, then pass.** The first guard exempted platform pods only when `spec.nodeName` was set, but the DaemonSet controller creates its pods **unbound**, so all 8 recreated platform DaemonSet pods on the pool node were refused. The designation was removed at once and the cluster recovered to 44/44. With the one-node `matchFields` pin as the exemption, recreating 17 DaemonSet pods across the pool node and a shared node gave 44/44 ready and **0** refusals. |

Still to verify after release: step 1 (re-assert syncer-marker coverage on a child running the gated
chart) and step 5 (OpenStack identity + ironic, with its neutron/OVS dependency, running on the
pool only). Both need the gated selfservice chart deployed, i.e. a release.

## RESOLVED (mirror, 2026-10-27): the guard no longer reads designations at all

The first guard refused an unpinned tolerate-everything pod even with no tenant designated, and
could not be gated off: `params` is available only in a ValidatingAdmissionPolicy's `validations`
and `variables`, NEVER in its `matchConditions` (confirmed against the 1.36 apiserver:
`kubectl explain validatingadmissionpolicy.spec.matchConditions.expression` lists only object,
oldObject, request, authorizer). A matchCondition referencing `params` errors, and under
`failurePolicy: Fail` the error is enforced as a Deny — which looked like active validation. Same
trap applies to `namespaceObject`, which is also absent from matchConditions.

The fix is a redesign, not a gate. Job 2 (keep other tenants off a pool) now reads NO ConfigMap:
the guard constrains only tenant-originated pods (syncer marker, `tenant-*` namespace, or
`krateo.io/tenant=true`; see "Scope of the guard" below for how each is selected), and
refuses any pod whose toleration is a blanket `Exists` or names the pool-taint key
`krateo.io/trusted-tenant` with a value other than the pod's own namespace. A platform pod is not
tenant-originated, so the guard never evaluates it — the whole DaemonSet-exemption class is gone.
Job 1 (pin a designated tenant's pods to its pool) stays the MutatingAdmissionPolicy, which does
read the designation (params IS in scope for a MutatingAdmissionPolicy, proven by pinning working)
and is fail-closed.

Verified on the mirror (server-side dry-runs):

| case | result |
|---|---|
| platform pod (default/kube-system), blanket Exists or tolerates a pool | ADMITTED (not tenant-originated) |
| trusted tenant's own pod, own-pool toleration or normal syncer tolerations | ADMITTED |
| other tenant's pod tolerating the pool, or blanket Exists | REFUSED |
| other tenant's pod, normal tolerations | ADMITTED |
| designated tenant's unpinned pod | pinned to its pool (nodeSelector added) |
| guard with ZERO designations | platform still ADMITTED, cross-tenant still REFUSED (guard needs no designation) |

The pin MAP reflects a designation change after an informer-propagation delay (~tens of seconds),
which is harmless: the pool node still exists until the admin removes it.

**Tenant-visible constraint:** a tenant can no longer run a pod with a blanket `operator: Exists`
toleration in their child, trusted or not — it is the escalation vector (it tolerates every pool
taint) and is refused. Keyed tolerations that ordinary workloads use (`node.kubernetes.io/not-ready`,
`unreachable`, `kubernetes.io/arch`, etc.) are unaffected, so the blast radius is small, but a
tenant DaemonSet written with a blanket toleration will be refused; that is deliberate.

## Scope of the guard (admission-time, two policies)

A pod is tenant-originated if any of three arms holds: the pod carries the syncer marker
`vcluster.loft.sh/managed-by`; its namespace name starts with `tenant-`; or its namespace is
labelled `krateo.io/tenant=true`. The guard used to match every pod in every namespace and make
this test inside its validation, so any evaluation error refused pod writes cluster-wide, including
in `kube-system`. The test now selects which pods reach the guard at all:

| Policy | Arms | Mechanism |
|---|---|---|
| `krateo-trusted-tenant-guard` | pod label, `tenant-` name prefix | one `matchConditions` entry (only `object` and `request`) |
| `krateo-trusted-tenant-guard-labelled` | namespace label | `namespaceSelector` on `matchConstraints` |

Both carry the same rule, both keep `failurePolicy: Fail`, and a pod matching several arms is
checked by both with the same outcome. The split is forced: `namespaceObject` is not populated in
`matchConditions` (the apiserver evaluates them without the namespace), so the namespace-label arm
cannot be a condition, and a `namespaceSelector` can express neither a pod label nor a name prefix.
The old `!variables.isTenant ||` short-circuit in the validation is removed because it is now dead:
only tenant-originated pods reach it. A pod in none of the arms (platform workloads, `kube-system`)
is never evaluated. `hack/kind-trusted-tenant-nodes.sh` (STEP 6) proves it live: one case per arm
with the other two false (same decisions as before), then the guard's variable is replaced by an
expression that errors at runtime: the pods of each arm are refused by that error (so they reach
the guard), while kube-system and plain-namespace pods are still admitted (they never do). The
previous guard (`hack/fixtures/tenant-guard-main.yaml`) is the control: with the same error planted
in its `isTenant` variable, the kube-system pod is refused.

## (historical) the first guard was NOT inert with zero designations

Measured after settling (empty ConfigMap 90s; absent ConfigMap 90s), an unpinned pod that
tolerates every taint, in a non-tenant namespace, is refused even with no tenant designated:
- with `tenant-trust` empty, the guard should admit everything (the toleration check iterates the
  designation list, which is empty) and does not;
- with `tenant-trust` absent, `parameterNotFoundAction: Allow` on the binding should admit outright
  and does not.

It is not an outage today only because every real platform workload is a pinned DaemonSet, which
the guard exempts, so DaemonSets stay 44/44 while the chart is installed with zero designations. An
unpinned platform Deployment or Job tolerating all taints would be refused. Do not rely on
"installed but no designations" being safe until this is fixed.

Fix (not yet applied): gate the ValidatingAdmissionPolicy with a matchCondition that the
designation set is non-empty (`params != null && has(params.data) && size(params.data) > 0`), so
an empty or absent ConfigMap means the policy never evaluates. Re-run step 9 after.

## RBAC invariant: the gate's lookups must stay collection reads (core-provider #228)

chart-inspector's tracer grants a collection lookup get/list/watch but a named lookup the superset
`["*"]` (it cannot tell a named read from a create existence-check under server-side dry-run).
rbacgen unions verbs per GVR across the whole chart (rbacgen.go:108-110), so a single by-name
lookup of a GVR anywhere grants `*` on that GVR for the entire chart, which for this chart would
hand the composition controller delete on the ValidatingAdmissionPolicy that is the boundary. The
gate uses collection lookups filtered in the template, never by name. The in-template comment says
so; a stronger defence is a render-time assertion that no lookup of the admission-policy GVKs is by
name (greppable, fails the PR not the cluster).


## Step 5 verified on the mirror (2026-10-28): OpenStack + ironic confined to the pool

A designated child on selfservice 0.2.50 (`podSecurityStandard: privileged` via the real gate) ran
the OpenStack umbrella `enabled: [keystone, glance, horizon, ironic]`:
- Openstack CR Ready=True; keystone/glance/horizon/neutron Ready; ironic reconciling its workloads.
- **51 OpenStack host pods, all 51 on the trusted pool node, 0 elsewhere.**
- The privileged, host-networked `ironic-conductor-0` and `ironic-api` are `PodScheduled` on the pool
  node — exactly the host-level workloads `baseline` refuses, proving the privileged floor is
  load-bearing, and the placement confines them to the dedicated pool.
- Independent blocker found and filed: krateo-openstack-blueprint 0.3.6 ships `keystone` default
  `a2enmod: null` against an array schema, which fails chart-inspector validation on any default
  install (openstack-blueprint#53). Worked around in the disposable test CR only
  (`componentValues.keystone.conf.software.apache2.a2enmod: []`); the real fix is #53.

## Trusted tenants see their own pool's real nodes (2026-11-16)

**Why.** A DaemonSet in the child is expanded by the **child's** controller-manager against the
child's own Node objects. With `nodes.mode: fake` (the default for every tenant), those are vcluster
fake nodes: a real name, generated everything else, **no labels**. OpenStack-Helm's per-node
DaemonSets (openvswitch, libvirt, nova-compute, the neutron agents, ceilometer-compute) select on
`openstack-*` labels, so in a fake-node child they **desire 0 pods**. Nothing fails; the pods
never exist. (The 2026-10-28 step-5 run used `enabled: [keystone, glance, horizon, ironic]` and did
not include those DaemonSets.)

**What changed.** Only when the boundary is proven (the same three conditions that set
`podSecurityStandard: privileged`), the child syncs the **real nodes of its own pool**:

```yaml
sync:
  fromHost:
    nodes:
      enabled: true
      clearImageStatus: true
      selector:
        all: false
        labels: {krateo.io/trusted-tenant: <host namespace>}
```

- `all` must be `false`: vcluster 0.36 ignores `labels` when `all` is true and syncs every host node
  (`pkg/controllers/resources/nodes/syncer.go:39-42` at v0.36.0).
- With `labels` set, every matching node is synced (whether or not a pod runs there), and vcluster
  also sets that node selector on the child's host pods, which is what the pin policy enforces anyway.
- Every other tenant keeps fake nodes, and the render still fails closed to fake nodes plus
  `baseline` when any condition is missing (tests `trusted_gate_*`).
- The pool's labels, including the `openstack-*` ones the admin sets at pool creation, reach the
  child through the sync. **Nothing inside the child labels nodes.**

**The pool taint reaches the child too, by vcluster's design.** vcluster copies the host node's
taints onto the virtual node (`pkg/controllers/resources/nodes/translate.go:41-55` at v0.36.0, read
from source, not yet measured). So `krateo.io/trusted-tenant=<ns>:NoSchedule` is on the child's
nodes, and **a child DaemonSet schedules there only if it tolerates that taint**. The pin policy's
toleration is added to the host pods, after the child's DaemonSet controller has already decided.
So the OpenStack blueprint's per-node DaemonSets need that toleration in their values for a trusted
placement. That's a blueprint value (krateo-openstack-blueprint), not something this chart can add.
The trusted-tenant placement run measures it: the synced nodes' labels and taints, and each DaemonSet's
`status.desiredNumberScheduled`.


## Composition tolerations (Openstack)

A composition whose blueprint renders pods takes their tolerations from its spec. For the Openstack umbrella,
`spec.tolerations` is merged into every component, and `spec.componentValues.<c>.tolerations` replaces that list for
component `<c>`. On a trusted tenant's pool the pods need `krateo.io/trusted-tenant=<namespace>:NoSchedule` tolerated, or a
DaemonSet desires 0 pods. Two more policies in the `tenant-placement` chart keep these lists to the tenant's own pool, keyed on the
same `tenant-trust` ConfigMap as the pod policies:

| policy | does |
|---|---|
| `krateo-trusted-tenant-composition-tolerations` (mutating) | `spec.tolerations` carries the pool toleration exactly once. The match is on key, operator, value and effect: an entry that matches (even with another `tolerationSeconds`) adds nothing, the tenant's other entries are kept. Handles an absent spec, an absent or `null` list, and UPDATE. |
| `krateo-trusted-tenant-composition-tolerations-guard` (validating) | refuses, in `spec.tolerations` and in every `componentValues.<c>.tolerations`, an entry with operator `Exists` and no key, and a `krateo.io/trusted-tenant` toleration whose value is not this namespace; refuses a `componentValues.<c>.tolerations` without the pool toleration (it would override the umbrella list); re-checks that `spec.tolerations` holds the pool toleration after the mutation. |

They match `composition.krateo.io` `openstacks` at **any version** (`apiVersions: "*"`: the version is the blueprint's chart version and
moves with every release). The kinds are `compositionTolerations.resources` in the chart values.

### How an Openstack object reaches these policies

Only when it is created on the **host**, in a designated tenant's host namespace. A tenant child's Openstack is not: the child installs
the Openstack component as `registerOnly` (`chart/templates/vcluster.yaml`, child installer components) and its own core-provider
serves the `Openstack` kind **inside the child's API server**. This chart configures no `sync.toHost.customResources`, so vcluster
syncs only the pods (and the objects they reference) to the host: the host admission chain sees the child's workload pods, never the
child's `Openstack` object. Tenants may create only `selfservicekrateoes` on the host (`tenant-onboarding` `tenantRole.compositionResources`).
So for a child-created Openstack the toleration on the object must come from inside the child (the portal form or the object the
child admin applies); these policies are the host-side boundary for an Openstack object that exists on the host, and the kind test
proves them there. What stops another tenant's pool being reached from a child is, as before, the pod guard on the synced pods.

### Tests

`helm unittest tenant-placement` (rendered policies: scope, params, fail-closed, expression fragments) and
`hack/kind-composition-tolerations.sh` (workflow `composition-tolerations-kind`): a Kubernetes 1.36 apiserver evaluates the rendered
policies against a stand-in Openstack CRD with two served versions; the stored object is read back. Cases: mutate (absent, no spec,
`null`, present once, tenant extra kept, `tolerationSeconds`, another effect, second version, UPDATE, idempotent, undesignated
namespace untouched); refuse (no-key `Exists`, other tenant's pool, `Exists` on the pool key, componentValues without the pool
toleration, empty list, widening entry in componentValues, UPDATE); and a planted control (bindings removed: the refused object is
admitted unmutated). Not covered: a child DaemonSet reaching DESIRED > 0 needs the OpenStack operator and its images; that is checked
at the point of use by the blueprint owner's networking rerun.
