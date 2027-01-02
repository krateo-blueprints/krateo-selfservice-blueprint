---
type: Decision
title: Tenant onboarding (a human sign-in becomes a tenant namespace, which no policy can delete)
description: The tenant-onboarding platform chart, a Kyverno GeneratingPolicy that turns a human's authn session Secret into tenant-<username-label> with its RBAC and quota, never deletes a tenant, and replaces the hand-applied ClusterPolicy tenant-namespace-on-login.
tags: [onboarding, tenant, kyverno, generatingpolicy, authn, platform]
timestamp: 2026-11-12T00:00:00Z
---

# Tenant onboarding

## Why

Tenant namespaces used to come from a hand-applied Kyverno ClusterPolicy,
`tenant-namespace-on-login` (`kyverno.io/v1`, deprecated in Kyverno 1.19). It had four problems:

- **It onboarded every identity.** Service identities (authn, installer-core-provider,
  snowplow-seed, every core-provider mapping) and admins got tenants too.
- **It named the namespace after the session Secret.** authn#140 names that Secret after the
  exact username, dots included (`john.doe-clientconfig`). A namespace name cannot hold a dot.
  During the migration one person can also hold two Secrets, the legacy `johndoe-clientconfig`
  and the exact one.
- **It could delete every tenant.** Its rules use `synchronize: true`. Deleting a session Secret
  deletes that tenant, and deleting the policy deletes all of them.
- **No chart owned it.** Its generate rules are immutable once it is live.

## How

The `tenant-onboarding` chart (`oci://ghcr.io/krateo-blueprints/charts/tenant-onboarding`) is a
**platform singleton**. Whether it is installed is decided only by the installer's
`features.tenantOnboarding`. The chart has no off switch of its own: it renders the objects below at its defaults,
and `enabled: false` fails the render (the key is kept so existing values stay valid). It renders:

- GeneratingPolicy `krateo-tenant-onboarding` (`policies.kyverno.io/v1`);
- ClusterRole `krateo-tenant-onboarding:kyverno-background`, aggregated into Kyverno's
  background controller. It has **no delete verb**;
- ClusterRole `krateo-tenant-onboarding:kyverno-reports`, which grants Secret read. Kyverno 1.19.2
  reports a GeneratingPolicy ready only if its reports controller can read the trigger kind
  (kyverno/kyverno#18351). Turn it off with `kyvernoRbac.reportsControllerSecretRead: false`.

### Who is onboarded

The trigger is authn's session Secret in `krateo-system`, on CREATE or UPDATE (every sign-in) and
on every background scan (`generateExisting`, hourly by default). A Secret is onboarded only if
**all** of these hold. Anything else is skipped (fail-closed):

| Check | Source (authn#140) |
|---|---|
| label `authn.krateo.io/principal=human` | authn: basic/ldap/oauth/oidc are `human`; SA mappings are `service`, `agent` or `controller` |
| label `authn.krateo.io/username-label` present, a DNS label of at most 56 characters | authn: plumbing `usernames.Bounded(username, 56)` |
| name = annotation `authn.krateo.io/username` + `-clientconfig` | authn: the exact username, taken from the certificate CN |
| annotation `authn.krateo.io/groups` (one per line) includes a `tenantGroups` entry | authn (default `tenants`), so admins are skipped |
| a plain username's label equals the username | a consistency check on authn's stamp |
| the Secret name is at most 63 characters (a username of at most 50) | Kyverno 1.19.2 labels every generated object with the untruncated trigger name (`pkg/cel/libs/context.go:418`); a longer one would fail every write and retry forever |

The **canonical-name rule** gives each person exactly one tenant. A legacy Secret
(`johndoe-clientconfig` holding `john.doe`) never onboards. Deleting a legacy Secret therefore
touches no tenant.

**Legacy tenants bind the name-derived user.** The legacy policy took the RoleBinding subject from
the Secret's name, so john.doe's legacy `johndoe-clientconfig` produced `tenant-johndoe` bound to
user `johndoe`. A different person who later signs in as `johndoe` holds that legacy tenant through
the old binding. This policy neither causes nor repairs it: it never touches a namespace it did not
generate. Wherever a legacy Secret's name differs from its real username, rebind or retire that
legacy tenant before the derived name can be claimed.

### What is generated

| Object | Content |
|---|---|
| Namespace `tenant-<username-label>` | label `krateo.io/tenant=true`; label `krateo.io/tenant-user=<username>` when it fits (≤63); annotation `krateo.io/tenant-username=<username>` (the source of truth) |
| Role `tenant-composition-role` | `role.rules` (composition.krateo.io read on every kind, templates.krateo.io read, and the service desk: create/read `zendeskrequests`, read `zendeskrequestconfigurations`, and `get`, `list` on `auditrecords.audit.krateo.io`, see [Audit records](#audit-records)), plus one rule that writes (create, update, patch, delete) `composition.krateo.io` only for the kinds in `tenantRole.compositionResources` (default `selfservicekrateoes`; see [Which composition kinds a tenant may launch](#which-composition-kinds-a-tenant-may-launch)) |
| RoleBinding `tenant-composition-rolebinding` | subject `User <exact username>` |
| LimitRange `tenant-default-requests` | `limitRange.defaultRequest` |
| ResourceQuota `tenant-quota` | `resourceQuota.hard` (requests only), plus the room for the control plane's rollout ([below](#quota-for-an-etcd-childs-rollout)) |

`Bounded(u, 56)` behaves as follows:
- It returns `u` itself when `u` is a DNS label of at most 56 characters with no `--`. This covers
  every existing tenant, so no tenant is renamed.
- Otherwise it returns a prefix, then `--`, then 12 hex digits of sha256(u):
  - `john.doe` becomes `john-doe--30f69670bba2`;
  - 57 × `a` becomes 42 × `a` + `--f13b2d724659`.

Plain results never contain `--` and hashed results always do, so they never collide. The hash
has one implementation, in plumbing; the policy only reads the label.

**Consumers never derive a namespace name.** They select `krateo.io/tenant=true` and read
`krateo.io/tenant-username`.

### Which composition kinds a tenant may launch

A tenant Role reads every kind in `composition.krateo.io` (`get`, `list`, `watch`) but **writes** (`create`,
`update`, `patch`, `delete`) only the kinds in `tenantRole.compositionResources`, an explicit allow-list of
resource plurals. The default is exactly `[selfservicekrateoes]`, the one kind tenants create on the parent
(the `vcluster` compositions beside it are created by the composition controller, not by a tenant). There is no
wildcard: a tenant that could create any kind an admin registers could launch a blueprint whose resources land
outside its namespace, escaping the tenant quota and isolation.

- **A new tenant-launchable kind is opt-in.** Add its plural to `tenantRole.compositionResources` only after
  confirming that every resource its composition creates stays inside the tenant's namespace and counts against
  the tenant's quota and limits.
- **Kinds a tenant Role may not write.** `tenantRole.refusedCompositionResources` is a platform setting. The default is the list
  the `tenant` chart never offers (`tenant/files/never-offered.yaml`: the platform's own kinds, account blueprints, OpenStack and its components) without `selfservicekrateoes`. Account blueprints can't be offered to tenants. The render fails when one of its kinds is in `tenantRole.compositionResources`, or
  is written by a `role.rules` entry (subresources included); reading it is not affected. `[]` refuses nothing and has
  to be written out. `resourceQuota.overrides`, the only per-namespace setting, sizes quota and names no kind.
- **Validated at render:** non-empty, no duplicates, DNS-1123 plural names, no `*`. A `role.rules` entry that
  writes `composition.krateo.io` on `*` is refused too, since it would bypass the list.
- **The Kyverno background controller** is granted the same write rule (RBAC escalation prevention), so the list
  and the controller's grant cannot differ.
- **Existing tenants.** The Role is generated with server-side apply and `synchronize` off, which still updates
  what the policy owns on the tenant's next sign-in (an UPDATE of its session Secret) or the next background
  scan (`generateExisting`). The Role is rewritten in place (same UID), not recreated; `hack/migrate-from-legacy-e2e.sh`
  puts a tenant back on the old wildcard Role and checks it is narrowed that way. Until a tenant's next sign-in or
  scan, its Role still carries the old wildcard.

### Audit records

A tenant Role grants `get` and `list` on `auditrecords` in `audit.krateo.io`, in the tenant's own namespace only
(a rule of `role.rules`, so Kyverno's background controller holds it too). **Why:** the platform's audit views read
the audit store and include a namespace's rows if and only if the caller may `list auditrecords.audit.krateo.io` in
that namespace (one access review per caller). Without the grant a tenant's "Recent changes" card is empty. The grant
is read-only (no `watch`: the views query, they do not stream), and it is namespace-scoped, so a tenant sees no other
namespace's rows. The migration e2e asserts it: yes in the tenant's namespace, no in another tenant's and in
`krateo-system`.

### Base quota size

`resourceQuota.hard` is `pods` 120, `requests.cpu` 16, `requests.memory` 24Gi, `persistentvolumeclaims` 10, the same for every
tenant unless an admin sets a per-tenant override (next section); the policy renders the quota from values.

Why 120 and 16: a child that runs the agent fleet measured 94 of 100 pods and 12795m of 14 CPU requested. The child agent
gateway adds 9 pods, 510m and 960Mi, and a rollout needs one more pod of the largest size (1 pod, 1000m, 1Gi) beside the old one.

| | pods | requests.cpu |
|---|---|---|
| in use | 94 | 12795m |
| + agent gateway | 103 | 13305m |
| + one rollout surge pod | 104 | 14305m |
| old quota | 100 (refused) | 14000m (refused) |
| new quota | 120 (16 spare) | 16000m (1695m spare) |

Memory stays at 24Gi: the gateway and a surge pod add under 2Gi, which the existing headroom covers. An etcd child's
control-plane surge below is added on top of these values, not taken out of them.

### Per-tenant quota

`resourceQuota.overrides` gives named tenant namespaces a different quota; every other tenant keeps `resourceQuota.hard`.
It is a map from the tenant namespace name (`tenant-<username-label>`) to the resources that namespace gets instead of the
defaults:

```yaml
resourceQuota:
  overrides:
    tenant-example:
      requests.memory: 32Gi
      requests.cpu: "20"
      persistentvolumeclaims: "16"
      pods: "160"
```

- **Partial.** Each key replaces that resource's default for that namespace only. A resource the override does not name keeps
  the default. The keys are the ones in `hard`: `persistentvolumeclaims`, `pods`, `requests.cpu`, `requests.memory`; values are
  quantity strings. An override may not be empty, and may not name a resource that `hard` does not set (the render fails).
- **The etcd surge applies on top**, exactly as for any tenant (see below): an override of `requests.cpu: "20"` with one etcd
  child grants `20000m` plus the child's surge pod.
- **Existing tenants follow.** The policy is regenerated from values on every sign-in and background scan, and updates the quota
  it owns, so changing `overrides` and rolling reaches an existing tenant's `tenant-quota` on its next sign-in or scan, not only
  new tenants. Removing a namespace from `overrides` brings its quota back to `hard` the same way. A quota lowered below current
  usage evicts nothing.
- **Admin-only.** It is a chart value, set through the installer's `componentValues` for this component. A tenant has no verb on
  it, and the chart adds no RBAC for it.
- **Validation.** Namespace names must be DNS-1123 labels (at most 63 characters); the schema and the render refuse an unknown
  resource key, a value that is not a quantity string, and an empty override.

### Quota for an etcd child's rollout

A child created with `datastore: etcd` runs its control plane as a Deployment. vcluster 0.36 rolls
it with `maxSurge: 1, maxUnavailable: 0`, so an upgrade needs a second control-plane pod beside the
old one. The tenant quota (`requests.cpu` 14, about 12.8 in use) refused that pod, and the rollout
sat at a quota refusal indefinitely. The quota now includes room for it.

- **Where.** In the `tenant-quota` this policy generates. A second ResourceQuota would not help, since
  every quota applies and none can raise another's limit.
- **How the policy knows a child is on etcd.** From what is deployed in the tenant namespace, not
  from the composition's `datastore` field (an older served version prunes that field; the
  selfservice chart already lets the namespace decide). An etcd child is a Deployment `<child>` with
  a StatefulSet `<child>-etcd` beside it, **and** a `Vcluster` composition (`vclusters.composition.krateo.io`) in the
  same namespace whose label `krateo.io/release-name` is `<child>`. The selfservice chart sets that label on every
  child, and the composition controller installs the control plane under that name. A SQLite child is only a
  StatefulSet.
- **Why a tenant can't fake one.** Names alone would let anyone who can create a Deployment raise the
  quota (a template asking for 1000 CPU, no replicas, plus an empty `<child>-etcd` StatefulSet), so a
  child counts only when a `Vcluster` names it. A tenant may not write that kind: it is on
  `tenantRole.refusedCompositionResources`, and the render refuses a tenant Role that would allow it. No Secret is
  read for this. A platform that gives tenants the right to write `vclusters` by other means also lets them raise
  their quota, by at most `resourceQuota.etcdSurge.max` per child.
- **Which version is read.** The kind gets a new version with each new chart version, so the policy reads the kind's
  CustomResourceDefinition first and lists through a version it serves (any served version lists every object; the
  placeholder version `vacuum` is never used). On a cluster without the kind there is no child, and sign-ins work as usual.
  **To check on a cluster:** `kubectl get vclusters.composition.krateo.io -n <tenant namespace> -L krateo.io/release-name`
  shows the name of the control-plane Deployment for every child.
- **Per etcd child, not per tenant.** Children can roll at the same time, and each needs its own
  surge pod. A tenant with N etcd children gets N surge pods, and every tenant at least the reserve.
- **How much.** One pod per etcd child, sized by reading the control-plane Deployment's own pod
  template: the larger of the sum of its containers' requests and its largest init container, with a
  container that sets no request charged the LimitRange default. Each child then adds the smaller of
  that and `resourceQuota.etcdSurge.max` (default 2250m CPU and 3136Mi: the control plane's own 3Gi request plus 64Mi, which covers a container with no request being charged the
  `limitRange.defaultRequest` 50m and 64Mi; the CPU cap dates from a 2 CPU request and stays, it only bounds). The cap bounds what any one child can add, whatever its
  Deployment says. `requests.cpu`, `requests.memory` and `pods` grow; `persistentvolumeclaims` does not
  (the surge pod has no disk). `hack/kyverno-test.sh` fails if the cap is below the selfservice chart's
  control-plane request, so raising one without the other is caught in CI. CPU is converted to
  millicores and rounded to the nearest one, once per pod (after summing the containers and taking the init maximum, so the result does not depend on how many containers there are). Measured with the Kyverno CLI 1.19.2: with truncation
  instead, a container at 4007m read as 4006m and one at 32300m as 32299m, while every value from 1m
  to 3000m read correctly. Under the default cap a surge is at most 2250m, so this only matters when
  the cap is raised; `tests/kyverno-rounding` runs both values with the cap at 64 CPU.
- **The default charge comes from `.Values.limitRange.defaultRequest`, not the live LimitRange.** This
  chart generates both, so they agree; if someone edits a tenant's LimitRange by hand the quota math
  does not follow it (the next scan restores the LimitRange).
- **A failed listing is not read as "no child".** Kyverno's CEL has no try, so a failed list
  (RBAC missing, API down) errors the whole evaluation: nothing is generated or changed on that scan,
  existing objects stay as they are, and the next sign-in or scan retries. That is visible in
  Kyverno's policy reports and logs rather than folded into a base quota. It also means a missing
  `apps`, `vclusters` or CustomResourceDefinition read grant stops onboarding of new tenants until it is fixed, which is why the
  grants ship in this chart.
- **An under-grant is visible.** When a live control plane asks for more than the cap, the quota
  grows by less than its pod needs and the rollout stalls at a quota refusal. The generated
  `tenant-quota` therefore carries the annotation `krateo.io/etcd-surge`, one entry per counted
  child: `child1: cpu 100000m read, 2250m granted; memory ... read, ... granted (CAPPED)`. Read it
  with `kubectl get resourcequota tenant-quota -n <tenant namespace> -o yaml`. It exists only while
  an etcd child, or a pair described next, does. Its entries are sorted by text, so the
  annotation is the same on every scan: the lists the policy reads come back in no fixed order, and an
  unsorted report flapped in CI, which would have updated the quota on every scan.
- **A composition is the only supported arrival path.** Every child is one, so a `Vcluster` always names its control
  plane. If a Deployment `<x>` and a StatefulSet `<x>-etcd` exist without one, they are not counted and get no surge. The annotation
  says so, as `<x>: not counted (no Vcluster composition)`, so a roll that stalls at a quota refusal
  can be traced to it instead of staying silent.
- **A tenant with no etcd child** (no platform yet, or one on SQLite) has the same room: 750m CPU, 3Gi of memory and 1 pod more
  than `resourceQuota.hard`, which it does not need. An existing quota is never made smaller by this. `resourceQuota.etcdSurge.enabled: false` turns the growth
  off, and the quota is `resourceQuota.hard` character for character.
- **When the etcd child is deleted**, its Deployment and StatefulSet go, and the next sign-in or
  background scan regenerates the quota at `resourceQuota.hard` plus the reserve. It shrinks at the next scan, not at the
  deletion (a deletion is not a trigger), and a quota below current usage evicts nothing.
- **The room is there from the start.** It is there from the customer's creation (`resourceQuota.etcdSurge.reserve`, one control
  plane's request, which CI holds equal to the selfservice chart's); an offer can need it within minutes. A second control plane is
  counted at the next sign-in or hourly evaluation.
- **It does not create CPU.** The surge pod also needs a node with room. A refusal by the quota is
  invisible to the node autoscaler, while a surge pod that passes the quota and finds no node is
  Pending and makes the autoscaler add one. The rollout then completes on capacity the platform
  provisions, instead of failing quietly at the quota.
- **Needs** get/list/watch on `apps` Deployments and StatefulSets, `list` on `vclusters.composition.krateo.io` and `get` on
  that kind's CustomResourceDefinition by name (granted in `templates/rbac.yaml`), still no delete verb.

### The name the portal shows for a tenant

The portal shows a tenant by `krateo.io/display-name` on its Namespace ("Acme S.p.A."), then by the label `krateo.io/tenant-user`, then by the
namespace's name; a portal that does not know the annotation ignores it. **The policy never writes it and never removes it**: it does not know
the name (the session Secret carries none), and the policy's server-side apply sets only its own fields, so an annotation an administrator adds
stays through later sign-ins and background scans (`hack/prepared-tenant-e2e.sh`, step 7, proves it on a namespace the policy created and on a
prepared one).

- **Who writes it:** an administrator, with the administrator's own token (the portal's rename action on the Tenants card, or `kubectl annotate
  namespace tenant-<user> krateo.io/display-name="Acme S.p.A."`). A customer cannot: a Namespace is cluster-scoped, a tenant holds only a namespaced
  Role, and tenants never get a ClusterRole. `hack/prepared-tenant-e2e.sh` (step 7) asks the API server as the customer (`patch` and `update` on its own
  Namespace, and on somebody else's: refused) and, as a positive control, as a cluster administrator.
- **What it may say:** decided by the namespace guard of the platform (the administrators' write guard on tenant namespaces), not by this chart; this
  chart never checks the value.
- **Where the name comes from:** the access request's `company` is what the person typed, so it is a suggestion for the administrator, never copied
  automatically. Removing the annotation is allowed (an administrator, `kubectl annotate namespace tenant-<user> krateo.io/display-name-`, or the rename action with an empty value) and means "back to the namespace's name": the portal falls back to the label `krateo.io/tenant-user`, then to the name. The policy never restores it.

### An administrator prepares a tenant

An administrator may make a tenant's namespace before the person first signs in, to reserve the name or to set what the policy does
not (the plan, for example). The policy never adopts and never squats, so the order matters:

1. **Reserve the name.** The tenant namespace is `tenant-<username-label>` (the username itself for a plain DNS label of at most 56
   characters). Check that it does not exist: `kubectl get namespace tenant-<user>`. If it exists, look at its annotation
   `krateo.io/tenant-username`: if it names somebody else, choose another name, because the policy generates nothing into it
   (that is the guard, not a fault). The reservation is the session Secret `<user>-clientconfig` in `krateo-system`, type `Opaque`,
   **annotations only, no labels, no data**:
   - `authn.krateo.io/username: <user>`
   - `authn.krateo.io/claim: '["<method>","<issuer>","<subject>"]'`: a JSON array of three strings, **no spaces** after the commas
     (for example `'["oidc","https://issuer.example/realms/x","00000000-0000-0000-0000-000000000001"]'`).
   Without labels the policy never matches it, so nothing is generated yet.
   **Why the reservation comes first.** authn refuses a person's first sign-in (403, `UsernameUnavailable`) when a RoleBinding or
   ClusterRoleBinding already names that user and no claim exists for it. A prepared tenant gets such bindings quickly (a cost reader,
   for example), so the reservation comes before the namespace and before any role for the person. Rights given through groups are not
   affected.
   **Where the three claim values come from.** `<method>` is the kind of sign-in (for example `oidc`). `<issuer>` is the field `issuer`
   of the provider's `/.well-known/openid-configuration`. `<subject>` is the person's id at the provider (for an account made through
   our objects, the GroupMembership's `status.userId`). Compare them by program against the provider's answer, not by eye. If the claim
   is wrong the person is refused; correct the annotation, and never delete the Secret for that.
2. **Create the namespace** with the labels and annotations the policy itself writes, plus what you want to keep:
   labels `krateo.io/tenant=true` and `krateo.io/tenant-user=<user>`, annotation `krateo.io/tenant-username=<user>` (this one is what
   makes it the user's), and for example `llm.krateo.io/plan=standard`.
3. **First sign-in.** authn updates the reserved Secret in one update with the labels `authn.krateo.io/principal=human` and
   `authn.krateo.io/username-label=<user>`, the groups annotation and the data. That update generates Role, RoleBinding,
   LimitRange and ResourceQuota in the prepared namespace within seconds.

The namespace itself is never changed by the policy: same UID, your labels and annotations as you wrote them, no Kyverno labels added.
Another sign-in or a background scan changes nothing that is there and restores a deleted object of the four (a scan runs when the policy
spec changes and hourly, not when the policy is only annotated). Without step 2 the policy creates the namespace itself.

**Never delete** the prepared namespace, the reserved Secret before the first sign-in, or the four generated objects by hand to "redo"
a tenant: deleting the namespace deletes everything the tenant has made in it. A missing generated object is restored by the next
sign-in or scan.

What the CI job proves (`tenant-onboarding/hack/prepared-tenant-e2e.sh`, workflow `tenant-onboarding-prepared-kind`): the reserved Secret
alone generates nothing; the first sign-in update generates the four objects and leaves the namespace byte-identical in UID, labels and
annotations; the RoleBinding names exactly the reserved username; a namespace that names somebody else gets nothing, also after repeated
sign-ins; a second sign-in and a scan change and double nothing; with no namespace beforehand the policy creates it. authn itself does not
run in the job, so its own refusal of a claim on a name already reserved is not part of this proof.

### The owner's membership is bound to the account's id

The policy records on the tenant namespace which account the owner is, so that the owner's `GroupMembership` in the platform's identity
provider is bound to the account's id.

- **Source.** The session Secret's annotation `authn.krateo.io/claim`: a JSON array of exactly three strings, strategy, issuer and the
  account's id. Only the annotation is read, never the Secret's data. It counts only when the Secret's strategy annotation and the claim's
  strategy are both `oidc` and the id is not empty, at most 255 characters and free of control characters (the identity provider decides its form; it is never put into a label); a Secret with no claim, another strategy, a claim of another shape or another kind of id
  records nothing (step-up and delegated Secrets never get here: `is-canonical` admits only `<username>-clientconfig`, and a reservation has
  no strategy).
- **Written once.** The namespace gets `krateo.io/tenant-account-issuer` and `krateo.io/tenant-account-id`, at the owner's first sign-in, or at
  the next sign-in or scan of an existing tenant. A namespace that already carries a pair keeps it: the apply sends the existing values back
  unchanged. A claim that names another pair is not written; the namespace is marked `krateo.io/tenant-account-conflict: "true"` and an
  administrator decides (a change of owner is a separate procedure).
- **Who may write the marks.** The ValidatingAdmissionPolicy `krateo-tenant-account-marks` (`templates/account-marks.yaml`) refuses any
  create or update of a namespace that changes one of the three annotations unless the request comes from an account in
  `accountMarks.writers` (default: Kyverno's background controller). Customers, their ServiceAccounts, portal administrators and the cluster
  administrator are refused; everything else about a namespace is untouched. `hack/account-marks-e2e.sh` (workflow
  `tenant-onboarding-account-marks-kind`) proves each of these on a kind cluster.
- **The owner's name.** The annotation `krateo.io/tenant-username` has its own validation in the same policy. It may be set when a namespace
  is created, by whoever may create one (a prepared area carries it from the start). On an existing namespace every change, removal or later
  addition is refused unless the request comes from an account in `accountMarks.writers`; an empty value counts as absent, and any other
  annotation stays free. The owner's name on a tenant namespace is changed only by the onboarding policy. The refusal names the field and who
  writes it, never a value. To record the name on a legacy namespace by hand (the migration runbook does it before the chart is installed), do it before the chart is
  installed, or add your account to `accountMarks.writers` for the length of that step.
- **Restoring a namespace.** A namespace created or restored WITH these marks by any other account is refused too. For the length of a
  restore, add the restoring account to `accountMarks.writers` (a platform administrator's change of the chart's values) and remove it
  afterwards; the policy is not loosened for anybody else.
- **The conflict mark stays.** Once `krateo.io/tenant-account-conflict` is `"true"`, every later sign-in sends it back unchanged,
  also one with the first account; only an account in `accountMarks.writers` removes it.
- **A deleted account.** With `trigger: person` (docs/sign-in-trigger.md) the namespace of a retired username (`status.retiredAt`, authn 0.123.0) gets the
  annotation `krateo.io/tenant-retired`, and the account's issuer, id and conflict mark leave it in the same update. Role, quota and content stay. Nobody
  can change the annotation afterwards, and a later person of the same name gets nothing until an administrator has deleted the namespace.
  If a second account of that name had been noted as a conflict, the recorded account leaves the namespace too: the whole name is retired, so neither
  can sign in with it.
  Outside that update nobody can remove a complete pair of issuer and id. A sign-in that names no account (a password, for example) keeps it.
- **Who reads them.** The selfservice chart, for the platform key `parent-sso-membership-by-id` (docs/configuration.md).

### What it never does

- **It never deletes.** `synchronize` is off. In Kyverno 1.19.2 every GeneratingPolicy path that
  deletes downstream objects is gated on synchronize:
  - a trigger is deleted;
  - an UPDATE makes a trigger stop matching;
  - stale-set cleanup;
  - the policy is deleted.

  `orphanDownstreamOnPolicyDelete` is on too. The policy still creates what is missing and updates
  what it owns on every sign-in and every scan. Revocation and teardown are explicit:
  identity-lifecycle and the trial-reaper own them.
- **It never adopts.** Kyverno writes an existing object only if it carries this policy's name and
  this trigger's UID labels (`pkg/cel/libs/context.go`).
- **It never squats.** Both Apply calls render nothing when the namespace exists and its
  `krateo.io/tenant-username` names someone else.

## Handover from `tenant-namespace-on-login`

The commands, verification and stop points are in the runbook [tenant-onboarding-migration](./tenant-onboarding-migration.md),
whose command blocks a CI job executes on kind. The order matters. Each step is verified before the next one starts.

1. **Inventory**, read only: classify every session Secret and tenant namespace.
2. **Orphan.** Add `generate.orphanDownstreamOnPolicyDelete: true` to all five legacy rules. In
   Kyverno 1.19.2 the field is mutable, and adding it deletes nothing.
3. **Delete the legacy policy.** Verify that every tenant namespace, its objects and its contents
   keep their UIDs.
4. **Roll out authn #140** with its backfill. The backfill must not run while the legacy policy
   exists: its UPDATEs would fire it.
5. **Annotate each legacy human tenant namespace** with `krateo.io/tenant-username`.
6. **Delete the four namespaced objects** of each eligible human tenant. Never delete the namespace.
7. **Install this chart** (turn on `features.tenantOnboarding`). `generateExisting` regenerates those objects as managed ones.
8. **Drop `delete` on namespaces from every Kyverno role** (non-aggregated roles only; the
   aggregated `kyverno:background-controller` follows). Onboarding, restoring a deleted object and
   deleting this policy all work without it.

The chart **refuses to render while the legacy policy exists** (`refuseWhileLegacyPolicyExists`).
This is a lookup, so it applies only on a real install.

**Rollback:** never re-apply the legacy policy. Deleting this policy deletes nothing, and
re-applying it re-manages its own objects.

## Tests

- `helm unittest tenant-onboarding`: the render at defaults, `enabled: false` failing, the legacy-policy guard
  and the RBAC (no delete).
- `tenant-onboarding/hack/kyverno-test.sh` runs the kyverno CLI (v1.19.2) against the rendered
  policy. The username-label values are plumbing's pinned `Bounded` vectors. It covers:
  - who is onboarded: plain, dotted, `--`, a 50-character username (Secret name exactly 63), multi-group;
  - who is skipped: the legacy pair, admin, service, agent, unlabelled, no username, no groups,
    step-up, a wrong or malformed label, usernames of 51, 57 and 70 characters;
  - exactly what is generated;
  - the ownership guard, as a differential against a control.
- Mutation-checked: removing any single match condition, or the objectSelector, fails the suite.
- The 50-character limit was found on a real cluster (the CLI does not validate labels): a 70-character
  username's Namespace was refused by the API server for its `generate.kyverno.io/trigger-name` label.
- The handover is proven end to end on disposable GKE clusters with Kyverno 1.19.2, demo's legacy
  policy and demo's Kyverno roles. Run 2 (2026-11-13, this chart at the PR head, trial-reaper from
  #110): 41 checks pass, none fail. Each tenant carries a PVC, a ConfigMap and a Deployment, and
  survival is measured by UID. Covered:
  - instrument controls: a trigger delete under the legacy policy deletes its tenant, and a
    non-orphaned policy delete deletes its namespaces (so the hazard is real on the test cluster);
  - steps 2 and 3: every namespace, object and content keeps its UID across 2 background scans;
  - with no policy live, a trigger delete and authn's backfill UPDATEs change nothing;
  - step 7 regenerates the four objects in about 10 s, and the only new tenant is the exact
    `john.doe`'s;
  - the onboarding matrix above, live, plus the ownership guard on a pre-existing namespace;
  - no deletion on a trigger delete, a groups loss or a narrowed `tenantGroups`; a deleted Role and
    an edited quota are restored within one scan;
  - deleting and re-creating this policy deletes nothing and re-manages its objects;
  - the fixed trial-reaper teardown removes the tenant and its Secret, with no recreate over 3 scans;
  - step 8: the background controller's ServiceAccount cannot delete a namespace, and onboarding,
    restore and policy delete still pass.
