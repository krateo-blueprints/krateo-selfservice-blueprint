# break-glass

Privileged access to the cluster API is presentable **only through the PAM gateway route**, and only while a **Grant** is active. A
gateway (the "pam-hop" proxy, built and released separately) authenticates a person's gateway token and forwards to the Kubernetes API
with a short-lived client certificate whose subject is `CN=krateo:pam:user:<username>`, `O=<certGroupPrefix><grant>:<uid>` (`certGroupPrefix` is a chart value, default `krateo:pam:`, and MUST equal the identity service's `pam.certGroupPrefix`, otherwise no certificate matches any binding and nobody gets access; change both together. `<uid>` is the Grant's `metadata.uid`, a lower-case UUID; a grant name is a DNS label and cannot contain `:`, so the last `:` field is always the uid). authn issues that
certificate and writes it to Secret `pam-<grant>` (type `kubernetes.io/tls`) in `krateo-pam-credentials`. Everyday admin identities
hold **no** privileged binding: the only thing that gives the group `krateo:pam:<grant>:<uid>` any right is the binding this chart's
controller creates while the grant is Active.

> **Caveat: audit and session recording of the privileged-session hop.** In the gateway policies chart version that first ships the
> hop (0.8.20), the hop writes one log line per request **without the caller's identity**, writes **no audit records** and records
> **no sessions**. Keep the hop disabled on any cluster where privileged sessions are expected to be audited or recorded, until the
> gateway chart ships audit records and session recording for it. Break-glass grants themselves (the request, the approval by a
> second admin and the expiry) emit their own audit records, separate from the hop.

This chart owns:

1. the `Grant` CRD and the admission policy that decides who may request, approve, deny and revoke one;
2. a controller that binds, for the grant's duration, the group `krateo:pam:<grant>:<uid>` and nothing else, and removes the binding and the
   Secret at expiry or revoke;
3. the `krateo-pam-credentials` namespace and its RBAC;
4. a policy on certificate signing requests;
5. a policy that limits what the controller may write to a binding.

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
  audit:                                    # the controller's only, and only while its audit records are on
    recorded: [requested, approved]         # steps whose records the collector accepted
    times: {revoked: ...}                   # times of steps the grant does not time itself
```

`spec` is immutable after create. A **scope** is a named, fixed choice declared in values: an elevated ClusterRole (bound with a
ClusterRoleBinding) or a Role in one namespace (bound with a RoleBinding there):

```yaml
scopes:
  - {name: cluster-admin, clusterRole: cluster-admin}
  - {name: view, clusterRole: krateo-break-glass-view}   # the chart's own read-only role, see "The view scope" below
  - {name: payments-ops, role: {namespace: payments, name: ops-admin}}
```

The CRD's `scope` is an enum of these names, and the controller's RBAC carries `bind` on exactly these roles.

## The `view` scope: the chart's own read-only role

The default scope `view` binds `krateo-break-glass-view`, a ClusterRole this chart ships with FIXED rules (`templates/view-clusterrole.yaml`):
no `aggregationRule`, and no `rbac.authorization.k8s.io/aggregate-to-*` label, so nothing outside the chart can add a rule to it.

It does not bind the cluster's own `view`, `edit` or `admin`. Those three are AGGREGATED roles: every ClusterRole that carries the
label `rbac.authorization.k8s.io/aggregate-to-view` (`-edit`, `-admin`) flows into them, and some managed Kubernetes services ship a
ClusterRole with that label that allows `get`, `list` and `watch` on every resource. On such a cluster a break-glass "view" would read
every Secret of the platform.

`krateo-break-glass-view` reads, with `get`, `list` and `watch` only: pods, pod logs, services, endpoints, config maps, events,
namespaces, nodes, volumes and claims, quotas, deployments, stateful sets, daemon sets, replica sets, jobs, cron jobs, autoscalers,
disruption budgets, ingresses and network policies, Gateway API objects, endpoint slices, storage and priority classes, CRD definitions,
pod and node metrics, and the composition definitions and the grants of the platform. It never reads: Secrets, service accounts and their
tokens, RBAC objects, `pods/exec`, `pods/attach`, `pods/portforward`, any `proxy` subresource, and the platform kinds whose spec can hold
a password or a key: the compositions themselves (`SelfserviceKrateo`, `Vcluster` and the others: an older one can carry a password or a
key in its spec), and the installer's objects.

Config maps are in the list because an incident needs them; they are not meant to hold credentials, and a cluster that keeps one there
should not let an operator view them: change the role in the chart, not on the cluster (Helm undoes a manual edit at the next upgrade).

### The scope check: at render, and on every pass

Every declared scope's role is judged by ONE table of rights (`files/reads-secrets.jq`, mirrored for Helm in `templates/_roleRisks.tpl`, both
run against the same 43 test roles in `tests/roles-table.json`). A role is refused when it can read or write Secrets, impersonate, mint
service account tokens, bind or escalate, write RBAC objects, create or change pods and workloads, open `exec`, `attach`, `portforward` or
any `proxy`, write admission policies or CRDs, or touch compositions; `*` and `*/exec`-style wildcards count, and so does a rule limited by
`resourceNames` (the message names them). A scope that declares `readsSecrets: true` (this scope can read Secrets, directly or indirectly)
is accepted; the default `cluster-admin` does.

- At render: the live role is read with a COLLECTION lookup filtered in the template (never a named one, which would give the chart's
  inspector a wider right). Offline, and for a role that does not exist yet, the render passes. A scope of `view`, `edit` or `admin` without
  the declaration is refused at once, naming `krateo-break-glass-view`.
- At run time: before it binds, and on EVERY pass for an Active grant too, the controller reads the role (it holds `get` on the declared
  role names only, besides `bind`). A role that now reaches Secrets, is gone, or is not the role the grant was bound to ends the grant at
  once: bindings and credential removed, phase Expired, `status.reason` says why (`ScopeReadsSecrets`, `ScopeRoleMissing`, `ScopeChanged`,
  `ScopeRemoved`). An Approved grant
  whose role is not acceptable stays Approved with the reason and starts when the role is acceptable. A role that cannot be READ (a
  refused read is not "missing") makes no binding and leaves an existing one until the grant expires; an error is logged each pass.
- Measured with core-provider 2.13.183 (kind, one disposable machine, 22 December): a chart that does a COLLECTION lookup of ClusterRoles
  and calls `fail` when it sees a planted role with `*/*` get/list/watch is refused by chart-inspector (`ChartRenderable=False`, reason
  `TemplateRefused`, "execution error at (...)" from the chart's own template) and by the composition's own render; the same chart with the
  guard off is rendered and its RBAC applied. So chart-inspector's render sees the live ClusterRoles without anything added, and the render
  guard works when the chart is installed as a composition. The measurement used a small probe chart with the same lookup, not this chart
  (which needs `pamHop.serviceAccount.name`, so it does not render at its defaults).
- The grant status carries `scopeReadsSecrets` (kept equal to the scope's declaration while the grant is Requested or Approved, so the approver
  sees the current value), and the admin page shows it in the column "Reads Secrets". `status.reason` and `status.scopeReadsSecrets` are the
  CONTROLLER's: the admission policy refuses a change of either by anybody else, alone or together with an approval or a revoke, because the
  approver decides by that column.
- The controller's right to create and delete bindings is broad (RBAC cannot name `pam-<grant>-<uid>`); the admission policy
  `krateo-break-glass-bindings` limits it to its own bindings, for both kinds and every namespace, and refuses a binding to any role no
  scope names. Before it makes a binding the controller reads that policy and its binding (get on those two names): if either is missing, or
  the binding does not Deny, it makes no binding and logs an error. Ending an access never waits for that check (teardown only deletes
  bindings that carry the grant label). Known limit: while the policy is missing, the controller's right to DELETE any binding is not
  narrowed; only the controller's own code limits it.
- A scope may change kind (clusterRole to role, or back) or vanish from the values while a grant is Active. The controller finds a grant's
  bindings by label, of BOTH kinds and in every namespace, so the access still ends (reason `ScopeChanged` or `ScopeRemoved`, at once). For
  that its ClusterRole holds get, list and delete on clusterrolebindings AND rolebindings cluster-wide whatever the scopes are; only creating a
  binding and `bind` follow the declared scopes.

## Four eyes, and how approval is recorded

`ValidatingAdmissionPolicy krateo-break-glass-grants` (rendered from `templates/grant-policy.yaml`; every rule has its own message):

| Step | Who may write it |
|---|---|
| create | a member of one of `adminGroups`, with `spec.requester` equal to their own username |
| approve (`Requested` to `Approved`, `status.approvedBy` = themselves) | a DIFFERENT member of one of `adminGroups` who also carries `stepUpGroup` (`krateo:loa:2`) |
| deny | the same people as approval |
| revoke (`Approved` or `Active` to `Revoked`, `status.revokedBy` = themselves) | any member of one of `adminGroups` |
| `Active`, `Expired`, and the `Requested` stamp | the controller's ServiceAccount only |
| spec change | nobody (immutable) |
| delete, while the audit records are on | whoever RBAC lets delete grants (the admin groups are not among them), and only once the grant has ended and all its records are accepted: see "Deleting a grant" |

A caller that carries `delegatedGroup` (default `krateo:principal:delegated`, the group authn puts on a credential issued to act for a person) is not a member of `adminGroups` for any of the above, whatever other groups it carries: emergency access is a person's decision. authn guarantees that a person's own sign-in never carries the group and that the level group is never put on such a credential; this is the second safeguard. Requires authn 0.82.0 or later.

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

- `Approved`: first ensures the binding below (same name, group and role as in the `Active` step), and only when it exists stamps
  `approvedAt`, `expiresAt = now + duration` (computed after the binding, at activation) and phase `Active`. **Active means usable**: there is
  no moment where the phase is `Active` and the binding is missing. If the binding cannot be created the grant stays `Approved`, the error is
  logged and the next pass retries; if the status write fails after the binding was made, the next pass finds the binding and writes the status
  (no duplicate). A binding made for a grant that is then revoked, denied or deleted while still `Approved` is removed like any other
  (the terminal-phase sweep and the orphan sweep go by label).
- `Active` before `expiresAt`: ensures `ClusterRoleBinding` (or `RoleBinding`) `pam-<grant>-<uid>` exists, labelled `breakglass.krateo.io/grant` and
  `breakglass.krateo.io/grant-uid`, owned by the grant, whose **only subject is Group `krateo:pam:<grant>:<uid>`**, with the uid read
  from the live grant at activation; a binding that differs is replaced; a foreign object with that name is left alone and reported.
  Any binding labelled with the same grant name under another uid is deleted first.
- `Active` at `expiresAt`, `Revoked`, `Denied`, `Expired`: deletes every binding labelled with the grant's name and Secret `pam-<grant>` in `krateo-pam-credentials`
  (on every pass for the terminal phases, so a credential authn writes after a revoke is swept too), then `Expired`.

**Why the uid.** A certificate cannot be revoked; revocation is "the binding is gone". If the group were `krateo:pam:<grant>`, deleting a
grant and creating another of the same name would bind the same group again, and a certificate copied from the first grant's Secret
would work again until it expired. With the uid in the group, a re-created grant is a different group: the old certificate matches no
binding. The binding name carries the uid too (`pam-<grant>-<uid>`), so a re-created grant never finds, inherits or collides with a
stale binding of its predecessor. Cleanup does not need the grant object: every pass the controller also deletes any binding that
carries the grant label whose grant is gone or has another uid (the ownerReference makes the garbage collector do the same; the sweep
makes it independent of the collector's timing). The old group shape `krateo:pam:<grant>` is bound nowhere.

The binding is named after the grant, not the bare grant name, so a grant called `cluster-admin` can never collide with, or delete, the
built-in object of that name. A scope removed from values while a grant still uses it leaves that grant's binding unreachable by the
controller: remove scopes only when no grant of that scope is active (the ownerReference still removes the binding if the grant is
deleted, and the orphan sweep covers only scopes still declared).

**Memory, and a restart.** The controller holds no cache of cluster objects: each read is its own `kubectl` process, and the only things the script
keeps between passes are three small maps (`SEEN`, `SEEND`, `SEENT`) that remember, per grant, the last line it logged so that it logs only a change
(with the audit records on, also three small files in `/tmp/audit`: when it last read each grant, the records not yet accepted, and those of deleted grants).
What the container's memory shows is therefore the `kubectl` process of the moment (a Go binary, about 100 MiB at its peak), not a store that grows with
customers; the two cluster-wide reads are `get rolebindings -A -l <grant label>` (filtered by the server to the bindings the controller made) and the
list of grants. A restart loses only those maps (a log line may repeat). Whether a grant is active, and when it ends, is in the Grant's status
(`expiresAt`), written with the resourceVersion that was read, and every pass decides from a live read, so a new process carries on; a grant that
has run out while the controller was down is torn down on its first pass.

## Audit records

Off by default. With `controller.audit.endpoint` set to the platform's OpenTelemetry collector (OTLP/HTTP base URL, for example
`http://otel-collector-daemonset-local.krateo-system.svc:4318`; `$(HOST_IP)` stands for the node's address), the controller sends **one
log record for each step of a grant**, in the shape of the platform's other audit records (`github.com/krateo-platformops/audit`, writer
class `controller`).

| Step | Action | When | `krateo.audit.acted_by.name` |
|---|---|---|---|
| requested | `grant.request` | the grant exists | `spec.requester` |
| approved | `grant.approve` | `status.approvedBy` is set | `status.approvedBy` |
| denied | `grant.deny` | phase `Denied` | `status.deniedBy` |
| revoked | `grant.revoke` | phase `Revoked` | `status.revokedBy` |
| ended early | `grant.revoke` | phase `Expired` with a `status.reason`: the controller ended it for a scope reason | none: `krateo.audit.acted_by.program` = true |
| expired | `grant.expire` | phase `Expired` at `expiresAt` | none: the time ran out |

Every `grant.revoke` carries exactly one of: the name of the person, the marker `acted_by_name` (the name is not known), or
`krateo.audit.acted_by.program`, a boolean `true`. A record with the program key is sent only once the controller has read back that the
access is gone (no binding of the grant left, the Secret absent); until then it is counted as unsent and tried again every pass.

The actor of every record (`user.name`, actor class `controller`) is the controller's own ServiceAccount: the only identity the controller
has verified itself. The person the grant is for is `krateo.audit.affected_user.name`. Who took a step is `krateo.audit.acted_by.name`,
with `krateo.audit.acted_by.source` `admission` (see "Who the names are" below). Every record also names the grant (`object_ref`, name
and uid) and carries:

- `krateo.audit.grant.scope_name`: the grant's `spec.scope`, on every record.
- `krateo.audit.grant.scope` (`view` for the chart's own read-only role or a scope that declares `access: view`, `change` otherwise) and
  `krateo.audit.grant.target_namespace` (the namespace of a Role scope). The two go together: `target_namespace` never comes without
  `scope`, and `scope` without `target_namespace` means cluster-wide. Both are left out when the scope is no longer declared in values, and
  on a grant that ended because its scope changed or went away (`status.reason` starting with `ScopeChanged` or `ScopeRemoved`): the
  values then describe another role, not the one the grant had. A grant that ended for another reason before a scope changed, but whose
  record is sent only after the change (the collector was away, or the records were switched on later), is described from the values as
  they are when the record is built: it cannot be ruled out that such a record names the new role.
- `krateo.audit.grant.not_before` and `krateo.audit.grant.expires_at`: the grant's `approvedAt` and `expiresAt` as RFC 3339 text in UTC,
  always both or neither. Sent on approved, revoked and expired when the grant has both; never on requested or denied.
- `krateo.audit.grant.justification_given`: whether a reason was given. **The reason's text is never on a record.**
- `krateo.audit.request_id`: the first 16 bytes of SHA-256(`grant:` + uid), base64url without padding, and `krateo.audit.record_phase`
  `result`. The id is the same for every step of a grant and on every repeat; the step is told apart by the action, so a reader drops
  duplicates by request id, phase and action.

**Every name is in one file**, `files/audit-names.json`: the instrumentation scope, the service name, the actions, the body texts and
every attribute key (a key set to null is left off every record). A change of name is a change of that file only.
`tests/audit-schema.sh` feeds every record the audit suite sends to the audit library's own check (`auditschema check -writer controller`,
audit v0.35.0): all must pass, all five steps (request, approval, denial, revoke, end) must have been checked, and planted broken
records must fail. One finding is let through: a denial or a revoke whose person is not known says so with the marker `acted_by_name`, and
the library reports that marked gap as `incomplete`.

**A restart, or several steps between two passes, doesn't skip a step.** The steps are read from the grant's stored state on every pass,
never from what one process saw happen. The grant itself remembers, in `status.audit.recorded`, which steps the collector accepted (an
answer 200 whose body is a JSON object with `partialSuccess.rejectedLogRecords` absent or 0; an empty body, an HTML page or any other
JSON is not an acceptance). A step not marked is sent again on the next pass, with the same request id. That is **at least once**: a record
can arrive twice (accepted, then the mark could not be written; two controller pods for a moment during a rollout), always with the
same request id, phase and action, and a reader drops the duplicate by those three. Only the controller may write `status.audit`: the grant policy refuses it to everybody else, `system:masters`
included, so nobody can mark a step recorded that never was.

**Times.** A record's time is the time of the step as the grant stores it, never the time it was sent, so a repeat carries the same
time. Where the grant stores no time for a step, the time is the moment the controller **observed** the step, written on the grant
before any record of it and read back from there on every repeat. `krateo.audit.time_source` says which, on every record:

| Step | Time (`timeUnixNano`) | `time_source` |
|---|---|---|
| requested | `metadata.creationTimestamp` | `stored` |
| approved | `status.approvedAt` (when the controller activated it, at most one pass after the approval, not the moment of the decision) | `stored` |
| expired | the time the controller wrote together with the end, in the same write (`status.audit.times.expired`) | `stored` |
| denied, revoked, approved but never activated | the pass that observed the step (`status.audit.times.<step>`); written only when the controller read the grant without that step at most `observeWithinSeconds` (default 120) earlier, so it is at most one pass after the step | `observed` |
| anything else, among them an end written before the records were on | none: the record has no `timeUnixNano` | `unknown` |

An observed time must never look like the time of a step it was not near. So a denial or revocation that was already on a grant when the
records were switched on, or that happened while the controller was stopped and its pod replaced (the new pod has no memory of earlier
reads), gets **no time** and `time_source` `unknown`, never the time of the upgrade or the restart. An end written before the records
were on is `unknown` too: `expiresAt` says when it was due, not when access ended (the record still carries `expires_at`). Every record
carries `observedTimeUnixNano` (when it was built for sending); a store that fills a missing time with the observed time shows the
arrival there, and `time_source` `unknown` tells it apart.

**Revocation and expiry never wait for a record.** The records are the last thing a pass does, after every grant was reconciled and the
orphan sweep ran. Each send is limited to `timeoutSeconds` (default 3s), and a send that fails ends the sends of that pass, so a collector
that hangs adds at most that much to a pass. Every grant is reconciled whether or not records can be sent, and nothing about the records
can hold back a revocation, an expiry or an approval. At most `maxGrantsPerPass` grants (default 25, newest first) are sent and marked per pass, so
the first pass after switching the records on is not long either; the rest follow on the next passes.

**When the collector cannot be reached** the records stay unsent and are sent again on every pass. The pass line counts them
(`pass N: G grants, A active, B bound, E errors, U audit records unsent`); an ERROR line names the collector and the reason when sending
starts to fail, and a line says when it works again. After two failures in a row the controller waits `intervalSeconds` before it
sends again, doubled after each further failure up to `backoffMaxSeconds` (default 300); the first accepted send ends the wait. The
wait is kept in memory only: a restart sends at once. When the collector rejects part of a request, the grants of that request are sent
again one by one in the same pass, so the others are marked and only the grant with the rejected record stays unsent; that grant is
sent alone from then on, on a wait of its own that doubles the same way, and never again together with the others. `kubectl get grants -o wide` shows each grant's `Recorded` steps. The chart has no
alert of its own.

**Deleting a grant.** The grant is what the records are made from, so while the records are on the grant policy also judges a deletion. It
lets a grant go only when both hold, whoever asks (`system:masters` and the garbage collector included):

1. the grant has ended: phase `Denied`, `Revoked` or `Expired`;
2. every step it went through is in `status.audit.recorded`: `requested` always, `approved` when `status.approvedBy` is set, and the step of
   the phase it ended in (`denied`, `revoked` or `expired`; an early end by the controller is the step `expired`, and it is marked once the
   access is read back as gone).

The refusal says which of the two is missing. Which steps count is one table, `steps` in `files/audit-names.json`: the controller takes the
records from it and the policy's rule is rendered from it. What follows:

- To end an access, revoke the grant. A revoke asks for no record: it works while the collector is away, and so does the removal of the
  binding. Whoever used to end an access by deleting the grant now has to be a member of one of `adminGroups` and revoke it. A grant nobody
  has decided is denied first, by the people who may deny it.
- While the collector is away an ended grant stays, with its records waiting on it, and a new controller pod sends them. Once the collector
  accepts them the grant can be deleted; nothing has to be done for that.
- Grants that ended before the records were switched on are recorded too, `maxGrantsPerPass` per pass, newest first; until then their
  deletion is refused like any other. A grant whose records the collector keeps rejecting cannot be deleted until it accepts them.
- A deletion of a whole collection (`kubectl delete --all`, or one request for the collection) is judged grant by grant: it can delete some and
  be refused for others.
- Removing the package, or the Grant definition itself, is not held up. Before a planned removal, wait until the pass line reads `0 audit records unsent`.
- With no endpoint the policy does not look at deletions.

**Not proven by the tests.** During a rollout the old and the new pod can both send the same step, which then arrives twice, with the same
request id, phase and action.

**Who the names are.** The controller reads the people from the grant; it does not authenticate them, which is why it is the actor and the
people are `acted_by` and `affected_user`. What makes `acted_by` true is the grant policy (`acted_by.source` `admission`): at create
`spec.requester` must equal the authenticated user, and `approvedBy`, `deniedBy` and `revokedBy` must equal the user who wrote that
transition, and none of them can be changed afterwards. The chart has no value that switches the policy off (it fails closed and its
binding denies). A name is a Kubernetes username as the API server authenticated it. The policy and the CRD are installed together, so
there is no grant from before the policy, and every record says `admission`. **What the controller cannot tell apart**, where the record
says `admission` all the same:

1. the seconds after an install before the API server enforces the policy;
2. somebody with cluster-admin removed or changed the policy or its binding;
3. impersonation: the policy saw, and the record names, the impersonated user;
4. a direct write to etcd, which passes no policy.

A decision whose name field is empty gets no `acted_by` at all.

**Why there is no finalizer and why approvals are not refused while records cannot be written.** A finalizer on every grant would make
a chart uninstall hang on the grants once the controller that removes the finalizers is gone. The policy's rule refuses the deletion
up front instead, leaves nothing on the grant, and does not apply when the definition itself is removed. Refusing approvals (or any step) while
the collector is away would make the audit trail a way to stop break-glass access exactly when it is needed, in an outage, and an
approval written while the collector is away is recorded once it is back, with the time the grant stores. So the records follow the
grants and never gate a step, only the deletion of a grant that has ended; the pass line's unsent count and the `Recorded` column show what is still missing.

**Without its own username** (`AUDIT_ACTOR`, which the chart always sets to the controller's ServiceAccount): no record is sent, an ERROR
says so at start and on the first pass, and the pass line reads `audit records not sent: ...` instead of the count. Grants are
reconciled as usual.

**Off** (no endpoint): the controller gets no audit setting, no audit file is mounted, nothing is sent and no audit field is written.
What still differs from a chart without this feature: the controller's script (it restarts once on upgrade), the CRD's optional
`status.audit` and its `Recorded` column, and the policy rule that keeps `status.audit` to the controller. Grants can be deleted at any time.

**The policy changed by hand.** Change the policy through the chart's values, not on the cluster. After an edit with `kubectl` (`edit`,
`replace`), kubectl owns what it changed, and Helm 4 does not remove what another manager owns. Switching the records off can then fail with
`undefined field 'recordedSteps'`, or succeed and leave a variable of the deletion rule in the policy, also with `--force-conflicts`. When it
fails, the policy stays as it was: a grant that has not ended still cannot be deleted. The rules for filing and deciding a grant were in force
in every case tested. Helm 3 removed the edited parts in the same tests. To repair it without a moment without the policy:

1. Run the upgrade with the values that have the records on, so that Helm owns every part again (Helm 4: add `--force-conflicts`).
2. Take the other owners off the policy:

   ```sh
   kubectl get validatingadmissionpolicy krateo-break-glass-grants -o json --show-managed-fields \
     | jq '.metadata.managedFields |= map(select(.manager == "helm"))' | kubectl replace -f -
   ```

3. Switch the records off.

**What the controller needs**: `curl` in the image (the default image has it), egress to the collector's port (the chart renders no
NetworkPolicy; a platform default-deny must allow it), nothing more: no new RBAC (it already writes grant status), the same
resources and the same read-only root filesystem (its files go to `/tmp`).

## The credential namespace

`krateo-pam-credentials` holds `pam-<grant>` Secrets. Access, and only this:

| Identity | Secrets there |
|---|---|
| the PAM gateway's ServiceAccount (`pamHop.serviceAccount`, **no default name**, expected form `<gateway release fullname>-pam-hop`; render fails while empty) | `get` (no list, no watch) |
| authn's ServiceAccount (`authn.serviceAccount`) | `get`, `create` (no list, no watch, no update, no delete) |
| this chart's controller | `delete` |

This chart owns the namespace and every right in it. Nobody else is bound to anything in the namespace. (A cluster-admin of the cluster can of course read it: that is what a cluster-admin is.)

## Admin groups

`adminGroups` is a list (default `[admins]`, at least one entry): a member of ANY listed group may file, approve (with the step-up
group), deny and revoke. A list because a platform that changes its group names from bare names to full paths (`admins` to `/admins`)
must accept both spellings for a window; list both, then drop the old one. Each entry is a non-empty string; `system:*` groups,
`krateo:*` groups and `*` are refused at render. The ClusterRoleBinding `krateo-break-glass-grants` gets one Group subject per entry, and
`portal.adminGroups` defaults to the same list. `stepUpGroup` stays ONE group (a platform group, not a directory group). The old
single-string `adminGroup` no longer exists: the values schema is closed, so setting it fails the install loudly instead of being
ignored.

## What the controller may write to a binding

The controller holds `create` and `delete` on `clusterrolebindings` (and on `rolebindings` in each namespace a Role scope names). RBAC
cannot narrow that: the binding names are dynamic, and `resourceNames` does not apply to `create`. So a compromised or buggy controller
could delete any ClusterRoleBinding in the cluster. `ValidatingAdmissionPolicy krateo-break-glass-bindings`
(`templates/binding-policy.yaml`) closes it in the API server. It has a `matchCondition` on the controller's own username
(`system:serviceaccount:<release namespace>:break-glass-controller`), so nobody else is affected. For the controller it allows only:

| Operation | Allowed when |
|---|---|
| create | the name is `pam-<grant>-<uid>` with the labels `breakglass.krateo.io/grant` and `breakglass.krateo.io/grant-uid` holding that grant and uid; the `roleRef` is one of the declared `scopes` (a ClusterRole for a ClusterRoleBinding, a `<namespace>/<Role>` key for a RoleBinding; the scopes are rendered into the policy); the only subject is the one Group `<certGroupPrefix><grant>:<uid>` |
| delete | the existing binding is named `pam-<grant>-<uid>` and carries the labels `breakglass.krateo.io/grant` and `breakglass.krateo.io/grant-uid` holding that grant and uid (the same name and labels `create` demands) |
| update | never (the controller deletes and creates) |

A change of `scopes` or `certGroupPrefix` therefore re-renders the policy; install it together with the controller.

## Certificate signing requests

The brief was to refuse a CSR for signer `kubernetes.io/kube-apiserver-client` whose subject has an `O` or `CN` starting `krateo:pam:` unless
authn asked. **That is not enforceable:** `spec.request` is a PEM-encoded PKCS#10 request as bytes, and CEL in admission has no function
that parses a CSR or an X.509 name, so a policy cannot see the subject. What is enforceable is the **approval**: a CSR is signed only once
approved, approval is an update of `certificatesigningrequests/approval`, and that request carries the signer. `krateo-break-glass-csr`
therefore refuses that update for `kubernetes.io/kube-apiserver-client` unless the approver is authn's ServiceAccount (or a user in
`csrApproverUsers`). No one else, `system:masters` included, can make the API server sign a client certificate, so no one else can mint
a `krateo:pam:` identity. Neither can it check the shape of the group (`krateo:pam:<grant>:<uid>`) or that a Grant of that name has that
uid and is Active: a CSR's subject is opaque to CEL, and a policy cannot read other objects. That check is the controller's: only the
exact group of a live Grant is bound, so any other Organization matches no binding. Consequence: authn is the only approver of `kube-apiserver-client` CSRs on the cluster; other signers
(kubelet, third party) are untouched.

## The admin page

Behind `portal.enabled` (default **false**; the page needs the portal's widget CRDs and snowplow) the chart renders a portal page
**Break-glass access** (`/break-glass`, menu group Administration), built like the announcements page.

| Object | Kind | What |
|---|---|---|
| `page-break-glass` | Flex | the page, with the `krateo.io/nav-*` annotations that make its menu entry |
| `breakglass-header` | PageHeader | title, and the statement that access exists only while a grant is Active and only through the PAM gateway route |
| `breakglass-new` | Button | "Request access": opens the request form in a drawer |
| `breakglass-table` | Table | every grant (with the row actions Approve, Deny and Revoke, below): name, requester, scope, reason, duration, **phase as a pill** (Requested orange, Approved blue, Active green, Expired grey, Revoked and Denied red), approvedBy, expiresAt, and, on an Active grant, the line "Through the access gateway only" |
| `breakglass-request-form` | Form | scope (the scopes declared in values), reason, duration (`portal.durations`, at most 4h, default `defaultDuration`) |
| `breakglass-admin-list`, `breakglass-admin-form` | RESTAction | list: the rows (newest first, `portal.maxRows`) and the signed-in username; form: the username and whether grants are readable |

- **Everything is the signed-in person's own.** The list is read with `userAccessFilter` (`get` on `grants`, cluster-wide); the request
  is a POST, and each decision a PATCH of the status subresource, sent by the portal with the person's credentials. No RESTAction writes and no ServiceAccount acts for the person, so the
  admission policy decides every write.
- **The requester is never a field.** The form's schema has scope, reason and duration only. `spec.requester` is stamped into the POST
  from `username`, which snowplow takes from the caller's token (the form declares `identityContext: [username]`; the portal's
  blueprint registration form stamps `registered.by` the same way) and writes as a JSON literal (`tojson`), so a name can never turn
  into an expression. The grant's name is `bg-<requester as a label>-<epoch seconds>`. While the name is unknown (no `username`)
  the form has no write ref, so it cannot be submitted. If anything did send another requester, the policy refuses it
  ("spec.requester must be the authenticated user filing the grant"); the page does not rely on that.
- **Who sees it.** The page objects live in `portal.namespace` (default `krateo-system`). A namespaced Role
  `krateo-break-glass-page-reader` lets `portal.adminGroups` (default `adminGroups`) `list` flexes (the sidebar's discovery) and
  `get` the page's widgets and the two RESTActions **by name**, and nothing else; no write, no Secret (the writes are the caller's own right on `grants`, `rbac.yaml`). Nobody else holds it: no tenant,
  not `system:authenticated`, and `system:*` groups and `*` are refused at render. A tenant has no menu entry, and a deep link meets
  the portal's denied state. Filing a grant is the admin group's own right on `grants` (`rbac.yaml`).
- **Needs** snowplow 1.12.92 or later and frontend and frontend-crds 1.8.222 or later (the page itself needs 1.8.214, as the announcements page; the status actions need 1.8.222), recorded in `Chart.yaml`.

### Approve, Deny and Revoke

The table has three row actions, drawn as buttons in the row's last cell. Each is a rest action whose `target` is
`{verb: PATCH, apiVersion: breakglass.krateo.io/v1alpha1, resource: grants, name: ${name}, subresource: status}`: the portal sends a
merge patch to the grant's **status subresource** (`/call?...&subresource=status`), with the signed-in person's own token, so the
admission policy sees that person. No RESTAction writes and no ServiceAccount acts for them. The body is sent exactly as built,
`{"status": {...}}`, with `Content-Type: application/merge-patch+json`:

| Action | Body | Drawn on |
|---|---|---|
| Approve | `{"status":{"phase":"Approved","approvedBy":"<you>"}}` | a `Requested` grant that is not yours |
| Deny | `{"status":{"phase":"Denied","deniedBy":"<you>"}}` | the same |
| Revoke | `{"status":{"phase":"Revoked","revokedBy":"<you>"}}` | an `Approved` or `Active` grant |

- **The contract is the CRD and the policy.** `status.phase`, `approvedBy`, `deniedBy` and `revokedBy` are the CRD's own status fields
  (`templates/crd.yaml`); the controller (`files/controller.sh`) writes only `Requested`, `Active` and `Expired`, and reacts to the
  decisions. Which write is valid, and who may send it, is `krateo-break-glass-grants` (`templates/grant-policy.yaml`): the decider must
  be in one of `adminGroups` and a **different** person from the requester (approve and deny; "a requester can never approve their own grant"),
  and `approvedBy`, `deniedBy` and `revokedBy` must equal the authenticated user. The page does not decide any of that.
- **Who is recorded.** The decider's name is `username` from snowplow (the table declares `identityContext: [username]`, as the request
  form does), written into the body by `widgetDataTemplate`. If it were wrong the policy would refuse the write ("must be the approver's
  own username"). While the name is unknown no action is drawn.
- **Convenience, not control.** Approve and Deny are hidden on the viewer's own grants; Revoke is offered to any signed-in admin (the
  policy lets any admin revoke, the requester included). Whoever is drawn an action, the policy refuses what it does not allow.
- **RBAC.** `krateo-break-glass-grants` gives every group in `adminGroups` `get` and `patch` on `grants/status` and nothing else on it (no `update`; `get` is there because `kubectl patch --subresource=status` reads the subresource, the portal's own PATCH needs only `patch`),
  and nothing but `create`, `get`, `list`, `watch` on `grants` itself: an approver can never patch or replace a grant, so never its spec.
  No other subject holds `grants/status`, except the controller's ServiceAccount (which stamps and activates).
- **Step-up.** Approve and Deny need the step-up group (`stepUpGroup`); Revoke does not (taking access away is not the dangerous
  direction). The portal's step-up flow starts from a `403` whose message carries `krateo:step-up-required acr=<acr> capability=<id>;`, and the
  approve and deny refusals carry it (`stepUpAcr`), so a person without the second factor is offered the step-up sign-in and then
  reopens the confirmation. The portal also gates a write whose resource is on the platform's gated-actions list; such an entry for
  these writes is spelled `grants/status` (the target's resource plus the subresource), and one that names only `grants` does not cover
  it. The installer renders that list; this chart does not touch it, and does not need it for the flow above.
- **The confirmation.** Every write goes through the portal's one confirm dialog. Each action sets its own title, message and OK label
  (for example "Approve bg-alice-1766...?"). Under "What will be sent" the dialog shows the verb (PATCH), the resource as
  `breakglass.krateo.io/grants/status`, the name, the cluster, and a block labelled **After** that holds the payload exactly as it will
  be sent: the patch body above. It is NOT a computed after-object (the portal reads no current object for a write like this, so there is
  no "Current" block and nothing is merged for display); the message says so.
- **Needs** frontend and frontend-crds 1.8.222 or later: `target.subresource` is new there, and below it the CRD drops the field, so
  the write would go to the grant itself, where RBAC and the policy refuse it. `Chart.yaml` records the floor in
  `krateo.io/requires-frontend` and `requires-frontend-crd`; nothing in this repository enforces an annotation, so the installer's
  frontend pins must be at or above it.

Not proven on a cluster with the real portal by this repository's tests: how the widgets render, that snowplow takes `username`
for the form's `identityContext`, and the cluster-scoped POST ref. The kind test proves the RBAC and, with a stand-in for the widget
kinds, that the page's Role is by name and tenant-proof; the unit tests prove the rendered shapes.

## Install

Removing the package ends all active grants. Records already sent to the audit log stay there.

```sh
helm install break-glass oci://... --set pamHop.serviceAccount.name=<gateway release fullname>-pam-hop
```

Values worth knowing: `adminGroups`, `stepUpGroup`, `stepUpAcr`, `defaultDuration`, `scopes`, `credentialsNamespace`, `pamHop`, `authn`,
`delegatedGroup`, `csrApproverUsers`, `controller.*` (`controller.audit.*`: the audit records, off by default), `portal.*` (the admin page, off by default). `testing.allowShortDurations` lowers the shortest grant from 1m to 10s so a live test can watch an
expiry; it is off by default and must stay off in a real install.

## Tests

- `helm unittest break-glass`: the render (CRD, both policies, RBAC, the credential namespace, the controller, value checks).
- `tests/audit.sh`: the audit records against canned grants, a fake kubectl (merge patches with the resourceVersion rule) and a fake
  collector: one record per step, the stored times, no time for an old decision, a collector that refuses, rejects part, fails or hangs,
  the same records later, a deleted grant, the bounds, the order within a pass, a 200 that is not an OTLP answer, a partial rejection
  split grant by grant (counting what the collector received), the back-off. `tests/audit-mutants.sh` plants faults, each of which
  must make it fail.
- `hack/kind-audit-test.sh` (kind, a real OpenTelemetry collector): all five steps, the policy refusing `status.audit` to anybody else, the four writes only a person may make, a
  restart with steps made while the controller was down, and a collector that hangs and then is gone while expiry and revocation are
  measured against the same run with the collector up. Then the deletion of grants: every case of the rule with one planted fault per
  protection, the collector away and the controller's pod replaced, an early end that is not confirmed yet, a collection deletion, the garbage collector, the records switched
  off and on again, and an uninstall while grants wait for their records.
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

## Translations

Every visible text of the admin page and of the request form has a catalogue key (`app.breakglass.*`) beside its English text (`titleKey`,
`subtitleKey`, `labelKey`, `descriptionKey`, `messageKey`, `okLabelKey`, `successMessageKey`, `noticeKey`, `stringValueKey`, and the
`krateo.io/nav-label-key` annotation), so the portal shows the person's language and falls back to the English text where its catalogue has
no entry. The approver groups and the row's values are passed as parameters (`subtitleParams`, `noticeParams`, `titleParams`,
`messageParams`). The menu entry and the header title carry their key only while `portal.nav.label` is the default, so a label an
installation changed is shown as written. The groups parameter joins the group names with a comma (the English fallback text joins them with "or"). `tests/translation-keys.txt` is the list of keys the chart uses (`tests/filters.sh` keeps it equal
to the render); the English and Italian texts live in the frontend's catalogue. The "Access" cell's line for an Active grant ("Through the access gateway only") is built by the list RESTAction and carries `app.breakglass.access.gateway`.

**Which frontend.** The widget schemas of every frontend version this chart supports (1.8.222 or later) already carry `titleKey`, `subtitleKey`, `labelKey`, `descriptionKey`, `messageKey`, `okLabelKey`, `successMessageKey`, `noticeKey`, `stringValueKey` and the `*Params` fields (read in the widget schemas of 1.8.222, 1.8.237 and 1.8.243), so nothing is refused; a catalogue without an entry for a key shows the English text. The Italian texts of these keys are in the frontend catalogue from 1.8.246.
