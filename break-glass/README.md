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

## Install

```sh
helm install break-glass oci://... --set pamHop.serviceAccount.name=<gateway release fullname>-pam-hop
```

Values worth knowing: `adminGroup`, `stepUpGroup`, `stepUpAcr`, `defaultDuration`, `scopes`, `credentialsNamespace`, `pamHop`, `authn`,
`csrApproverUsers`, `controller.*`. `testing.allowShortDurations` lowers the shortest grant from 1m to 10s so a live test can watch an
expiry; it is off by default and must stay off in a real install.

## Tests

- `helm unittest break-glass`: the render (CRD, both policies, RBAC, the credential namespace, the controller, value checks).
- `hack/kind-test.sh` (CI job `break-glass-live`, kind, impersonation): refused self-approval, refused second admin without the step-up
  group, admitted second admin and a binding whose only subject is the grant's group, the elevated action allowed with the group and
  forbidden without (planted control), expiry and revoke removing binding and Secret, the credential namespace's RBAC, the CSR policy, and
  a planted control that removes the self-approval rule and shows the test would otherwise pass.
