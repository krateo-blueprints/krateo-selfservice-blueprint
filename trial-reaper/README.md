# trial-reaper

Platform singleton that tears down expired Self-Service Krateo trials, credential-first, and records the user in
`krateo-system/trial-ledger`. See `docs/trial-lifecycle.md` in the repository for the full lifecycle.

## The trial rules (`trial.defaultPlan`, `trial.durationHours`), the ConfigMap `tenant-onboarding`

The reaper and the selfservice-krateo chart both read the ConfigMap `<creditNamespace>/tenant-onboarding`, keys
`default-llm-plan` and `trial-duration-hours`. Without it a tenant is a trial with no end. This chart creates it from two values:

| value | meaning |
|---|---|
| `trial.defaultPlan` | `trial` or `standard`: the plan of a tenant no admin has put on a plan |
| `trial.durationHours` | a number above 0, at most 87600: how long a trial tenant lives, counted from its namespace's creation |
| `trial.acceptEndingAtHours` | consent for one length, see below |

**Both are required and have no default.** Both are numbers: with the `helm` command line a decimal needs `--set-json trial.durationHours=0.5` (or a values file), because `--set` reads it as text and the schema refuses text. A wrong silent value either ends tenants that should keep running or never ends any,
so the render refuses without them. `ci/render-values.yaml` (kept out of the package) stands in for them in the release gate and
the lint jobs; `render-values.yaml` (in the package, identical) is what core-provider renders to record the chart's images.
There is no `required` in the schema on purpose: the schema becomes the composition's CRD, where a required value would make an existing object impossible to change at all. The template refuses instead, with a message that names the value. An existing release whose upgrade lacks the values fails at render and Helm leaves the deployed revision as it is: the running reaper, its settings and the ConfigMap keep working until somebody sets the two values (tested with `helm upgrade` in `tests/kind/onboarding.sh`; what a composition controller shows for the failed upgrade is not tested here).

**A ConfigMap that exists and Helm did not make.** With the same two values the chart leaves it alone and renders nothing. With
other values, or a missing key, the render fails and names both sets. It is never adopted and never overwritten (a shorter length
would end running trials at once): set the two values to what it holds, or change or delete it yourself. Once it is deleted the
next render creates ours. A ConfigMap another release made is foreign as well. The ConfigMap is kept when the release is
uninstalled (without it no trial ends, and selfservice-krateo would take the platform for a standalone install). The kept ConfigMap still carries Helm's marks of its release (`meta.helm.sh/release-name` and `-namespace`, `app.kubernetes.io/managed-by: Helm`), so installing the chart again **under the same release name and namespace** finds it ours: the guard above applies (a shorter length needs its consent), it is not refused. Under another release name, or in another namespace, it is foreign and the rules for a foreign ConfigMap apply.

**The ConfigMap makes the platform a platform.** selfservice-krateo takes `tenant-onboarding` as the sign of a platform and then ignores a tenant's own settings (domain, gateway class, cluster issuer, gateway address, plan, key rotation, tenant isolation, ...); the platform's ConfigMap `selfservice-platform` decides (`chart/files/platform-keys.yaml`).

**What would end.** The clock starts when the namespace is created, so a length that is new or shorter ends every trial tenant
older than it at the next pass. A render that would START to end tenants stops unless `trial.acceptEndingAtHours` equals
`trial.durationHours`: that is the first setting while tenant namespaces exist, a shorter length, a change from `standard` to
`trial`, and tearing down turned on (`tearDownExpired: true`, or `dryRun` false with the switches unset) while the running reaper is in practice mode for it. The message gives the number of tenant namespaces (a count: it
includes machines and platform admins, which the reaper skips) and the preview command. The consent names its length, so a consent
left in the values cannot approve a later, shorter one. It is not needed while tearing down is in practice mode, because nothing is deleted then; that
makes the order: upgrade in practice mode, read the preview, then turn tearing down on with the consent. Blocking customers over their USD
allowance (`blockOverLimit`) needs no consent, since it ends nothing; read the `SUMMARY` line of the credit pass first
([docs/llm-credits.md](../docs/llm-credits.md#two-switches-blocking-and-tearing-down)).

**A render that cannot see the cluster.** The count comes from the Namespaces the render can list. When it lists none (`helm template`, a
GitOps renderer without the right to list Namespaces) the tenants are unknown, not zero: the render then behaves as if tenants exist and
asks for the same consent whenever the platform would start to end tenants (tearing down not in practice mode). The message says it could not see the cluster.
Both kinds of blindness count: no cluster at all (`helm template`, and core-provider's extra render that fills `status.chartImages`) and a cluster
without the right to list Namespaces. The image render has no cluster by design; it refuses only with a length set, tearing down live and no consent, and
then the image list may stay empty (the condition `ChartImagesRecorded` stays Unknown, which core-provider treats as harmless).

**Preview.** The reaper's own pass, once, read-only, for a length that is not configured yet:

```sh
kubectl -n krateo-system exec deploy/trial-reaper -- env ONESHOT=1 DRY_RUN=1 TRIAL_PREVIEW_HOURS=48 TRIAL_PREVIEW_PLAN=trial bash /scripts/trial-reaper.sh
```

It reads everything the loop reads, replaces the two `tenant-onboarding` values for that pass, and prints the same
`ns/<name>: EXPIRED ... DRY_RUN (would tear down)` lines. It refuses unless `DRY_RUN=1` (that value is the master: it puts both switches in practice mode, also on a reaper whose switches are live), uses a work directory of its own (the
running loop in the same pod never sees it) and writes nothing: no teardown, no ledger entry, no credit state, no Secret.
The Deployment of an older chart version does not know it; upgrade with `dryRun=true` first.

Tests: `helm unittest trial-reaper` (the guard, with the cluster mocked), `bash trial-reaper/hack/onboarding-mutations.sh`
(each rule broken in turn must fail the suite), `bash trial-reaper/tests/run.sh` (the preview and its mutations),
`bash trial-reaper/tests/kind/onboarding.sh` (kind: a fresh install, a tenant namespace, expiry, a standard tenant, a foreign
ConfigMap, and the selfservice-krateo chart reading the same values).

## What the reaper may delete and change (`deletePolicy`, default on)

The reaper's Role holds `get`, `patch` and `delete` on every Secret of `creditNamespace`: RBAC cannot name the Secrets it touches, their names derive
from tenant data. A taken-over reaper could therefore sign every administrator out. A `ValidatingAdmissionPolicy` (`trial-reaper-delete`, with a
binding that denies) narrows the reaper's ServiceAccount, and only it (other callers are outside the policy), to:

- **DELETE** `<cluster>-llm-client-key`, `<cluster>-llm-client-key-b` (a tenant's gateway keys) and `<user>-clientconfig-stepup` (a person's step-up Secret);
- **UPDATE** `<user>-clientconfig`, and only the strip described below. A DELETE of `<user>-clientconfig` is refused, except for one that holds no name claim (or, with exact usernames, no username annotation): there is no name to keep, and its certificate must not outlive the trial, so it is deleted.

A session Secret counts only when `oldObject` proves it is a person's: it carries `deletePolicy.personLabel` (default `authn.krateo.io/principal=human`,
written by authn) and no group of its `authn.krateo.io/groups` annotation is in `adminGroups`. A machine's, an administrator's, an unlabelled and any other Secret
is refused with a message that names none. `failurePolicy: Fail`. Needs Kubernetes 1.30 or later; with an empty `personLabel` only the administrator test remains.
Tests: `helm unittest trial-reaper` and `bash trial-reaper/tests/kind/delete-policy.sh` (the requests are made as the reaper's ServiceAccount; with the
binding removed the same requests go through).

**The session Secret is stripped, never deleted.** `<user>-clientconfig` holds two things: the credential (a client certificate and its key) and the person's name
claim (`authn.krateo.io/claim`, the identity the username was issued to). Bindings that name the person (their sign-in times, their layout, a cost reader) outlive the
tenant. authn refuses a sign-in whose name has such a binding and no claim (`name_bound`, 403), and issues a name with no claim to whoever signs in first. A teardown
that deleted the Secret therefore made every approved return fail, or gave the name away. So the teardown does what authn itself does when a credential expires
(`credentialstrip`): it removes the certificate and the key (every key of `data` except `certificate-authority-data`, `server-url` and `proxy-url`) and sets
`authn.krateo.io/credential-stripped-at`; the claim, the username, the groups, the labels and the uid stay. The patch carries the resourceVersion that was read, so a
sign-in that rewrote the Secret meanwhile wins with a Conflict (the teardown stops, the next pass retries). The policy admits exactly that change and nothing else:
no certificate and no key in the new object, every other key of `data`, the labels, the type and the owners as they were, the annotations as they were plus the
marker, and a claim in the old object. A Secret without a claim (or, with exact usernames, without the username annotation) is deleted instead, as before the strip existed: nothing in it is worth keeping (authn itself leaves such a Secret until it is replaced, which is why the reaper cannot leave it with a working certificate for up to the certificate's lifetime, 24 hours by default). The delete policy admits that delete only for such a Secret, and refuses it if the Secret gained a claim meanwhile. The step-up Secret holds no claim and is deleted as before.

**What the reaper reads of a Secret.** The Role's right to `get` a Secret would allow reading its contents; the script does not. It asks for six named
fields only (uid, resourceVersion, the `authn.krateo.io/username` and `/claim` annotations, the `credential-stripped-at` marker and the `username-label` label),
never the whole of `.metadata`, never `-o json` or `yaml`, and prints none of them. The reason is `kubectl.kubernetes.io/last-applied-configuration`: a Secret
ever made with `kubectl apply` carries the complete object, data included, in that annotation. The strip therefore removes that annotation too, and the policy
requires it to be gone; otherwise the emptied Secret would still carry its old contents. The test kubectl keeps no Secret content, fails a call that asks for more
than those fields, and a planted Secret with that annotation is shown to hold the planted value before and not after, nor in the log.

**Who does what when a person comes back, or leaves for good.**
- *Trial ends:* the reaper strips the session Secret and records the user in `trial-ledger`. The re-login policy refuses the person's sign-in while the entry exists.
- *An administrator approves the return:* remove the user's entry from `trial-ledger`. The same identity (same strategy, issuer and subject) signs in, authn finds its
  claim, writes a fresh certificate into the stripped Secret, and the bindings that survived apply at once. Another identity under the same name is refused (`name_claimed`).
- *The person leaves for good:* identity lifecycle removes the bindings that name them (authn's sign-in times binding removes its Role and ConfigMap with it) and the claim,
  that is the session Secret. The reaper never does this: it may not delete a session Secret, which is the point of the policy. Until then the name stays theirs.

**A session Secret a previous version already deleted.** The claim is gone and the bindings may still name the person, so their next sign-in is refused as `name_bound`
(or, once the bindings are removed, goes to whoever signs in first). Before removing the ledger entry, an administrator re-creates the reservation described in
`docs/tenant-onboarding.md` ("An administrator prepares a tenant", step 1): a Secret `<user>-clientconfig` in `creditNamespace`, annotations only (no labels, no data),
`authn.krateo.io/username` and `authn.krateo.io/claim` set to the person's identity as the identity provider states it (strategy, issuer, subject), compared by program
against the provider's answer. Then remove the ledger entry. Without the reservation the return stays refused.

**Deletion is narrowed, reading is not.** The policy limits what the reaper may DELETE. The reaper's Role still holds `get` on every Secret of
`creditNamespace`, and an admission policy cannot prevent a read: a taken-over reaper could read every Secret there, administrators' sessions included. The scripts read
only the uid and the username annotation of a session Secret and print nothing they read, but that is the script's discipline, not a barrier. Planned for the next
release: the reaper stops needing a general `get`. It reads a data-less index of the sessions (uid, username, principal, groups, no credential) instead of the Secrets,
and the gateway's client keys move to a namespace of their own with its own Role.

**Both spellings of an administrator group.** authn stores a group as the identity source states it: `admins`, or with the full path `/admins` (as on OVH). The rule
stands in one place, `templates/_helpers.tpl`, and three things use it: this policy, the re-login policy and the reaper's own administrator exemption (`ADMIN_GROUPS`,
which the chart renders from the same helper and the script compares the same way). Each configured group of `adminGroups` and each group of the annotation is taken
without one leading slash, so both spellings are the administrators' group: such an administrator's session is never deleted, never reaped and never refused at sign-in.

**Where the person label comes from.** authn writes `authn.krateo.io/principal`, `authn.krateo.io/username-label` and the username annotation only with exact
usernames on (`exactUsernames.enabled: true`, `AUTHN_EXACT_USERNAMES`). The session Secret and the step-up Secret are written by the same code with the same labels and
annotations: `storage.go` (`Put`) calls `ExactIdentity` (`naming.go`) for every credential Secret it writes, and the step-up flag only changes the name
(`StepUpSecretName`); read in authn 0.79.0 and 0.80.0. So a person's step-up carries the label and the groups annotation too. Without exact usernames the policy lets no
session Secret be stripped or deleted: the safe direction; set `deletePolicy.personLabel` empty to keep the administrator test only.

**If one request is refused.** The teardown records the user in the ledger before it touches a session Secret. A strip or delete the policy refuses (a session Secret without the
person label) is reported as a warning and the Secret is left in place; the teardown goes on and deletes the namespace, and the ledger refuses the user's next sign-in. Any
other delete error still stops the teardown before the namespace is deleted, and the next pass tries again. Known limit: `delegated-<hash>` (an agent's credential on behalf
of a person) carries username, groups and strategy but on purpose no `principal` label, so the policy does not let the reaper delete it; it runs out with the person's token.

**A session Secret written before authn labelled it** (no `principal` label) is left in place by the teardown (a warning, the rest goes on); relabel it
or set `deletePolicy.personLabel` empty.

## Trial length, per tenant

A trial's deadline is the tenant namespace's creation time plus its length in hours. The length comes from, first match wins:

1. the namespace annotation `trial.krateo.io/duration-hours` (a namespace an admin created by hand; a Kyverno-generated
   tenant namespace cannot be annotated durably, its metadata is rewritten on every sync);
2. the admin ConfigMap **`krateo-system/tenant-trial-durations`**, `<namespace>: "<hours>"` (decimal allowed, e.g.
   `tenant-zz-example: "0.5"`), trial plan only. Optional: when it does not exist there are no overrides. This is how an
   admin shortens or extends ONE tenant's trial;
3. `tenant-onboarding` `trial-duration-hours` (the platform default, written by this chart from `trial.durationHours`), trial plan only.

An entry must be a plain decimal greater than 0 and at most 87600 (ten years). Anything else (`soon`, `0`, `-5`, `NaN`,
`1e3`, an empty value) is logged as a warning, ignored, and the next source applies; it never fails the pass. An entry for
a tenant on a paid plan does nothing: only trial plans expire. The selfservice chart's countdown (`expiresAt`, the portal
route's `trial-expires-at`) applies the same precedence, so what the tenant sees is what the reaper enforces.

```sh
kubectl -n krateo-system patch configmap tenant-trial-durations --type merge -p '{"data":{"tenant-zz-example":"0.5"}}'
# (create the ConfigMap first if it does not exist)
```

The ConfigMap lives in `krateo-system`, which tenants cannot read or write. The reaper's Role in that namespace already
grants `get` on ConfigMaps, so this chart adds no RBAC for it; the reaper never writes it.

## Re-login refusal (`reloginPolicy.enabled`, default `true`)

The sign-in service stores a user's session in `<user>-clientconfig`. After the reaper has stripped it (the claim stays, the certificate goes), the user's next
sign-in would let tenant onboarding generate a fresh namespace and so a fresh trial. The chart therefore ships the
enforcement pair of the ledger: a Kyverno `ValidatingPolicy` (`policies.kyverno.io/v1`) named `tenant-trial-relogin`
that refuses the sign-in of a user whose entry in `trial-ledger` is non-empty, with
`The trial has expired. [krateo:trial-expired]` (the bracketed code is the machine-readable marker the sign-in service
passes to the user; no user name is in the text).

The sign-in service writes the Secret in a fixed order:

1. Every sign-in first **CREATEs** `<user>-clientconfig` with the fresh certificate. Success means a first sign-in.
2. Any error other than AlreadyExists is returned to the user; an admission denial of the CREATE ends the sign-in.
3. On AlreadyExists the service reads the existing Secret and refuses it if it is not the user's.
4. Otherwise it **UPDATEs** the full Secret with the fresh certificate (conditional on the resourceVersion).

A returning user (whose Secret was held, or stripped at certificate expiry) therefore reaches admission first as a CREATE
carrying a certificate and, only if that was admitted and the Secret exists, then as an UPDATE carrying a certificate. A
CREATE that later fails with AlreadyExists has still been through admission.

- It matches CREATE and UPDATE and refuses a write that carries a NEW certificate: data key `client-certificate-data`
  present and different from the stored Secret's (on CREATE there is none). Both writes above are judged by this one
  rule. The certificate-expiry strip is a single UPDATE that removes the certificate data, adds none, and adds the
  annotation `authn.krateo.io/credential-stripped-at`; it is never a CREATE and is admitted, as is an UPDATE that leaves
  the certificate unchanged (labels, annotations). `<user>-clientconfig-stepup` (step-up Secrets follow the same
  create-then-update pattern) does not end with `-clientconfig` and is never matched.

- Needs Kyverno installed (tested on chart 3.9.2 = v1.19.2). Set `reloginPolicy.enabled=false` on a cluster without it.
- A missing ledger, an empty ledger, or no entry for the user allows the login. The ledger is read with `resource.Get`,
  which returns `null` (not an error) when the ConfigMap does not exist; any other read error is a CEL runtime error and
  `failurePolicy: Ignore` turns it into an allow, so an error never blocks every login.
- Kyverno's default admission-controller ClusterRole already grants `get` on ConfigMaps, so the chart adds no RBAC.
- Validate-only and owning nothing: safe to remove or change at any time.

## Platform admins are never trials (`adminGroups`, default `["admins"]`)

A member of a platform-admin group is never reaped, metered or ledgered, and the policy above never refuses them. The
signal is the annotation `authn.krateo.io/groups` on the user's own `<user>-clientconfig` Secret in `creditNamespace`:
authn writes it on every Secret write from the groups of the client certificate it issues in that same request (the
certificate's `O=`, one group per line). Tenants hold no rights in that namespace, so they cannot edit it. A group listed
in `adminGroups` makes the user an admin; an absent or empty annotation says nothing, so such a namespace is kept and reported. Only Secret metadata is read, never data.

- Reaper: an admin's namespace is skipped (no teardown, no credit metering, no ledger write) and the skip is logged
  with the namespace name only. Each pass also removes from `trial-ledger` every entry whose user's own clientconfig
  proves the admin group (also entries keyed by the namespace name), with a log line; entries of everyone else are left
  alone. A wrongly recorded admin is released without hand-editing the ledger. In a dry run it only reports.
- Policy: decides on `object` (the groups of this sign-in), never on `oldObject`. A ledgered admin can sign in again,
  which writes a fresh clientconfig, after which the next reaper pass removes the stale ledger entry.
- Second source: with `peopleNamespace` set (authn's own `people.namespace`) the reaper also reads the user's Person object
  (`status.issuedGroups`, `status.principal`, `status.strategy`). Either source is enough to recognise an administrator or a
  machine, whichever of the two the namespace was generated from, also when that object was recreated since (another uid).
- **Only a proven person is torn down.** If neither source proves a person who is no administrator (the Secret is missing, it is
  another user's, it does not say how the user signed in or lists no groups, the Person is blocked, or its list of groups is empty,
  missing or cut, which authn 0.124.0 says with `status.issuedGroupsIncomplete`), the namespace stays and
  every pass logs `WARN ns/<namespace>: ... NOT torn down, an administrator decides`. Its LLM credit is still metered and a
  ledger entry stays. To settle it: let the user sign in once, or delete the namespace by hand. A namespace without any user
  (made by hand) ends only by its own annotation `trial.krateo.io/duration-hours`.
- `adminGroups` must be a non-empty list; `""`, `*`, entries with a newline and `system:*` groups are refused at render.
  The reaper receives it as env `ADMIN_GROUPS` (newline-separated; an empty value disables the exemption).
- Tests: `bash trial-reaper/tests/run.sh` (the real scripts against a recording kubectl), `bash trial-reaper/hack/kyverno-test.sh`
  (kyverno CLI, needs `kyverno` and `helm` on PATH), `bash trial-reaper/tests/kind/relogin.sh` (kind with real Kyverno).

## The `llm-credit-state` contract

The ConfigMap `credits.enabled` makes the reaper write is a public interface for other readers: see [docs/llm-credit-state-contract.md](../docs/llm-credit-state-contract.md).
