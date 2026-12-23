---
type: Configuration
title: Readers of a tenant's own portal
description: Accounts that may sign in at one tenant's own portal and only read there; the platform key, what the chart renders, what a reader sees, and why the platform's own portal refuses them.
resource: oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo
tags: [sso, keycloak, rbac, portal, readers]
timestamp: 2026-12-22T00:00:00Z
---

# Readers of a tenant's own portal

A tenant can have accounts that read its portal and nothing else: a colleague, a monitoring job. Today the one group that
may sign in at a tenant's portal is also its administrator (`child:<owner>.<instance>:member`, cluster-admin inside the child). The
readers are a second group with no write right.

The platform decides, not the tenant: the platform key `parent-sso-readers` in `krateo-system/selfservice-platform`
(see [configuration.md](configuration.md)), `<owner>.<instance>=<username>:<keycloak-user-id>`, comma-separated (the id is a UUID and required). There is no composition value, so a tenant
cannot give itself a reader. Needs parent SSO (`parent-sso-enabled`) and portal 1.8.314 or later with frontend 1.8.235 or later: an older portal would say "not found here" where a reader's page cannot check something, instead of "can not be checked with your access".

## What is rendered, for a tenant that has an entry

On the platform, in the tenant's host namespace (`parent-sso.yaml`):

- a Keycloak group `child:<owner>.<instance>:reader`, a top-level group in the same realm as the member group;
- one `GroupMembership` per listed account (identity-lifecycle, the same hook as the owner's membership), with `spec.expectedUserId` set to the listed id: the controller makes the membership only for that id (another id under the name: nobody is joined and nobody is removed at deletion, phase `WaitingForUser`, condition reason `UserIDMismatch`; no account yet: it waits, phase `WaitingForUser`, reason `UserNotFound`; the field is optional in the CRD, at most 255 characters). The field cannot be changed on an existing object, so the object's name carries a short hash of the id: another id is another object. The account itself is not
  made here: it lives in the realm, and a membership for an account that does not exist yet waits until it does.

Inside the child (`child-parent-sso`, one release with the OIDCConfig):

- the OIDCConfig admits the reader group (`allowedGroups`: member and reader); `adminGroups` is unchanged, so a reader is never an admin;
- a ClusterRole `parent-sso-reader` of the chart's own and a ClusterRoleBinding `parent-sso-readers` to it. The role lists its
  resources one by one with the verbs `get`, `list`, `watch`. There is no `*`, no Secret, no workload object (pods, deployments and the like: an environment value can hold a password), no exec, no logs, no proxy, nothing that
  writes, and none of the cluster's `view`, `edit` or `admin` (those grow with every CRD; this list does not). The compositions
  themselves (`composition.krateo.io`) are not in it: a composition's spec holds what its tenant typed, which can include a
  password. `hack/check-reader-role.py` fails CI on a Secret, a `*` or any other verb, and `child-parent-sso/tests/reader_role_test.yaml` pins the whole list;
- in the child installer's componentValues, `readerGroups` for the portal shell and for exactly these pages: dashboard,
  marketplace, blueprints, incidents, alerts. Not observability, compositions or audit, not settings, onboarding, reviews, builders, access requests or the
  service desk. Never add observability to the list: it shows traces, error log lines, service levels and usage of the whole platform without a filter per person, and is meant for administrators only. The list is the child's `admins`, the member group and the reader group. A page needs three grants for a reader (the
  shell floor, the page's own `readerGroups`, and the reads its RESTActions make as the caller); the three are these.

Nothing is rendered without an entry: the platform key absent, empty, or naming only other tenants leaves the render as it was
(`chart/tests/parent_sso_readers_absent_test.yaml`, `..._other_tenant_test.yaml`).

## The platform's own portal refuses a reader

The platform's authn lists the groups it admits (on OVH `/admins`, `/devs`, `/sre`, `/tenants`). An account that is only in
`child:<owner>.<instance>:reader` is refused there with `GroupNotAllowed`. That is intended: the account reads one tenant and has no
namespace, trial or tenant on the platform (tenant onboarding acts only on sessions in `tenants`). Do not add the reader group to the
platform's `allowedGroups`.

## What a reader sees

Measured on a kind cluster with the child installer at the pin this chart uses (0.3.937), the installer values and the `child-parent-sso`
release both rendered by this chart from a platform ConfigMap that lists the reader, and a basic-auth account in the reader group (authn
puts the same group string in the token and the certificate as a parent sign-in does). Every page was walked through snowplow as the
reader and as an admin, widget by widget, and the RESTActions behind them were called as both and compared.

- **The sidebar** shows exactly five entries: Dashboard, Blueprints, Marketplace, Incidents, Alerts. An admin sees fifteen.
- **The same widgets, the same data as an admin:** marketplace, blueprints (the catalog), incidents, alerts and the detail pages of those. The only widgets the reader is refused
  are the write actions (delete, edit, pause, restart, scale, create, the layout save), which render disabled or absent.
- **Less data than an admin, by design:** the blueprint detail page loses its controller replica count, and everything built from the compositions themselves is empty, as they are not readable: the dashboard tiles that summarise compositions and the "create from blueprint" lists (they need the right to create). Readers don't see events, because their text can contain values from a configuration; the notification bell stays empty. Kinds whose messages can contain configuration values are left out of the role, and so is everything no page of the list reads as the caller (namespaces, resourcequotas, customresourcedefinitions); the role is the seven ConfigMaps by name, compositiondefinitions, alerts and incidents. If somebody should audit a customer's platform, that becomes a kind of its own later (id `auditor`), with its own right to the audit records.
- **Known limit:** in portal 1.8.314 the incident page still says "not applied yet" to a reader, where it should say "not visible".
- **Refused (403 at the page):** settings, reviews, builders, agents, clusters, resources, search, blueprint onboarding, the
  service desk. They are not in the sidebar either.
- **Access reviews** (SubjectAccessReview as the reader, 720 checks: ten writing verbs, `*`, `impersonate`, `bind`, `escalate`, `approve`
  and `sign`, over 36 resources, at cluster scope and in `krateo-system`): none allowed. Secrets: get, list and watch denied cluster-wide and
  in `krateo-system`. Pod exec, logs and port-forward denied. The reads allowed at cluster scope are exactly the role's list, every one
  of them granted by `parent-sso-readers` and nothing else; the reader's own certificate gives the same answers.

A reader's page loads therefore measure faster than a person's would (the composition tiles are empty), which matters for a monitoring account that measures page speed.

Making the compositions readable is a separate decision: their kinds are created per blueprint, so a fixed list cannot name them,
and a composition's spec holds what the tenant typed.

## Upgrading a tenant

Setting the key for a tenant changes that tenant's Installer values and the `parent-sso` release, so its control plane restarts once
(about a minute; etcd and data untouched), the same restart every selfservice upgrade of a tenant causes. Removing the entry reverses it
the same way: the reader group stops being admitted at the next restart of that release. The Keycloak group and the memberships are
deleted with their objects.


## Where the account's id comes from

- For a person: `status.keycloakUserId` of their invitation. `status.userId` of an existing membership only says who holds the name NOW; do not copy it.
- For a machine account (the monitoring account): an account declared in the realm's values has a `KeycloakUser` object, and its `status.id` is the id to use.
  **Caution:** if an account of that name already existed when it was declared, the object may have taken it over, and `status.id` is then that older account's.
  Declare the machine account before anybody can choose names, or check once that it was newly created.

## The groups a person can be given: `krateo-access-groups`

The child carries a ConfigMap `krateo-system/krateo-access-groups` (label `krateo.io/access-groups: "true"`, key `groups`), a JSON list of
`{id, names, label}`, for the portal's "share with a group": a freely typed group would give nobody anything, because a sign-in admits only the child's
`allowedGroups`. It is built from the same values as the OIDCConfig's `allowedGroups` (member names are `allowedGroups` minus `readerGroups`, reader names are
`readerGroups`), so the two cannot differ; `tests/access_groups_test.yaml` pins it.

- **The contract.** `id` is `member` or `reader`; **these ids are fixed for ever and never reused** for anything else (a page translates by id).
  `names` is every spelling of the group a token can carry (bare, with a leading slash, both while the platform is in the dual form), compared exactly.
  `label` is the English name. `reader` is present only when readers are listed.
- **Always rendered**, with `[]` when there is nothing to offer, never left out.
- **Readable** by the child's administrators (cluster-admin) and by the readers (the reader role reads it by name, nothing else in `krateo-system`).

## Which groups carry rights in a child, and `onlyAllowedGroups`

Everything a person can do in a child comes from the groups in their token. These are the groups the chart hands the child, and where each ends up:

| Group | Where it carries rights |
|---|---|
| the tenant's member group (`child:<owner>.<instance>:member`, both spellings in the dual form) | cluster-admin (`parent-sso-admins`); the agent gateway's write tools (`toolWriters`) and, with agents, its gates; the service desk requesters; the platform status page; the step-up admin group; the OpenStack platform-neutron readers |
| the tenant's reader group (`...:reader`), only when readers are listed | the read role `parent-sso-reader`; the reader grants of the portal shell and of five pages; the platform status page is NOT among them |
| the platform's admin groups (`admin-groups`, default `admins`) | the portal's own cluster-admin binding for `admins`, the service desk and status page defaults, the reader pages' default list |

With the OIDCConfig's `onlyAllowedGroups` on (authn 0.83.0 and later, always set for a child), a token carries only the groups listed in `allowedGroups`: the member group and the reader group. So:

- The member group and the reader group are in `allowedGroups`; every grant above that names them keeps working, and the customer's own administrator can do exactly what they could before.
- The platform's admin groups are **not** in `allowedGroups`: a platform administrator who signs in at a customer's portal arrives without `admins`, so the entries that name `admins` do nothing for an OIDC sign-in: a person of the platform does not get into a customer's platform by their platform group. The way in for a platform administrator who supports a customer is the break-glass account (a basic-auth user, not an OIDC sign-in, so unaffected).
- A group that is not in `allowedGroups` can be written into a share or a binding and will never match anyone: `krateo-access-groups` lists the groups that can.

## Agents and readers

A tenant with readers listed keeps its child's agents off until the agent gateway can limit its endpoints to the member group (`authorization.defaultSubjects`, planned for agentgateway-policies 0.8.31); the render refuses the combination and says so. When it exists, the groups to admit are the tenant's member group plus exactly the service groups that must keep working (`krateo:alert-provider`, and `krateo:nightly-review` if it is ever switched on), named, never "every service identity". Two things stay outside by design: the child's own break-glass admin account does not get the agents (it is for emergencies, and an emergency does not need an agent), and the kagent dashboard front door (`uiTokenHop`, off in our children) would need a rule of its own for its group `krateo:kagent-dashboard`.

## Rollout order (what goes first, what restarts)

`0.3.985` is the first installer tag that contains authn AND authn-crds 0.83.0 together and the core-provider version named with it (the number follows); the provider floor is keycloak-config-kog **0.29.0** (it serves `expectedUserId` on `KeycloakUserGroupMembership`; 0.28.0, the one on the platform today, does not) and `<IDENTITY_LIFECYCLE_VERSION>` is the first identity-lifecycle release with `GroupMembership.spec.expectedUserId` (on its main since 70133ee, no tag yet at the time of writing). The installer tag is filled into the chart's `selfservice-krateo.minInstallerAuthn` once it exists (the chart refuses a reader for a child installer below it); the
provider versions are checked on the cluster, not by number: the render refuses when the installed GroupMembership CRD has no `spec.expectedUserId`.

Platform side, once, in this order (each step is a roll of its own and is checked before the next):

1. **The child installer.** Raise `childKrateo.installer.version` in the ChildPlatformProfile to `0.3.985` (the platform's own installer needs nothing: the platform's
   portal never sets `onlyAllowedGroups`). This alone changes no tenant: the version is only read at the next render of a tenant.
2. **The provider and identity-lifecycle**: keycloak-config-kog >= 0.29.0 FIRST, on the cluster before identity-lifecycle (an identity-lifecycle that sets the field against an older provider leaves its memberships waiting), then identity-lifecycle `<IDENTITY_LIFECYCLE_VERSION>` (their CRDs first: an older CRD drops `expectedUserId` without a word; read
   `kubectl get crd groupmemberships.identity.krateo.io -o json | jq '.spec.versions[].schema.openAPIV3Schema.properties.spec.properties | has("expectedUserId")'` back before going on).
3. **selfservice 0.2.171** (this change). Rolling it makes every tenant with parent SSO re-render: its `parent-sso` release gets `onlyAllowedGroups: true`, and the tenant's
   control plane restarts once for about a minute (the same restart as any selfservice upgrade of a tenant). A tenant whose child installer is still older than
   `0.3.985` is NOT changed: its render is refused and the SelfserviceKrateo says why. Do one tenant first and watch it come back.
4. **A tenant's readers, one tenant at a time** (acme first): the account exists in the realm; its id is read as described above; the entry
   `<owner>.<instance>=<username>:<id>` is added to `parent-sso-readers` in `krateo-system/selfservice-platform`; the tenant's control plane restarts once more. The tenant must not have
   agents on (see above).
5. **Check as the account**, in the tenant's own portal: it signs in; `whoami` names the reader group and not `admins`; the pages of the reader list load; a page that is not on
   the list answers 403.

In the tenant (acme): nothing to do on its side. Its Installer values change in step 3 (the child's authn is the pin of `0.3.985`: it restarts once, which signs
everybody out) and in step 4 (the reader group is admitted).
