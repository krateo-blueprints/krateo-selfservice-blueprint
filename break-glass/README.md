# break-glass

Privileged access to the cluster API is presentable **only through the PAM gateway route**, and only while a **Grant** is active. A
gateway (the "pam-hop" proxy, built and released separately) authenticates a person's gateway token and forwards to the Kubernetes API
with a short-lived client certificate whose subject is `CN=krateo:pam:user:<username>`, `O=krateo:pam:<grant>`. authn issues that
certificate and writes it to Secret `pam-<grant>` (type `kubernetes.io/tls`) in `krateo-pam-credentials`. Everyday admin identities
hold **no** privileged binding: the only thing that gives the group `krateo:pam:<grant>` any right is the binding this chart's
controller creates while the grant is Active.

This chart owns:

1. the `Grant` CRD and the admission policy that decides who may request, approve, deny and revoke one;
2. a controller that binds, for the grant's duration, the group `krateo:pam:<grant>` and nothing else, and removes the binding and the
   Secret at expiry or revoke;
3. the `krateo-pam-credentials` namespace and its RBAC;
4. a policy on certificate signing requests.

It is a platform singleton. It needs no Kyverno and no webhook: the policies are `ValidatingAdmissionPolicy` objects evaluated inside the
API server (GA from Kubernetes 1.30).

## The Grant

Cluster-scoped, `breakglass.krateo.io/v1alpha1`, kind `Grant`.

```yaml
apiVersion: breakglass.krateo.io/v1alpha1
kind: Grant
metadata: {name: stuck-rollout-0412}        # a DNS-1123 label, at most 63 characters
spec:
  requester: alice                          # must equal the authenticated user filing it
  reason: "investigating a stuck rollout"   # required, never blank
  scope: cluster-admin                      # one of the scopes declared in values
  duration: 1h                              # Go duration of h, m, s; default 1h; 1m to 4h
status:                                     # a subresource
  phase: Requested | Approved | Active | Expired | Revoked | Denied
  approvedBy: bob
  approvedAt: ...                           # set by the controller on activation
  expiresAt: ...                            # approvedAt + duration, set by the controller
  revokedBy: ...
  deniedBy: ...
```

`spec` is immutable after create. A **scope** is a named, fixed choice declared in values: an elevated ClusterRole (bound with a
ClusterRoleBinding) or a Role in one namespace (bound with a RoleBinding there):

```yaml
scopes:
  - {name: cluster-admin, clusterRole: cluster-admin}
  - {name: view, clusterRole: view}
  - {name: payments-ops, role: {namespace: payments, name: ops-admin}}
```

The CRD's `scope` is an enum of these names, and the controller's RBAC carries `bind` on exactly these roles.

## Four eyes, and how approval is recorded

`ValidatingAdmissionPolicy krateo-break-glass-grants` (rendered from `templates/grant-policy.yaml`; every rule has its own message):

| Step | Who may write it |
|---|---|
| create | a member of `adminGroup`, with `spec.requester` equal to their own username |
| approve (`Requested` to `Approved`, `status.approvedBy` = themselves) | a DIFFERENT member of `adminGroup` who also carries `stepUpGroup` (`krateo:loa:2`) |
| deny | the same people as approval |
| revoke (`Approved` or `Active` to `Revoked`, `status.revokedBy` = themselves) | any member of `adminGroup` |
| `Active`, `Expired`, and the `Requested` stamp | the controller's ServiceAccount only |
| spec change | nobody (immutable) |

The two refusals for a missing step-up group (approve and deny) start with the machine marker the portal's step-up flow reads in a 403,
`krateo:step-up-required acr=<stepUpAcr> capability=break-glass-approve;` (or `break-glass-deny`), then the text. `stepUpAcr` (default
`gold`) is the ID-token acr that earns the group: one of the OIDCConfig's `stepUp.acrValues` (`child-parent-sso` defaults to `gold`);
authn grants `krateo:loa:2` for whichever acr the configuration lists, so the two must be set together. Empty `stepUpAcr` drops the marker.
No other refusal carries it. The platform's gated-actions list is not touched here (the installer renders it).

The requester can never approve their own grant, even holding the step-up group. Every other status write, and any write that changes
a field the transition does not own, is refused. The policy applies to every caller, `cluster-admin` and `system:masters` included.

**Approval mechanism: a status-subresource field written by the approver**, not a separate approval object. The policy sees the grant's
own `spec.requester` (the old object) on the very write that approves it, so "not the requester" and "`approvedBy` is the
authenticated user" are decided in one admission step against trusted data. A `GrantApproval` object could only name its grant by
string, and a policy cannot read another object, so the requester check would have moved to the controller, after the fact, as a
rejection nobody sees at write time. The status subresource also keeps the decision apart from the immutable spec, and RBAC can give
approvers `grants/status` without giving them anything on the spec.

## The controller

One replica of a reconcile loop (the pattern `trial-reaper` uses: a bash script in a ConfigMap on an image with `kubectl` and `jq`).
Every pass it lists the grants and, for each, re-reads it live (`kubectl` goes to the API server, never an informer cache) before it
acts; every phase write carries the `resourceVersion` of that read, so a revoke that lands in between wins.

- `Approved`: stamps `approvedAt`, `expiresAt = now + duration`, phase `Active`.
- `Active` before `expiresAt`: ensures `ClusterRoleBinding` (or `RoleBinding`) `pam-<grant>` exists, labelled `breakglass.krateo.io/grant`,
  owned by the grant, whose **only subject is Group `krateo:pam:<grant>`**; a binding that differs is replaced; a foreign object with
  that name is left alone and reported.
- `Active` at `expiresAt`, `Revoked`, `Denied`, `Expired`: deletes the binding and Secret `pam-<grant>` in `krateo-pam-credentials`
  (on every pass for the terminal phases, so a credential authn writes after a revoke is swept too), then `Expired`.

The binding is named `pam-<grant>`, not the bare grant name, so a grant called `cluster-admin` can never collide with, or delete, the
built-in object of that name. A scope removed from values while a grant still uses it leaves that grant's binding unreachable by the
controller: remove scopes only when no grant of that scope is active (the ownerReference still removes the binding if the grant is
deleted).

## The credential namespace

`krateo-pam-credentials` holds `pam-<grant>` Secrets. Access, and only this:

| Identity | Secrets there |
|---|---|
| the PAM gateway's ServiceAccount (`pamHop.serviceAccount`, **no default name**, expected form `<gateway release fullname>-pam-hop`; render fails while empty) | `get` (no list, no watch) |
| authn's ServiceAccount (`authn.serviceAccount`) | `create`, `delete` |
| this chart's controller | `delete` |

Nobody else is bound to anything in the namespace. (A cluster-admin of the cluster can of course read it: that is what a cluster-admin is.)

## Certificate signing requests

The brief was to refuse a CSR for signer `kubernetes.io/kube-apiserver-client` whose subject has an `O` or `CN` starting `krateo:pam:` unless
authn asked. **That is not enforceable:** `spec.request` is a PEM-encoded PKCS#10 request as bytes, and CEL in admission has no function
that parses a CSR or an X.509 name, so a policy cannot see the subject. What is enforceable is the **approval**: a CSR is signed only once
approved, approval is an update of `certificatesigningrequests/approval`, and that request carries the signer. `krateo-break-glass-csr`
therefore refuses that update for `kubernetes.io/kube-apiserver-client` unless the approver is authn's ServiceAccount (or a user in
`csrApproverUsers`). No one else, `system:masters` included, can make the API server sign a client certificate, so no one else can mint
a `krateo:pam:` identity. Consequence: authn is the only approver of `kube-apiserver-client` CSRs on the cluster; other signers
(kubelet, third party) are untouched.

## The admin page

Behind `portal.enabled` (default **false**; the page needs the portal's widget CRDs and snowplow) the chart renders a portal page
**Break-glass access** (`/break-glass`, menu group Administration), built like the announcements page.

| Object | Kind | What |
|---|---|---|
| `page-break-glass` | Flex | the page, with the `krateo.io/nav-*` annotations that make its menu entry |
| `breakglass-header` | PageHeader | title, and the statement that access exists only while a grant is Active and only through the PAM gateway route |
| `breakglass-new` | Button | "Request access": opens the request form in a drawer |
| `breakglass-table` | Table | every grant: name, requester, scope, reason, duration, **phase as a pill** (Requested orange, Approved blue, Active green, Expired grey, Revoked and Denied red), approvedBy, expiresAt, and, on an Active grant, the line "Through the PAM gateway route only" |
| `breakglass-request-form` | Form | scope (the scopes declared in values), reason, duration (`portal.durations`, at most 4h, default `defaultDuration`) |
| `breakglass-admin-list`, `breakglass-admin-form` | RESTAction | the rows (newest first, `portal.maxRows`), and who is signed in |

- **Everything is the signed-in person's own.** The list is read with `userAccessFilter` (`get` on `grants`, cluster-wide); the request
  is a POST sent by the portal with the person's credentials. No RESTAction writes and no ServiceAccount acts for the person, so the
  admission policy decides every write.
- **The requester is never a field.** The form's schema has scope, reason and duration only. `spec.requester` is stamped into the POST
  from `username`, which snowplow takes from the caller's token (the form declares `identityContext: [username]`; the portal's
  blueprint registration form stamps `registered.by` the same way) and writes as a JSON literal (`tojson`), so a name can never turn
  into an expression. The grant's name is `bg-<requester as a label>-<epoch seconds>`. While the name is unknown (no `username`)
  the form has no write ref, so it cannot be submitted. If anything did send another requester, the policy refuses it
  ("spec.requester must be the authenticated user filing the grant"); the page does not rely on that.
- **Who sees it.** The page objects live in `portal.namespace` (default `krateo-system`). A namespaced Role
  `krateo-break-glass-page-reader` lets `portal.adminGroups` (default `[adminGroup]`) `list` flexes (the sidebar's discovery) and
  `get` the page's widgets and the two RESTActions **by name**, and nothing else; no write, no Secret. Nobody else holds it: no tenant,
  not `system:authenticated`, and `system:*` groups and `*` are refused at render. A tenant has no menu entry, and a deep link meets
  the portal's denied state. Filing a grant is the admin group's own right on `grants` (`rbac.yaml`), unchanged.
- **Needs** frontend and frontend-crds 1.8.214 or later and snowplow 1.12.92 or later (as the announcements page), recorded in `Chart.yaml`.

### What the page does not do, and why

**Approve, Deny and Revoke are not on the page.** Each is a write to the `grants/status` subresource (that is how the admission policy
sees the requester and the decider in one step), and the portal cannot address a subresource: a Table or Form rest action's `target`
has `apiVersion`, `resource`, `name` and `namespace` only, a resource ref has no subresource field, and snowplow refuses a `/`
in `name` or `resource` (a path-smuggling guard), so `name: <grant>/status` is not a way round it. Snowplow's `/call` itself does take a
`subresource` query parameter (a by-name PATCH, RBAC checked as the caller), and the frontend never sends it. Until the frontend's rest
`target` can carry a subresource, these three decisions stay on `kubectl patch grants <name> --subresource=status`, as the live test
does. The page therefore shows the phase, the approver and the gateway line, and files requests; it offers no button it cannot honour.
No workaround is built: a RESTAction that performed the PATCH would be a cached GET with a side effect.

**Step-up.** The portal does have a generic step-up trigger, and the page's approve action would use it once it can be written:
the frontend (`ui/src/stepup`) gates a write that matches an entry of the platform's gated-actions list (ConfigMap
`krateo-system/krateo-gated-actions`, `{capability, acr, match: {group, resource, verbs}, label}`, rendered by the installer), and, for a
write the list did not foresee, takes a `403` whose message carries the machine marker
`krateo:step-up-required acr=<acr> capability=<capability>;` followed by the text to show. It then asks the person to verify (a
redirect to authn's step-up sign-in and back) and reopens the confirmation. **This chart's approve and deny refusals carry no such
marker** ("approving needs the step-up group krateo:loa:2: sign in again with the second factor"), and the installer's list has no
entry for `grants`, so today the portal would show that text as an ordinary refusal with no way to step up. When the status write
becomes possible: add the marker to the two step-up messages in `grant-policy.yaml` (the acr is the platform's step-up level, `gold`
in the child profile) or add a `breakglass.krateo.io` `grants` `patch` entry to the gated-actions list; no new trigger is needed.

Not proven on a cluster with the real portal by this repository's tests: how the widgets render, that snowplow takes `username`
for the form's `identityContext`, and the cluster-scoped POST ref. The kind test proves the RBAC and, with a stand-in for the widget
kinds, that the page's Role is by name and tenant-proof; the unit tests prove the rendered shapes.

## Install

```sh
helm install break-glass oci://... --set pamHop.serviceAccount.name=<gateway release fullname>-pam-hop
```

Values worth knowing: `adminGroup`, `stepUpGroup`, `stepUpAcr`, `defaultDuration`, `scopes`, `credentialsNamespace`, `pamHop`, `authn`,
`csrApproverUsers`, `controller.*`, `portal.*` (the admin page, off by default). `testing.allowShortDurations` lowers the shortest grant from 1m to 10s so a live test can watch an
expiry; it is off by default and must stay off in a real install.

## Tests

- `helm unittest break-glass`: the render (CRD, both policies, RBAC, the credential namespace, the controller, value checks).
- `tests/filters.sh`: the list RESTAction's jq, extracted from the render, against grant lists (one row per grant, no phase = Requested, the gateway line only on Active, newest first, bounded).
- `hack/check-widgets.sh`: the page's widgets against the frontend CRDs (CI), with planted controls.
- `hack/kind-test.sh` (CI job `break-glass-live`, kind, impersonation): refused self-approval, refused second admin without the step-up
  group, admitted second admin and a binding whose only subject is the grant's group, the elevated action allowed with the group and
  forbidden without (planted control), expiry and revoke removing binding and Secret, the credential namespace's RBAC, the CSR policy, and
  a planted control that removes the self-approval rule and shows the test would otherwise pass.
  Section 11 adds the admin page: an admin may get the page widgets and RESTActions, a tenant and a signed-in user with no tenant get no
  answer on any of them or on `list flexes`, the page's Role writes nothing and reads no Secret, a planted binding to `system:authenticated`
  must make the tenant check fail, and the form's field names (read from the render) become a real Grant that the policy admits for the
  filer and refuses for a different requester.
