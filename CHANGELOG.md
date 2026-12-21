# Changelog

<!-- Do not add entries here. Add changelog.d/<slug>.md (see changelog.d/README.md); the release assembly moves them under a version heading. -->

## Unreleased

## 0.2.162

### Added

- **`childKrateo.ssoFederation.openstack.caBundleRef`: a private CA for the identity provider, by name.** An operator-only `ChildPlatformProfile` key (the composition schema does not have it, so a tenant cannot set it), `{kind: ConfigMap|Secret (default ConfigMap), name, key}` of a ConfigMap or Secret in the Openstack object's namespace in the child that holds the CA certificate (PEM). It is passed to the federation release's `openstack.caBundleRef` only when set; the federation chart puts it at the openstack blueprint's keystone `oidc.caBundleRef` and, with back-channel logout on, Horizon's `backchannel_logout.ca_bundle_ref`. Nothing here reads or copies the bundle: it must already exist in the child, and the Openstack object is applied once at creation. `name` and `key` are both required when it is set: a partial reference (a `kind` alone, or a name without a key) is refused naming the missing fields, never ignored, and `{}` is the only unset form; and a federation chart below 0.1.27 is refused, because an older one would ignore the key. Unset (the default), nothing changes. The reference profile moves `child-sso-federation` and `child-sso-identity` to 0.1.27.

### Changed

- **The CRD generator the CI gates build is core-provider 2.13.181**, the version the installer now pins (`hack/crdgen/core-provider.version`); the crdgen and crdgen-cost-kind checks failed their pin guard on 2.13.179.
- **git-provider-token: an opt-in repository custom-properties permission, and a parent-only token mode.** `permissions` now also accepts `repository_custom_properties: write` (off by default: the GitHub App must hold it first, so it is not part of the default `administration: write` and `metadata: read`), and `organization_custom_properties: admin`, which is accepted only with the new `tenantStore.enabled: false` (default `true`). With `tenantStore.enabled: false` the chart renders no ClusterSecretStore, Role or RoleBinding, so an organization-level token cannot reach a tenant; with the store on, setting `organization_custom_properties` fails the render naming the rule ("an organization-level permission must never be served to tenants"). The values schema declares the two new permission keys at those levels only.
- **The header comment of `chart/templates/ingress.yaml` lists the routes the template renders and the condition of each.** It said only frontend, authn, snowplow and sse; the template also renders `agent` (`childKrateo.agents.enabled`), `keycloak`, `keystone`, `horizon`, `sso-bridge` and `skyline` (`childKrateo.ssoFederation.enabled`), and `voice` under `/voice/` of the portal host (`childKrateo.voiceUi.enabled`). Comment only: the rendered output is unchanged.
- **The OpenStack version of a child has one source, `childKrateo.openstack.version`.** It is the version of the Openstack CompositionDefinition registered in the child, and it is now passed to the `child-sso-federation` release as `openstack.compositionVersion`, which derives the Openstack object's apiVersion from it (0.3.77 gives `composition.krateo.io/v0-3-77`). Before, the federation chart applied a second, hard-coded apiVersion (`v0-3-76`), so a platform pinning another version had the child's job apply a version the child did not serve. The reference profile moves to openstack 0.3.77 (from 0.3.6; child-sso-federation refuses anything below 0.3.74) and `child-sso-federation` / `child-sso-identity` 0.1.26 (from 0.1.25). The render refuses a federation chart older than 0.1.26, which does not read the key. **Existing children, an operator decision:** raising `childKrateo.openstack.version` re-registers the child's Openstack CompositionDefinition at the new version, which migrates every existing Openstack composition in that child in place. That is not a side effect of upgrading selfservice to a release that carries this change: moving the reference profile from 0.3.6 to 0.3.77 is the operator's call, made per platform in its `ChildPlatformProfile`. A platform whose profile stays on its current openstack version and on `child-sso-federation` 0.1.22 to 0.1.25 renders as before: the 0.1.26 floor and the version pass-through apply only where `childKrateo.ssoFederation.enabled` is true and an ingress domain is set. An Openstack object the federation job already created is never re-applied. A platform that overrides `childKrateo.openstack.version` or `childKrateo.ssoFederation.chart.version` must keep them consistent (federation 0.1.26 or later, openstack 0.3.74 or later). **`childKrateo.ssoFederation.openstack.adoptExisting`** (boolean, default false, a `ChildPlatformProfile` key and operator-only: the composition schema refuses it, so a tenant cannot switch the ownership check off; passed to the federation release only when true): from 0.1.26 the federation job creates its Openstack object with the label `krateo.io/created-by` and fails on an existing object that lacks it. Set it in the profile for the upgrade that moves existing federated children whose Openstack object an older job created, then remove it; the job then adds the label and changes nothing else. An object carrying another creator's label is never adopted.

## 0.2.161

### Fixed

- **backup-copy's values schema generates a CRD the API server admits.** The CEL rules the generator derives from the `externalSecret` `if/then` were
  costed at the worst case (`jobs` had no `maxItems`, the remote keys no `maxLength`) and the API server refused the CRD ("estimated rule cost exceeds
  budget"). `jobs` is bounded to 16 entries, the two remote keys to 1024 characters, the store name to 253 and `refreshInterval` to 16; the rules are unchanged. A new `crdgen-cost-kind` check generates the CRD of every chart's schema, through the same generator build and pin check as `crdgen-live.sh` (now shared in `hack/crdgen-lib.sh`), and offers it to a kube-apiserver (Kubernetes 1.36 and 1.37); a planted control must be refused.
- **break-glass: the controller uses fully qualified resource names, logs every phase change and unknown phases, and no longer tears a grant down when `expiresAt` cannot be parsed.** An Active grant whose `expiresAt` is empty or not RFC 3339 used to be treated as expired; it now logs an ERROR and stays Active.
- **break-glass: the controller logs the inputs of every grant's decision.** One line per grant per change: phase, the raw `expiresAt`, the parsed epoch (or `unparsed`), the clock and the branch taken (bind, expire, teardown, unparsed-expiry); `teardown` logs how many bindings it deleted, whether the Secret was deleted or absent, and its return code; a refused status patch logs its exit code and stderr. `expiresAt` with fractional seconds or a `+00:00` offset is read as UTC. A canned-JSON test (`break-glass/tests/reconcile.sh`) runs in CI.
- **break-glass: the controller logs the exit code of a binding create and, when it fails, kubectl's stderr (bounded).** A refused create (an admission policy, RBAC) names its cause in the controller log.

## 0.2.160

### Added

- **`selfservice`: single sign-out for a tenant with OpenStack SSO federation can be switched on.** `childKrateo.ssoFederation.keystone.backchannelLogout.enabled` (boolean, default `false`) is passed to the child-sso-federation release as `keystone.backchannelLogout.enabled: true`, so signing out of the platform ends the user's Horizon and Keystone sessions. It is passed only when on, so a child that leaves it off renders byte-identical release values. Enabling it changes the identity of every existing federated Keystone user (a new shadow user is created at their next login), and that child's init-helm re-renders once. A non-boolean is rejected by the schema and the render. Needs a federation chart that supports the key (0.1.25 does). Tests: `child_sso_federation_openstack`.
- **A tenant reads the Incidents alert-provider opens in its own namespace, beside its Alerts.** The `tenant-access` capability rule on `observability.krateo.io` now lists `alerts` and `incidents` (get, list, watch), so a tenant sees an Alert, the Incidents it opened and their analysis in its own namespace only, read-only. `incidentapplies` and `maintenancewindows` stay unreadable and nothing is writable. No value changes; needs the alert-provider CRDs.

### Changed

- **A child with SSO federation on and its portal feature off is refused at render.** child-sso-federation renders Krateo portal kinds (a `Markdown` widget and a basic-auth `User`) that exist only where the portal is installed, so `childKrateo.ssoFederation.enabled` with `childKrateo.features.portal=false` now fails with a message naming both keys. The portal is never switched on for the tenant; set `childKrateo.features.portal=true` or `childKrateo.ssoFederation.enabled=false`.

### Fixed

- **break-glass: the controller can no longer stall or skip silently.** Every kubectl call is bounded by `controller.requestTimeoutSeconds` (default 20; enforced with `timeout`, because kubectl 1.37 with `--request-timeout` ignores the in-cluster configuration); the paths that returned without a word (a failed live read of a grant, an Active grant whose scope is not declared) now log an ERROR naming the grant and the cause; each pass touches a heartbeat file and logs a one-line summary (`pass N: G grants, A active, B bound, E errors`) when it changes and at least every 20 passes; the Deployment has a liveness probe that restarts the pod when no pass or grant has completed for `controller.livenessStaleSeconds` (300). The live test files a view-scope grant on a cluster loaded with CRDs, bindings and an unreachable aggregated API and asserts the binding, the log lines, the probe and a stale-heartbeat control.

## 0.2.159

### Added

- **`childKrateo.keycloak.source`: where a child's Keycloak and its Postgres operator come from (profile key, default `profile`, no change for any child).** `installer` makes the child installer's `keycloak` feature the single source (the same cloudnative-pg, keycloak-operator and keycloak pins as the parent): the chart sets `features.keycloak` (values-owned) and the `componentValues` that reproduce the live Keycloak, stops rendering the `cnpg` and `keycloak-operator` init-helm entries, and seeds a one-shot handover Job that moves an existing child's CRD ownership and retires the old operator releases without touching the database, its volume or the Keycloak composition; `childKrateo.keycloak.revertHandover` runs it backwards until the new server has started. `installer` is refused while `childKrateo.keycloak.installerSource.federationMinVersion` is empty, because a `child-sso-federation` release that skips its own Keycloak does not exist yet. The design, the CloudNativePG 1.26 to 1.30 and Keycloak 26.6.3 to 26.8.3 upgrade notes, rollback and open questions: `docs/child-keycloak-one-source.md`. A kind proof (`child-keycloak-source-kind`) moves a realm, a user and a database from the old pins to the new ones.
- **New chart `restore-check`: a weekly automated restore test of the Keycloak PostgreSQL backup.** A platform singleton (published to GHCR, not indexed; off by default, the default render is empty). A CronJob recreates the backup as a throwaway CloudNativePG cluster in its own namespace (`restore-check-scratch`, created by the chart), from an ObjectStore copy that reads the same bucket and prefix with a READ-ONLY credential (a Secret made by an ExternalSecret the chart renders from `s3Reader.externalSecret`: a store kind and name and two remote keys; the chart never holds a value). It waits for the copy to be Ready (RTO), reads `pg_last_xact_replay_timestamp()` from the restored data for the RPO (the end-of-recovery log line is the fallback; neither means a failed run), runs read-only counts on the copy (and, optionally and off by default, the same counts on the live database from a SELECT-only connection Secret, compared with a tolerance), prints one line and deletes the copy. It prints ONE JSON object per set per run on stdout (`{"event":"krateo.backup.restore_check","set":"keycloak","result":"ok|failed","reason":...,"backup_id":...,"newest":...,"rto_seconds":...,"rpo_seconds":...,"run_id":...}`, closed-set values, a field that is not known omitted); an RPO over `rpoTargetSeconds.keycloak (per set: audit 7200, others 93600)` is `result: failed`, `reason: rpo_exceeded`, and the job fails. The copy is checked against the backup copy itself: an init container runs the new read-only `backup-copier inventory` subcommand with the read-only restore credential (newest DONE backup and its end_xlog, oldest begin_time, newest WAL segment), and the copy must replay to all of it, else `verify_failed`. Two Alerts per set (`alerts.observability.krateo.io`, in `alerts.namespace`) read that line: no `result: ok` for `sets.keycloak.alertAfterDays` (8) daily windows, and any `result: failed`. Guarantees: `concurrencyPolicy: Forbid`, one run at a time, an hourly sweeper that deletes scratch objects older than `ttlHours` (6), and RBAC that is two Roles in the scratch namespace, one read-only Role in the source namespace and no ClusterRole; the copy runs the source Cluster's own image (status.image), never a default: the job creates and deletes only the copy's two kinds, never reads a Secret and cannot write anywhere else. The orchestrator is one bash script with `kubectl` and `jq` in the image the repository already uses for shell jobs (no new binary or image); each further backup set is one function plus its values. Tests: helm unittest for every template and refusal, the script against a fake `kubectl` (`restore-check/tests/script.sh`), and a kind test (`restore-check-kind` workflow) with CloudNativePG 1.30.1, plugin-barman-cloud v0.16.0 and an S3 stand-in, restoring with a key that is read-only on the bucket, with a wrong-serverName control, impersonated access reviews and the sweeper. The release package list and count (twenty-nine charts) and `docs/release.md` include it. No change to any other chart. The chart declares its own recovery-only ObjectStore for the protected backup copy (no retention policy, read-only credential, `sets.keycloak.objectStore.sidecar.checksumsWhenRequired` for S3-compatible stores such as Google Cloud Storage), never the live ObjectStore; the scratch Cluster has no archive or backup configuration and runs the source Cluster's PostgreSQL image, and the run fails with a PostgreSQL major mismatch message if the copy's major differs from it.

## 0.2.158

### Changed

- **Every Alert these charts render is accounted for against maintenance windows, and the choice is tested and documented.** `docs/alerts-maintenance.md` lists each Alert with its interval, its `spec.maintenancePolicy` and why. The two per-tenant LLM Alerts (`llm-budget-*`, `llm-unpriced-*`, interval 1d) already carry `Ignore`, because a scale-down cannot cause a spending or metering condition; the etcd snapshot Alert and the `backup-copy-*` Alerts (absence and failure of work that does not run while the platform is down) keep the default `Suppress`, and tests now assert that. The field needs the alert-provider CRDs `alert-provider-crds` 0.2.98 or later. No interval or rendered Alert changes.
- **`selfservice`: child-sso-federation 0.1.23 -> 0.1.25 (federation and identity charts).** 0.1.25 declares the Keystone federation objects (domain, project, identity provider, mapping, protocol) as resources of the keystone KOG instead of creating them from a Job over the Keystone REST API, so a recreated Keystone or an upgraded child converges to the same objects. It requires keystone KOG 0.4.4 (the federation chart pins it; the domain and project kinds gain a `findby`) and oasgen-provider 1.17.0 or later running in the child (this chart does not install or pin oasgen-provider). Its platform neutron instance reads the Keystone admin Secret and the tenant neutron instance gains the tag kinds, scoped to one namespace. The child's composition API versions (Openstack v0-3-76, keystone KOG v0-4-4, neutron KOG v0-3-0) come from the chart; the values this chart passes are unchanged. Known limit: a create answered with a 5xx before it reaches Keystone is held with `CreateOutcomeUnknown` and not retried (oasgen-provider issue 901). The child installer's `features.oasgenProvider` is now set to `true` and listed in `valuesOwnedFeatures`, so an existing child's Installer CR receives it on the next upgrade and not only a fresh install; no `componentValues.oasgen-provider` is set, so the chart's default projected-token volume stays. The child installer moves 0.3.861 -> 0.3.902 (`childKrateo.installer.version`): it pins oasgen-provider 1.17.0 (0.3.861: 1.11.0), which the federation chart needs. 57 pins move (external-secrets 2.14.0 -> 2.15.0 among them, which `childKrateo.operators.eso` follows) and 2 are added (otel-collector-export, plugin-barman-cloud); rolling this selfservice upgrades every existing child's installer, and each child's control plane restarts once.

## 0.2.157

### Added

- **The `backup-copy` chart can declare its credential Secrets with the External Secrets Operator.** Each endpoint takes an optional `externalSecret` (off by default) next to `credentialsSecretRef`: a store reference and the remote keys of the access key id and the secret access key. When enabled the chart renders an `external-secrets.io/v1` ExternalSecret whose target is `credentialsSecretRef.name`, with the two entries written under that reference's key names, so the credential can come from a secret store instead of a Secret created by hand. A Secret named by several endpoints with the same definition gets one ExternalSecret; two different definitions of the same Secret are refused at render time, and an enabled declaration without a store name and both remote keys is refused. The kind test now gets all its copier credentials this way.

## 0.2.156

### Changed

- **The backup copier now handles live barman archives and an already-populated destination more carefully.** **The copier in 0.2.155 did not skip `.partial` WAL files: it copied them, and this is fixed.** In layout `barman` it never copies a `.partial` WAL file (still being written, or abandoned) and does copy `.history` files, which a recovery onto a later timeline needs. The `newest` field of the result line is now the newest WAL segment copied or already present, ignoring history files and base-backup files, so its age is the copy's recovery point. A job's `schedule` is optional and defaults to hourly (`defaults.schedule`). A destination that already holds WAL written straight to it is handled by the usual rules: a segment with the same content is skipped, one with other content fails the run as a `mismatch` and is left alone, new ones are copied, and no `backup.info` is written while any WAL object is in doubt. The kind test now restores with an identity that can only read and checks the destination is unchanged afterwards, and a control shows a copy missing a needed WAL segment does not recover.

## 0.2.155

### Added

- **A write-once backup copier: the `backup-copy` chart and its `backup-copier` image.** One CronJob per configured job copies a source S3 prefix to a destination bucket that refuses overwrite and delete: layout `barman` copies a barman-cloud backup set (every WAL object, and a base backup only when its `backup.info` says DONE, with `backup.info` written last so it always means a complete backup), layout `plain` copies any prefix of write-once objects. It never overwrites or deletes, skips an object already there with the same size and SHA-256, fails the run (`mismatch`) on one with other content, verifies every written object by reading it back, and never lists the destination, whose credential cannot list. Credentials are Secret references only; the pod is non-root with a read-only root filesystem and no capabilities, the ServiceAccount has no RBAC, and a NetworkPolicy allows DNS and the two endpoints. Each run prints one `krateo.backup.copy` JSON line; two Alerts per job (no ok line for two hours; any failed line) are validated against the real Alert CRD. Proven in CI on kind with two RustFS stores (the destination with Object Lock COMPLIANCE and versioning), a real CloudNativePG cluster archiving through the barman-cloud plugin, and a point-in-time recovery from the destination. See `docs/backup-copy.md`.

## 0.2.154

### Changed

- **Third-party images are at their latest stable release, each pinned by version and digest.** The `alpine/k8s` tools image (trial reaper, break-glass controller, kagent settle, etcd snapshot job and the profile defaults) moves from 1.36.5 to 1.37.4 and now carries its digest; the Go builder of the sandbox runner moves to golang 1.27.5 and its runtime to distroless `static-debian13`. The test images of the kind scripts and workflows move too: kindest/node v1.37.0, ClickHouse 26.11.25.11, busybox 1.38.0, Python 3.15.3, curl 8.24.0, pause 3.10.2, nginx 1.30.9, the OpenTelemetry Collector contrib 0.167.0 and the distribution registry 3.1.4 (a major bump from 2.8.3, used by the sandbox's in-cluster chart registry). The vcluster, CoreDNS, etcd and child Kubernetes pins are untouched.

### Fixed

- **The trusted-tenant pin policy works on Kubernetes 1.37.** On 1.37.0 the apiserver refused `krateo-trusted-tenant-pin` for any pod carrying required node affinity (`type conversion error from struct type v1.NodeSelector to *structpb.Value`), because the policy re-wrote the required term as a JSON patch value. It now drops preferred node affinity and pod (anti-)affinity with `remove` operations and leaves the required term in place, so the resulting pods are identical on 1.36 and 1.37. The trusted-tenant kind test runs on both versions, with a pod without affinity as a control.

### Security

- **Child platforms move to vcluster 0.37.9 with newer, digest-pinned Kubernetes, etcd and CoreDNS.** The `vcluster` CompositionDefinition
  chart pin moves from 0.36.0 to 0.37.9 (vcluster's current long-term line; 0.36 is out of support) and the blueprint now emits
  `composition.krateo.io/v0-37-9`, which `selfservice-status` reads. `child-platform-profile` pins the child's virtual Kubernetes at
  v1.36.8 (was v1.36.0), etcd at 3.6.18-0 (was 3.6.8-0, with three advisories fixed in 3.6.9 to 3.6.14) and CoreDNS at 1.15.0 (was 1.14.2,
  with nine high advisories), each by version and digest. Existing children upgrade in place when their `Vcluster` is re-applied at the new
  version: the control plane and etcd restart once, data and the in-child namespaces are kept. The CompositionDefinition pin is owned by
  the installer and must be rolled first, because the blueprint's `Vcluster` kind is only served at `v0-37-9` once it is.

## 0.2.153

### Changed

- **`break-glass`: the binding guard's DELETE rule now mirrors CREATE.** `krateo-break-glass-bindings` used to let the controller delete any binding named `pam-*` that carried a non-empty grant label. It now allows a delete only when the binding is named `pam-<grant>-<uid>` built from its own `breakglass.krateo.io/grant` and `breakglass.krateo.io/grant-uid` labels and both labels are present and non-empty, the exact shape the controller creates. A `pam-*` binding with a mismatched name or without the grant-uid label is refused. Tests: `binding_policy_test.yaml` and the kind test (a mismatched name and a missing grant-uid label are refused, the controller's own delete of a correct binding still passes).

## 0.2.152

### Fixed

- **The etcd snapshot of a tenant child is taken on a cluster that has no nodes at night.** The CronJob ran once, between 01:00 and 04:59 UTC, so a night without nodes meant no snapshot and a Failed Job (`DeadlineExceeded`). It now runs every hour and takes a snapshot only when the child's newest ready one is older than `etcdSnapshots.maxAgeHours` (24, new profile value): the first hour the cluster is up after a gap takes the backup, the other runs log `last good snapshot <age> old, skipping` and prune nothing. The schedule is `etcdSnapshots.schedule` (empty: hourly at a per-namespace minute). The Job uses `concurrencyPolicy: Replace` and a 2 h deadline, so a Job that waited for a node is replaced the next hour and leaves no Failed Job. A snapshot attempt that fails is deleted by its own run instead of staying until the next success. A new Alert `<child>-etcd-snapshot` in `krateo-system` fires when no good snapshot was confirmed for `etcdSnapshots.alertAfterHours` (26, at most 60) hours; it reads the job's log line `etcd-snapshot-good`, so it needs the platform's log shipping.

## 0.2.151

### Breaking

- **break-glass: the controller can write only its own bindings, and the admin group setting is now a list.** A new
  ValidatingAdmissionPolicy, `krateo-break-glass-bindings`, applies only to the controller's ServiceAccount. It allows creating a
  binding only when it is named `pam-<grant>-<uid>`, carries the grant and grant-uid labels, binds one of the declared scopes' roles and
  has the single subject Group `<certGroupPrefix><grant>:<uid>`; it allows deleting only a binding that carries the grant label and is
  named `pam-*`; it refuses every update. Until now the controller's `create` and `delete` on bindings (which RBAC cannot narrow, as the
  names are dynamic) let a compromised or buggy controller delete any ClusterRoleBinding in the cluster. **`adminGroup` is replaced by
  `adminGroups`** (default `[admins]`, at least one entry; `system:*`, `krateo:*` and `*` are refused at render): a member of any listed
  group may file, approve, deny and revoke, the admin ClusterRoleBinding gets one subject per entry, and `portal.adminGroups` defaults
  to the list. The reason is that a planned change of group names from bare names to full paths (`admins` to `/admins`) needs both forms
  accepted for a window. The values schema is closed, so a stale `adminGroup` fails the install. This is a breaking values change for
  anyone who set `adminGroup`; the chart is not installed anywhere known.

### Added

- **`selfservice`: the service desk can read a request's status and timestamps, per instance, off by default.** New value `childKrateo.serviceDesk.history` (default `false`; byte-identical render while off) enables the `zendesk-kog` 0.5.0 kind `ZendeskRequestHistory` in the child, through the existing organisation: `restDefinitions.history.enabled` in the child installer values and `history: true` on the organisation, whose Configuration names the same end-user token Secret and whose Role for `requesterGroups` gains the kind's read rules. The kind is read-only and writes nothing to the ticketing system. Needs a child installer release that pins both `zendesk-kog` and `zendesk-organisations` at 0.5.0 or later: the render refuses the option when `childKrateo.installer.version` is older than that release, because `zendesk-organisations` would refuse `history` and the child's install would fail. With `verifyRequest.id` set and `history` on, the verification Job also checks that the request's history object carries a status and a created time. Tests: `child_service_desk_kinds_test`; `hack/check-child-installer-schema.sh` renders the shape once the pinned installer declares it. See docs/service-desk.md.

### Changed

- **The LLM budget and unpriced-usage alerts keep firing during a planned maintenance window.** Both Alerts now carry `spec.maintenancePolicy: Ignore`, because a spending limit and a metering gap are not about availability. The field is rendered only where the cluster's Alert CRD declares it (alert-provider CRD chart 0.2.98 or later); on an older CRD the Alerts render as before.

## 0.2.149

### Added

- **`selfservice`: the service desk can read a request's conversation and reply to it, per instance, off by default.** New values `childKrateo.serviceDesk.conversation` and `.reply` (default `false`; byte-identical render while off) enable the `zendesk-kog` 0.4.0 kinds `ZendeskRequestConversation` and `ZendeskRequestReply` in the child, through the existing organisation: `restDefinitions.conversation/reply.enabled` in the child installer values and `conversation: true` / `reply: true` on the organisation, whose Configurations name the same end-user token Secret and whose Role for `requesterGroups` gains the kinds' rules. Needs a child installer that pins `zendesk-kog` 0.4.0 or later (the installer owns the pin; 0.3.860 pins 0.3.5 and refuses the keys). New value `childKrateo.serviceDesk.verifyRequest.id` (default empty) renders a one-shot Job in the child that checks conversation order, the reference line, a reply read back and no duplicate send on a retry, printing PASS/FAIL lines only and reading no Secret. Tests: `child_service_desk_kinds_test`; `hack/check-child-installer-schema.sh` renders the shape once the pinned installer declares it. See docs/service-desk.md.

### Changed

- **The break-glass group is now bound to the Grant's uid.** While a Grant is Active, the controller binds the group
  `krateo:pam:<grant>:<uid>` (the live Grant's `metadata.uid`) instead of `krateo:pam:<grant>`, in a binding named `pam-<grant>-<uid>`, so
  a Grant deleted and re-created under the same name is a different group and a client certificate copied from the old one matches no
  binding. The controller also sweeps bindings whose grant is gone or has another uid (it now holds `list` on bindings). The old group
  shape is bound and accepted nowhere. The group prefix is the new value `certGroupPrefix` (default `krateo:pam:`, must begin with it), which MUST equal the identity service's `pam.certGroupPrefix`. The Secret `pam-<grant>` and the Grant CRD are unchanged.
- **`break-glass` docs: the privileged-session hop does not yet audit or record.** The README now states that the hop, as first shipped in gateway policies 0.8.20, logs one line per request without the caller's identity, writes no audit records and records no sessions, so it must stay disabled where privileged sessions must be audited or recorded; grants themselves are audited independently.

## 0.2.148

- CI and release process: **changelog entries are now one file per pull request** in `changelog.d/<slug>.md` instead of a bullet at the top of the "Unreleased" section of `CHANGELOG.md`, which made every merge conflict every other open pull request. `hack/changelog-assemble.sh X.Y.Z` moves the fragments under a `## X.Y.Z` heading (deterministic order, fragments deleted) and the release workflow refuses a tag whose `CHANGELOG.md` has no such heading or whose `changelog.d/` still holds fragments, so the assembly pull request is merged BEFORE the tag is cut (`docs/release.md`, "Before the tag"). The `changelog` job of `lint.yaml` fails a pull request that edits the Unreleased section and accepts only the script's exact output. Tests: `hack/test-changelog-assemble.sh`, `hack/test-changelog-check.sh`. No chart change.

### Added

- **`break-glass`: the PAM gateway may `get` a grant.** ClusterRole `krateo-break-glass-pam-hop-grants` (`get` on `grants`, no list, watch, status or write) bound to `pamHop.serviceAccount`, the same ServiceAccount and required name as its Secret access. Unit tests pin the rules and subject; the kind test asks the API server as the gateway, with a planted control.
- **`break-glass`: Approve, Deny and Revoke on the admin page.** The grants table gets three row actions. Each is a rest action whose `target` carries `subresource: status` and sends a merge patch `{"status": {...}}` to the grant's status subresource with the signed-in person's own token: Approve (`phase: Approved`, `approvedBy`) and Deny (`phase: Denied`, `deniedBy`) on a Requested grant that is not the viewer's own, Revoke (`phase: Revoked`, `revokedBy`) on an Approved or Active one. The decider's name is the signed-in username (the table now declares `identityContext: [username]`, and the list RESTAction returns it). The admission policy is unchanged and still decides who may do what: approver in `adminGroup`, never the requester, the step-up group for approve and deny, the decider's own name recorded. Each action confirms in its own words; under "What will be sent" the portal shows the patch body as sent, not a computed result. Needs frontend and frontend-crds 1.8.222 or later.
- **`break-glass`: the frontend floor is 1.8.222** (`krateo.io/requires-frontend` and `requires-frontend-crd`, was 1.8.214): below it the CRD drops `target.subresource` and the three actions would address the grant itself.
- **`break-glass`: the admin group's right on `grants/status` is `get` and `patch`** (was `get`, `update`, `patch`). Approve, deny and revoke are merge patches, so `update` is dropped; the group has no `patch` or `update` on the grant itself, so no way to change its spec. The kind test checks the narrowed rights.
- **`selfservice`: platform key `groups-dual-form` (default `"false"`) passes the step-up admin group in both forms.** `"true"` adds `mfa.adminGroups: [<group>, /<group>]` to the `child-sso-federation` release values, beside the single `mfa.adminGroup`, so the membership check accepts the bare and the full-path form while a platform moves between them (needs a `child-sso-federation` that reads `mfa.adminGroups`). Off, the release values are byte-identical. Tests: `groups_dual_form_*`.

### Changed

- **`break-glass`: the step-up refusals carry the portal's step-up marker.** The approve and deny refusals for a missing step-up group now start with `krateo:step-up-required acr=<stepUpAcr> capability=break-glass-approve|break-glass-deny;` (new value `stepUpAcr`, default `gold`, empty drops it), so the portal offers the step-up sign-in when the status write exists. Deny's rule is split so the marker appears only when the step-up group is the missing thing. Kind test asserts the marker on both refusals, its absence on an unrelated refusal, and a planted control.
- **The tenant's budget Alert `llm-budget-<instanceName>` moves from `krateo-system` to the composition's own namespace**, so a tenant sees its budget Alert, state and state history where it sees its other objects (read-only, with the alert viewer role bound in its namespace; needs alert-provider 0.2.96 or later, which reconciles Alerts in every namespace). It is an aggregated-value Alert and opens no Incident in any namespace, as before. `llm-unpriced-<instanceName>` stays in `krateo-system`. The name is unchanged; the query is not scoped by the namespace, so the explicit tenant filter stays; no credential is added to the tenant namespace; the chart writes no `krateo.io/composition-*` label (the composition controller stamps them). **Migration:** on the next composition update Helm removes the old Alert from `krateo-system` (it is in the previous release manifest and not in the new one) and creates the new one; the provider treats that as delete + create, so the Alert's state history restarts. Nothing to do by hand. Tests: `llm_budget_alert_test`, `platform_hostile_cr_test`.
- Child installer 0.3.858 -> 0.3.861 (the parent installer tag, which children follow). 6 pins move: frontend, frontend-crd and builder-gate 1.8.220 -> 1.8.221, kagent 0.1.30 -> 0.1.31, agentgateway-policies 0.8.18 -> 0.8.19, showback 0.12.6 -> 0.12.7; the installer's core-provider and core-provider-crds 2.13.177 -> 2.13.179. Nothing this chart writes is removed, retyped or newly required in the installer's values schema. **Rolling this selfservice upgrades every existing child's installer through the composition update**: each child's control plane restarts once, and from the children's actual baseline 0.3.834 (45 pin entries, core-provider 2.13.175 -> 2.13.179) their composition controllers also roll once. Measured: docs/log.md.
- **`selfservice`: child-sso-federation 0.1.22 -> 0.1.23 (federation and identity charts), and two OpenStack features an admin can switch on per child.** `childKrateo.ssoFederation.openstack.tenantServiceUser.enabled` creates a Keystone service user with only `member` on the tenant project (password minted in the child, Secret `tenant-openstack-clouds`). `childKrateo.ssoFederation.openstack.platformNeutron.{enabled,networksNamespace,readerGroups}` installs a platform neutron instance in the child and a read-only Role on `neutronnetworks` in `networksNamespace` (empty: the federation chart's default) for `readerGroups`. Both are off by default and passed to the federation release only when on, so a child that sets neither renders byte-identical release values; the only change of a default render is the two pin versions. `readerGroups` empty defaults to the tenant's own group, the one the step-up gate already uses (the parent SSO instance group, else `adminGroup`, else `<instanceName>-admins`), not the federation chart's `devs`, which no child group is guaranteed to carry. Render guards on the merged values: both flags must be booleans, `networksNamespace` a valid namespace name, `readerGroups` a list of non-empty strings; the schema has no `required`, conditionals or defaults for them. Tests: `child_sso_federation_openstack`. Enabling a feature on an existing child changes its release values, so that child's init-helm re-renders once.

### Fixed

- **The key-rotation CI proof no longer fails intermittently on a key it read too early.** `hack/kind-llm-key-rotation.sh` read the
  generated key once after a force-sync and then waited 90 s for the gateway to accept that value. When External Secrets wrote the
  staging Secret a second time, the chart staged the newer key and the old value was never accepted. The proof now renders, reads the key
  the Secret holds at that moment and waits, bounded, for the gateway to accept that same key (it prints a NOTE when the value moved).
  No assertion is weaker: the staged key must still be accepted, the previous key must stay accepted, and the child's key must never be refused.

### Carried over from Unreleased

- **Trusted tenants' child DaemonSets schedule: the pool taint is hidden from the child and enforced on the host.** The child sees the pool's real nodes with their taint `krateo.io/trusted-tenant=<namespace>:NoSchedule`, so the child's DaemonSet controller gave every DaemonSet DESIRED 0 (OpenStack's neutron agent and openvswitch, monitoring, anything). `templates/vcluster.yaml` now sets `sync.toHost.pods.enforceTolerations: ["krateo.io/trusted-tenant=<namespace>:NoSchedule"]` for a trusted tenant (same gate as the node sync): vcluster 0.36 then leaves that taint out of the synced nodes and adds that toleration to every pod it writes to the host, where the pin and guard policies still decide placement. **Each trusted child's control plane rolls once** (the Vcluster spec changes). `tenant-placement`: the pin policy now keeps a pod's required node affinity (it can only narrow the pool) instead of removing all affinity, so a DaemonSet pod stays on its node in a multi-node pool; preferred node affinity and pod (anti-)affinity are still dropped. Tests: `trusted_gate_*` unit suites; `hack/kind-trusted-tenant-nodes.sh` now uses a two-node pool and a DaemonSet (DESIRED/READY 2, node match, toleration once, plain pods in the pool) with a planted control (DESIRED 0 without `enforceTolerations`).
- **BREAKING for `v1alpha1` users: `announcements` replaces the single optional pair `spec.key` / `spec.params` with two named pairs.** The `Announcement` CRD now has optional `titleKey` + `titleParams` and `textKey` + `textParams` (key: string, at most 128; params: object, at most 16 entries, string values at most 256 each); `title` and `text` stay required and are the portal's fallback. `key` and `params` are **removed with no alias**: a strict `kubectl apply` of an object that sets them is refused (`unknown field "spec.key"`), a client that skips validation has them pruned, and an existing object that carried them loses them on its next write. No data is migrated (no Announcement exists on the demo cluster). The RESTActions' output projection emits `titleKey`, `titleParams`, `textKey`, `textParams` only when set, instead of `key`/`params`. The order is now documented as a guaranteed contract (unchanged: severity error, warning, info, then `startsAt`, namespace, name, cut at `maxItems` after sorting; byte-deterministic); the portal takes the first N items as returned and never sorts. `announcements-service` now DERIVES the blueprint from the composition identity in its extras (`name`, `namespace`, `apiVersion`, `kind`): two reads as the caller (API discovery for the plural, then the composition), blueprint = the composition's `krateo.io/composition-definition-name` label (the CompositionDefinition that owns it, which is the blueprint); an unreadable or missing composition gives the home list with no error text; an explicit `blueprint` extra still overrides; every spliced value is validated as a DNS-1123 name. Chart version stays stamped by the release. Tests: helm unittest for the new fields and the absent `key`/`params`; `tests/filters.sh`; the kind test gains the four-field and title/text-only cases, the removed-`key` refusal and prune controls, an out-of-order insert asserting the exact sequence with a reversed-list control, and the derived blueprint (own composition, a caller without read access, a missing composition, malformed names, the override, a label-removal control).
- CI: the trial-info kind test (`hack/kind-trial-info.sh`) now upgrades from a fixed previous chart, commit `b1db46bf` (the parent of the change that moved the trial facts out of the vcluster config), instead of the base of the pull request. With main already carrying the new chart, the base-relative control could never hold and the job failed at step 1 on every pull request. A missing pinned commit now fails with a message that names it. No chart change.
- **`break-glass`: an admin page "Break-glass access" to list grants and request access from the portal** (`portal.enabled`, default false, as the announcements page is for its own default). A Table of every grant (name, requester, scope, reason, duration, phase as a status pill, approvedBy, expiresAt, and on an Active grant the line that access goes only through the PAM gateway route) and a "Request access" form (scope from the declared scopes, reason, duration up to 4h, default `defaultDuration`). Everything is the signed-in person's own: the requester is not a field, it is stamped from the caller's token (`identityContext: [username]`), no RESTAction writes and no ServiceAccount acts for the person, and the admission policy decides. Readable by `portal.adminGroups` (default the admin group) through one namespaced Role by name; no tenant, no `system:*` group. **Approve, Deny and Revoke are not on the page:** they are writes to the `grants/status` subresource, which the portal's rest actions cannot address (see the chart README, which also records how the portal's step-up trigger works and why this chart's approve refusal does not engage it yet). Tests: helm unittest, the list filter against grant lists, the widgets against the frontend CRDs, and kind (a tenant and a plain signed-in user cannot read the page, with a planted control; the form's fields become a Grant the policy admits only for the filer).
- CI: the trial-info kind test pulls its node and probe images through mirror.gcr.io. No chart change.
- **Fix: a change of a tenant's trial length or plan no longer restarts the child's control plane.** The trial's end and the plan used to be written
  into the child's `krateo-system/tenant-trial` ConfigMap through the vcluster init manifests, which vcluster hashes into `vClusterConfigHash`. An admin editing
  `tenant-trial-durations` (or moving a tenant between plans) therefore gave the Vcluster release a new revision with a new hash and rolled the control plane,
  which needs two more CPUs during the roll. They now travel as data, the way `tenant-credit` does: the chart renders the host ConfigMap `<cluster>-trial-info`
  (keys `expiresAt`, `plan`; only while the tenant has a trial deadline) in the tenant's namespace, and a STATIC `sync.fromHost.configMaps` mapping
  `/<cluster>-trial-info` -> `krateo-system/tenant-trial-info` copies it into the child. The child-side name is new on purpose: vcluster deletes an init-manifest
  object when it leaves the manifests, which would race a synced object of the same name. **This chart needs a child installer whose portal reads
  `tenant-trial-info`** (the dashboard-page RESTAction `tenant-trial`, which reads `tenant-trial` today, and the Role that lets the tenant read it, which names the
  ConfigMap); the render fails when `childKrateo.installer.version` is below 0.3.854, the first installer whose portal (1.8.306) reads it. The first upgrade of an existing child changes the
  config once (the init-manifest ConfigMap leaves, a mapping key arrives), so the control plane rolls once, in the same roll as the other changes of this release that do that.
  For the minutes between vcluster deleting `tenant-trial` and the portal upgrading to the new name, the trial strip may be missing in the child; the gateway's enforcement and the
  host's deadline do not depend on it. After that, a trial length or plan change reaches the child within the sync interval and moves nothing in the vcluster config. Tests:
  `trial_info_outside_config_test`, `hack/vcluster-config-determinism.sh` (byte-identical Vcluster spec for two trial lengths and for trial against standard, with a planted
  control that puts the old ConfigMap back), and the kind job `trial-info-kind` (real vcluster: unchanged StatefulSet generation, pod UID, restart count and config hash across
  a trial-length change and a plan change; the upgrade from the previous chart; a negative control on the previous chart, which restarts; a real helm install and uninstall for teardown).
  The audit of every other value in the vcluster config is in docs/trial-lifecycle.md.

- **Group strings: the fixed `admins` becomes a platform key, and a group name that is not a legal object name is derived.** Neutral at the defaults: every default render is byte-identical (random key fields excepted). `selfservice`: new optional platform key `admin-groups` (comma-separated list, default `admins`; both forms at once, `admins,/admins`, while a platform moves between them) replaces the fixed `admins` in the service desk's default `requesterGroups` and the platform status page's default `readerGroups`, so a platform whose groups claim carries full paths (`/admins`) sets it once; it is read from `krateo-system/selfservice-platform` only, never from the composition. `child-platform-status`: the Role and RoleBinding for a reader group were named `<group>-read-platform-status-page`, which is invalid for a path such as `/acme/dev`; a group with no `/` is used unchanged, any other becomes `<sanitised>-<first 8 hex of sha256(group)>` (sanitised: lowercase, runs of other characters to `-`, at most 40 characters; the render fails rather than cut a name over 253 characters). The binding subject stays the group string exactly as given. The group `<instanceName>-admins` that the child's SSO federation creates inside the child is not changed. Tests: `admin_groups_*`, and the name cases in `child-platform-status/tests/page_test.yaml` (`/acme/dev`, `admins`, a 70-character path).
- **New chart `break-glass`: privileged cluster access is presentable only through the PAM gateway route, and only while a four-eyes grant is active.** A platform singleton. A cluster-scoped `Grant` (requester, reason, scope, duration up to 4h) is approved by a different admin who carries the step-up group; ValidatingAdmissionPolicies enforce who may create, approve, deny and revoke and that only the controller sets Active or Expired. On approval the controller binds ONLY the group `krateo:pam:<grant>`, and removes the binding and the credential Secret at expiry or revoke. Namespace `krateo-pam-credentials` gives `get` on secrets to the gateway's ServiceAccount only; a CSR policy keeps approval of client certificates to authn. Replaces the Kyverno-based design; the chart binds nothing privileged to a person.
- Child installer 0.3.844 -> 0.3.858 (the parent installer tag, which children follow). The tag moves frontend, frontend-crd and builder-gate 1.8.218 -> 1.8.220 and the portal line 1.8.305 -> 1.8.306 (portal, portal-agents and 15 page charts a child deploys); core-provider and core-provider-crds stay 2.13.177. Also moved in a default child: authn and authn-crd 0.69.0 -> 0.70.0, alert-provider(-crd) 0.2.94 -> 0.2.95, incident-provider(-crd) 0.19.0 -> 0.20.0, blueprint-render-service 0.8.0 -> 0.9.0. 35 pins move, none is added or removed. Nothing this chart writes is removed, retyped or newly required in the installer's values schema. **Rolling this selfservice upgrades every existing child's installer through the composition update**: the pin is part of each child's vcluster config, so each existing child's control plane restarts once and the portal charts roll. Measured: docs/log.md.
- **`selfservice`: platform key `groups-full-path` (default `"false"`) drives the groups claim form.** `"true"` sets `full.path` to `"true"` on the groups mapper of every child's parent-SSO client and passes `groupsFullPath: true` to `child-sso-federation`, so one platform value drives parent and children (it must equal the parent realm's). Optional, platform-owned, validated. Default render unchanged byte for byte; no group name or default changes. Tests: `groups_full_path`.
- **LLM client key rotation is automatic, on a schedule or on demand, with no human step.** Replaces the annotation-driven overlap, switch, done rotation (the annotation `krateo.io/llm-key-rotation` is no longer read). For every tenant with agents on, an External Secrets `Password` generator and `ExternalSecret` `<cluster>-llm-client-next` are always rendered, `refreshInterval` from the platform key `llm-key-refresh-interval` (default `720h`, `0` = only on demand, at least one minute otherwise; standalone: `childKrateo.agents.keyRotation.refreshInterval`). Each render takes one step from the state the previous render left: **stage** (the free hash Secret takes the new key's hash, the child still holds the old key), **promote** (the host Secret `<cluster>-llm-client` takes the new key; vcluster syncs it into the child, kagent rolls the agents once; the old hash Secret is stamped `krateo.io/superseded-at`), **retire** (the old hash Secret is no longer rendered after `llm-key-grace-window`, default `24h`, `0` = at the next render). A new key waits while an old one is inside its window, so a second rotation never cuts a key early. The key the child holds is never refused. On demand: annotate the ExternalSecret with `force-sync` (README, "Rotating tenant AI keys"). Helm and External Secrets never own the same object: the generated key lands in its own Secret `<cluster>-llm-client-next` (owner External Secrets), the host Secret stays the release's. **Upgrading an existing tenant rotates its key once** over the next reconciles (no control-plane restart; the agents roll once), which is how an exposed key is replaced; the old key stays accepted for the grace window. A fresh install still seeds its first key once with Helm and replaces it the same way. The gateway chart needs no change (it already accepts two hash Secrets and reads them live). New platform keys `llm-key-refresh-interval`, `llm-key-grace-window`. Tests: 17 `llm_key_rotation_*` unit suites; `hack/kind-llm-key-rotation.sh` rewritten (real External Secrets 2.14.0 and agentgateway: automatic adoption, force-sync, refresh interval with a control, defer, real `helm upgrade` ownership).
- **`announcements`: an admin page to publish, edit and withdraw announcements from the portal** (`portal.enabled`, default true). A page "Announcements" (menu group Administration, `/announcements`) with a Table of every announcement (severity, title, scope, namespace, blueprint, startsAt, endsAt, active now), a create Form (severity, title, text, startsAt, endsAt, scope platform or tenant with the tenant namespace picked from the namespaces the admin may create in, optional blueprint) that POSTs the Announcement to the chosen namespace, and per-row Edit (merge-patch) and Withdraw (confirmed delete). Three admin RESTActions feed it. The page objects are readable by `portal.adminGroups` (default `adminGroups`) only, through one namespaced Role, so a tenant has no menu entry and gets 403 on the widgets; the writes are the existing admin ClusterRole. Needs frontend and frontend-crds 1.8.214 or later. Tests: helm unittest for the page objects and their RBAC, and a kind section (an admin may get the page widgets, a tenant gets 403, with a planted control that makes the page readable by `system:authenticated`). No change to any other chart.
- **The child admin's password is generated in the tenant's namespace and never sits in a composition.** `childAdmin.password` is deprecated: the CRD refuses it on a new composition (CEL rule on `childAdmin`; an existing composition that carries it keeps working while `childAdmin` is unchanged). With parent SSO off, External Secrets' Password generator makes the host Secret `<instance>-admin-password` once (`refreshInterval: "0"`) and vcluster `sync.fromHost` puts it into the child as `krateo-system/admin-password`, where the portal's built-in `admin` and authn read it; the `Vcluster` spec no longer seeds the Secret. An existing tenant is migrated without a new password: the value is read once from the composition's deprecated field, or from the live `Vcluster`'s init manifests, into an adopted host Secret (label `krateo.io/admin-password-source: adopted`), so the current admin is not locked out; each existing child's control plane restarts once (the spec changes). The render fails closed when it cannot tell that no password exists. The old value stays readable in the composition and in Helm history until removed: rotate it (docs/child-admin-password.md). No tenant-side reveal exists yet (tenants never get Secrets); the portal form and the access-request flow must stop sending `childAdmin.password`. Tests: helm unittest `child_admin_password_*` (and the five snapshots, whose only change is the removed seed and the added mapping), `hack/kind-child-admin-password.sh` (real vcluster and External Secrets), and `hack/check-rendered-credentials.sh`, a scan of every rendered chart for credential-shaped values in non-Secret objects, in the lint workflow, with a planted control. The CI and preview render values drop the password.
- **New chart `announcements`: maintenance, incident and general notices for the portal.** A platform singleton (published to GHCR, not indexed). It ships the namespaced `Announcement` CRD (`selfservice.krateo.io/v1alpha1`: `severity` info|warning|error, `title`, `text`, `startsAt`, `endsAt` with a CEL rule that `endsAt` is after `startsAt`, optional `blueprint`, `key`, `params`), the RBAC, and two RESTActions that return only the notices active now for the caller: `announcements-home` (platform notices plus the caller's own tenant's) and `announcements-service` (the same plus the notices for the `blueprint` passed as a request extra). Scope is the namespace: an Announcement in the platform namespace (`platformNamespace`, default `krateo-system`) is everyone's, one in a tenant namespace is that tenant's. Every signed-in user reads the platform namespace; a tenant reads its own namespace only, through a ClusterRole that is never bound by the chart and joins the tenant reader (the `tenant-access` convention); admins (`adminGroups`) write in every namespace. No ClusterRole is bound to tenants. Tests: helm unittest, the RESTAction filters against time-built fixtures (`tests/filters.sh`), and a kind test (`announcements-kind` workflow) with CEL negatives, impersonated read and write checks per user, and planted controls that remove the namespace restriction. The release package list and count (twenty-seven charts) and `docs/release.md` include it. No change to any other chart.
- Two test fixture charts for the blueprint sandbox's sandbox-values preflight, published by the release and not indexed (channel none), like the other fixtures:
  `fixture-sandbox-values-oversize` (a valid map `sandbox-values.yaml` of 66560 bytes, 1 KiB over the runner's 64 KiB cap) and `fixture-sandbox-values-not-a-map` (a list).
  Both render at their defaults. A Go test in `blueprint-sandbox-runner` loads each file and asserts the preflight refuses it (`oversize`, `not-a-map`). The release's
  package list and count (twenty-six charts) and `docs/release.md` include them. No change to any shipped chart.
- **selfservice: the trusted-tenant gate now requires the labelled guard.** The gate in `templates/vcluster.yaml` lowered the pod-security floor to `privileged` once the pin and `krateo-trusted-tenant-guard` (each with its binding) existed. Since the guard was split in two, that left the namespace-label arm (`krateo-trusted-tenant-guard-labelled`) unchecked, so the gate could report enforcement while pods in a `krateo.io/tenant=true` namespace were unguarded. It now requires all six objects (pin, guard and guard-labelled, policy and binding each); with any missing the floor stays `baseline`. The granted, no-pool and undesignated gate tests carry the new fixtures, and `trusted_gate_no_labelled_guard` covers the missing binding.
- **`tenant-placement`: the trusted-tenant guard no longer sees non-tenant pods.** `krateo-trusted-tenant-guard` matched every pod create/update in every namespace (`failurePolicy: Fail`) and tested "tenant-originated" inside its validation, so any evaluation error would have refused pod writes cluster-wide. The test is now admission-time scoping: arms 1-2 (pod label `vcluster.loft.sh/managed-by`, namespace name `tenant-*`) are a `matchConditions` entry on the existing policy; arm 3 (namespace label `krateo.io/tenant=true`) is a `namespaceSelector` on a new policy `krateo-trusted-tenant-guard-labelled` (`namespaceObject` is not available in `matchConditions`). Same rule in both, `failurePolicy` still `Fail`; decisions for every tenant pod are unchanged. The kind test gains one case per arm and a control against the previous guard. A new ValidatingAdmissionPolicy and binding appear on upgrade.
- CI: `hack/crdgen-live.sh` prints `REFUSED key=... msg=...` for each refusal case and now fails if any `!has(self.X)` rule in the schema (today `renderPreview`) has no refusal case refused with that rule's own message, so a rule the generator drops fails loudly; a planted control (a CRD generated with the `!has` rules removed) proves that assertion fails and names the key. No chart change.
- **core-provider's two non-True conditions on this chart are cleared at their cause.**
  - `SchemaDefaultsMatchValues`: the array item default `childKrateo.agents.budgetAlert.costSources[].kind: request` has no `values.yaml`
    path (core-provider flags every default below `items` by design), applied to the portal form only, and the template already treats an
    absent `kind` as `request`: it is removed. The `datastore: etcd` schema default STAYS and the condition stays False for it, by
    design: it is the portal create form's pre-fill, and it cannot be a `values.yaml` key because the CRD must not default older
    instances (sqlite, or no datastore). It clears when the portal supports form-only initial values.
  - `ChartImagesRecorded`: core-provider renders the chart with `render-values.yaml` and no cluster, where `lookup` answers nothing, so the
    render failed on the absent ChildPlatformProfile. `render-values.yaml` now sets `renderPreview: true`, and only with that flag and no
    profile found does the chart read the stand-in `files/render-profile.yaml` (the profile chart's default profile, generated and kept in
    step by `hack/gen-chart-ci.sh --check`). A real profile always wins; without the flag the render fails with the same message as before;
    the generated CRD refuses `renderPreview` on a composition (`!has(self.renderPreview)`), so no installed instance can run on the
    stand-in. The render now lists every image the chart can deploy (the settle/snapshot image and the Keystone image).
    Tests: `render_preview`; checks: `hack/check-render-values.sh`, `hack/check-default-render.sh`.
- **`tenant-onboarding`: per-tenant quota overrides (`resourceQuota.overrides`).** An admin can give named tenant namespaces a different `tenant-quota` (any of `persistentvolumeclaims`, `pods`, `requests.cpu`, `requests.memory`) while every other tenant keeps `resourceQuota.hard`. Each key replaces that default for that namespace only, the etcd surge still applies on top, and an edit or removal reaches existing tenants on their next sign-in or background scan. Default `{}` renders exactly what it did before.
- Docs: `docs/trusted-tenant-placement.md` no longer says the trusted render sets `sync.toHost.pods.enforceTolerations`. It does not: the render sets `podSecurityStandard: privileged` and syncs the pool's nodes by label, and the pool toleration is added on the host by the `krateo-trusted-tenant-pin` policy. No chart change.
- CI: the `chart-images` pin (lint, and the gate fetched by `chart-images-control`) and the `release-oci` pin move to krateo-platformops/.github `a4fffc23` (main 2026-12-16), which withdraws the early stop of the image wait that `8057cfba` introduced (a Docker Hub refusal is again reported but the wait keeps its full budget). `component-image-build` stays at `8057cfba`. Inputs, secrets and outputs of both workflows are unchanged. No chart change.
- CI: the shared-workflow pins for `component-image-build` (release, blueprint-sandbox-runner), `chart-images` (lint, and the gate fetched by `chart-images-control`) and `release-oci` move to krateo-platformops/.github `8057cfba` (main 2026-12-16), which pulls its qemu, registry, kindest/node and BuildKit images through mirror.gcr.io instead of Docker Hub. The callers' inputs and secrets are unchanged (the only interface difference is a new `creates` output on `chart-images`). No chart change.
- CI: the LLM client key upgrade test (`hack/kind-llm-key-upgrade.sh`) now upgrades from the fixed tag `0.2.145`, the last release whose chart still carries the raw key in the Vcluster spec, instead of the newest tag. The key moved out of the spec in 0.2.146 (synced from the host Secret), so from then on the newest tag was already migrated and the test's control failed (`the old render does not carry the key in the spec`). `OLD_REF` still overrides it, and the control fails with a message naming the ref if it points at a migrated chart. No chart change.
- **`tenant-placement` now declares `kubeVersion: ">=1.36.0-0"`.** The chart renders a MutatingAdmissionPolicy, which Kubernetes serves only from 1.36, so an install on an older cluster now fails at once with a clear version error instead of a missing-kind error. The `-0` lets versions like `v1.36.6-gke.1146000` match. The default-render CI check passes `--kube-version 1.36.0` for this chart.
- Child installer 0.3.834 -> 0.3.844 (the parent installer tag, which children follow). The tag moves core-provider and core-provider-crds 2.13.175 -> 2.13.177, the portal line 1.8.303 -> 1.8.305
  (it adds the blueprint-onboarding-page chart, a page that creates its own namespace and joins the existing `pages` pool) and the frontend, frontend-crd and builder-gate pins 1.8.215 -> 1.8.218.
  Nothing this chart writes is removed, retyped or newly required. The pin is part of each child's vcluster config (the installer helm chart version), so each existing child's control plane
  restarts once with this release; core-provider, its chart inspector and every composition controller then roll once, and each composition CRD gains three status fields. The portal's
  Kyverno-computed admins-read policy is off in a child (`adminGroupReadAccess` is not set).
- CI: the egress kind test's negative control no longer depends on the base branch. It upgraded from the base branch and expected that chart to still reset
  `krateo.io/lb-addresses`; once the base had the fix, the control could never pass. It now runs against the pinned tag `0.2.145` (`DEFECT_REF`), a version known to
  have the defect, and fails if that ref ever contains the fix commit. The real upgrade check (previous chart -> this branch) still uses the base branch. No chart change.
- **The chart declares itself an outcome for the Marketplace.** `chart/Chart.yaml` now carries `krateo.io/kind: outcome`, `krateo.io/category: environment`
  (was `application`, which is outside the closed vocabulary) and `krateo.io/requires-crd: vclusters.composition.krateo.io`, the CRD of the Vcluster the
  chart renders. `krateo.io/creates` is not authored: the release stamps it from the render. The description still says the child carries the OpenStack
  catalog, which a default render confirms (an `openstack` registerOnly entry), so it is unchanged.
- **Fix: an unknown key in an LLM cost source now fails the render.** The platform `llm-cost-sources` list was checked value by value, so a misspelled
  key such as `"knd":"interval"` was ignored and the source was treated as kind `request`, and the unpriced-usage alert then judged a session source
  wrongly. A source may now carry only `serviceName`, `scopeName` and `kind`; the message names the unknown key and the allowed ones. The standalone
  `childKrateo.agents.budgetAlert.costSources` already closes its items in `values.schema.json` (`additionalProperties: false`), so it is unchanged.
  Tests: `llm_budget_cost_sources_unknown_key`, `llm_budget_cost_sources_known_keys`.
- **LLM client key rotation, per tenant, declarative.** A platform admin steps the host-namespace annotation `krateo.io/llm-key-rotation` through `overlap`, `switch`, `done` (docs/llm-key-rotation.md). `overlap` adds a Password generator and ExternalSecret (External Secrets, `refreshInterval: "0"`) that make the next key in the tenant's host namespace, and a SECOND accepted-hash Secret (`<cluster>-llm-client-key-b`) with the same tenant, owner and plan metadata; `switch` puts the new key in the host Secret the child is synced from, with no config change; `done` stops rendering the old hash. A hash is never replaced in place; a skipped or reversed phase, a missing or changed next key and a hash that does not match the host key all fail the render, and no render ever generates a key. Nothing changes for a tenant that is never rotated.

- CI: the generator pin for the live CRD check (`hack/crdgen/core-provider.version`) moves 2.13.175 -> 2.13.177, the core-provider the installer chart pins. No chart change.

- **Security fix: the tenant's raw LLM client key is no longer written into the Vcluster spec.** It used to be appended as a Secret to
  `spec.experimental.deploy.vcluster.manifests`, so it sat in clear text in the Vcluster object (and in vcluster's own last-applied copy of the manifests
  in the child). The key stays in the host Secret `<cluster>-llm-client` (now rendered whenever agents are on, also for a key supplied in a standalone CR)
  and is synced into the child with `sync.fromHost.secrets.mappings.byName` as `krateo-system/llm-client-credential`, like the registry credential.
  `model-configs` `apiKeySecret` and the voice UI's `llmClientKey` name the new Secret. **`agents.keySecretName` is deprecated and ignored** (the schema still
  accepts it): the old default `llm-gateway-key`, or whatever a CR chose, is deleted by vcluster when it leaves the init manifests, so a synced Secret of
  that name would race the delete. Upgrading rolls each agents-on child's control plane once (the config changes); the key itself is unchanged, so a
  key that was exposed must still be rotated. Agents off renders as before. Tests: `llm_client_key_not_in_spec`, `llm_client_key_standalone`, `llm_client_key_agents_off`.

- **Fix: the vcluster config no longer carries runtime data, so a change of LLM credit state no longer restarts every tenant child's control
  plane.** The child's `tenant-trial` ConfigMap, seeded in the vcluster init manifests that `vClusterConfigHash` covers, used to carry
  `creditState`, `creditAllowanceUsd`, `creditWindowEnd`, `creditReason` and `creditSuspendedUntil` read from `krateo-system/llm-credit-state`
  (`selfservice-krateo.creditView`, removed). Each change of that state (a suspension, a window rolling over, the reaper rewriting the
  ConfigMap) therefore restarted the child's control plane for a display value. `tenant-trial` now holds only `expiresAt` and `plan`. **Needs a
  portal-side change:** the child portal's `tenant-trial` RESTAction (krateo-platformops/portal `helm/dashboard-page/templates/restaction.tenant-trial.yaml`,
  read by `list.dashboard-trial` and by the frontend's Agentiko rail, `api.TENANT_CREDIT`) must read the credit state from showback `/v1/credit`
  instead of the `credit*` keys, until then a suspended tenant's "credit used up" row is not shown (the gateway still enforces the suspension: the
  key's `suspended` metadata is a parent Secret and is unchanged).
- **Fix: a render can no longer replace an existing LLM client key.** When `<cluster>-llm-client` is not found, an upgrade now fails closed if
  the gateway's hash Secret `<cluster>-llm-client-key` exists (a key was issued before: a lookup miss used to mint a fresh `randAlphaNum` key into
  the config, a roll, that the next render replaced with the old one, A, B, A), and on an upgrade it fails if the composition's own namespace
  cannot be read (lookups are not answering). With neither, agents are being enabled for the first time (an install, or an upgrade of a
  composition that never had agents) and the key is generated once: that is the one legitimate change of the vcluster config.
- New CI check `hack/vcluster-config-determinism.sh`: renders the Vcluster spec with different `llm-credit-state` and other runtime objects and requires
  byte-identical output, with planted controls (a random value, the old credit view) that must differ and a detection arm (a spec field) that must change.
- Child installer 0.3.832 -> 0.3.834 (the parent installer tag, which children follow). The tag moves the portal line 1.8.302 -> 1.8.303 (19 charts; dashboard-page 1.8.303
  reads the child's `krateo-system/tenant-credit` ConfigMap for the credit row). model-configs 0.1.6, otel-collector-daemonset 0.1.52 and authn 0.69.0 are unchanged. The pin is part of each
  child's vcluster config (the installer helm chart version), so each existing child's control plane restarts once with this release. Nothing this chart writes is removed or retyped.

- Child installer 0.3.822 -> 0.3.832 (the parent installer tag, which children follow; it has rolled on the demo parent). The tag moves model-configs 0.1.5 -> 0.1.6
  (`flashLow.reasoningEffort: ""` in its defaults), otel-collector-daemonset 0.1.49 -> 0.1.52, authn 0.67.0 -> 0.69.0 and the frontend line to 1.8.215. The pin is part of each
  child's vcluster config (the installer helm chart version), so each existing child's control plane restarts once with this release. Nothing this chart writes is removed or retyped.

- The per-tenant Alerts `llm-budget-<tenant>` and `llm-unpriced-<tenant>` carry `spec.severity` (alert-provider 0.2.94 or later): `Medium` and `Low`. An incident they open copies it. Rendered by the chart, no new value and no schema change (tenants author the CR and do not pick it).

- **Credit state reaches the child as data, not through the vcluster config.** New in `trial-reaper` (`creditSync.enabled`, default on, with `credits.enabled`; needs
  Kyverno): the GeneratingPolicy `trial-reaper-credit-sync` keeps ConfigMap `tenant-credit` in every tenant host namespace (`krateo.io/tenant=true` or the `tenant-` prefix),
  holding only that tenant's own entry of `llm-credit-state` (keys `metered`, `state`, `reason`, `allowanceUsd`, `windowEnd`, `suspendedUntil`, all strings, all always present;
  an absent entry renders `metered: "false"`, `state: "active"`). New in `selfservice-krateo`: a STATIC `sync.fromHost.configMaps` mapping `/tenant-credit` -> `krateo-system/tenant-credit`,
  so the child has the object and the vcluster config never depends on the credit state. The mapping adds a key to every child's vcluster config once, so each existing child's control plane
  restarts once with this release. The `renders as before` snapshots carry the new key. The child's `tenant-trial` `credit*` keys are untouched here; their removal (and the portal reading `tenant-credit`)
  is separate. Tests: kyverno CLI suites, helm-unittest, and the kind job `trial-reaper-credit-sync`. The kind job of `trial-reaper-credits` runs with `creditSync.enabled=false` (it has no Kyverno).
  See docs/trial-lifecycle.md.

- `childKrateo.coreProvider.cdcPool.pages` is now REQUIRED in the `child-platform-profile` values (and so in the `ChildPlatformProfile`
  CRD, which carries `required: [pages]` on the pool map). The parent installer's pins always put about 17 page CompositionDefinitions
  in the `pages` pool; without a sizing override the pool falls back to core-provider's default (660Mi/1Gi, sized for 10 idle members),
  which is silently undersized. The shipped default already carries `pages`, so only a profile that deleted it is now refused. The map
  shape and the pool-name rule are unchanged. `hack/crdgen-live.sh` proves on a real API server that a profile whose `cdcPool` lacks
  `pages` is refused and one with `pages` is admitted.

- **Blueprint onboarding accepts non-OCI Helm-repository charts pinned by their `.tgz` digest**, alongside OCI charts (product decision).
  A chart pin is one of two shapes told by the scheme of `chart.url`: `oci://host/path/chart` pinned by `chart.digest` (the manifest
  digest, unchanged), or `https://host/path/chart` (the repository URL plus the chart's name) pinned by the new record key
  `chart.archiveDigest`, the sha256 of the `.tgz`; both render `sha256:<64 lowercase hex>` (the index's bare hex is written with
  the prefix, lowercased). `blueprint-rollout`'s record guard gains rules 27 to 29 (url shape, never `http://`; no mix of the two shapes;
  strict digest format), checked on CREATE and when the pin changes, so existing records are not refused for unrelated updates; a
  new `chart.archiveDigest` is a new submission (rules 8 to 10) and `validated.digest`/`approved.digest`/`tested-digest` carry the pin
  digest of either shape. `blueprint-sandbox` stamps the pin digest of either shape and refuses a record that carries both keys. The
  runner (`blueprint-sandbox-runner`) fetches a repository chart anonymously: it reads `index.yaml`, requires the entry's digest to equal
  the pin, downloads the `.tgz` (relative urls resolved, 64 MiB cap, 60 s timeout, https only) and verifies its sha256 against the pin
  before anything is unpacked. Breaking-ish: the record guard now refuses a CREATE whose `chart.url` or digest is malformed
  (previously unchecked there), so a registrar writing a short digest or `oci://host` without a chart path is refused. core-provider's
  `spec.chart.archiveDigest` (core-provider#929) is the consumer; the child catalog still renders only `oci://` records. See
  docs/blueprint-rollout.md "The chart pin".

- **BREAKING (new instances)** New tenant children are etcd-only. `spec.datastore` must be `etcd` on create: a create with `sqlite`, or
  with no `datastore`, is refused. The SQLite (kine) store is measured to be chronically slow: writes to the kine table average 1.7 s,
  the control plane crashes when it loses its lease, and a SQLite child uses about 1.7 CPU cores more than the same child on etcd.
  Instances that already exist are unchanged: one that carries `datastore: sqlite`, or none because it predates the field, still
  validates and can be updated (the CRD drops the `enum` and expresses the create rule in CEL with `oldSelf`, so a stored `sqlite` is
  never invalid on update), and keeps rendering byte for byte as before; the store of an existing instance still cannot be changed,
  added or removed. The portal create form (built from `values.schema.json`) no longer offers sqlite and fills in `etcd`; the default
  is in the schema only, as a CRD default would give a store to older instances. `hack/crdgen-live.sh` proves, on a real API server,
  that create with sqlite is refused, create with etcd is accepted, an update of an existing sqlite instance is accepted, and
  etcd to sqlite is refused. See docs/configuration.md.


- Child installer 0.3.806 -> 0.3.822 (the parent installer tag, which children follow). The children's core-provider moves 2.13.172 ->
  2.13.173, which fixes core-provider#900 (the cdc's CPU grows with process uptime; the pages pool measured 1.1 cores after about 39 h on
  demo children), and, from installer 0.3.808, `access-requests-page` is emitted only with `features.identityLifecycle`, which children
  do not run, so their pages pool stops failing every ~15 s on `namespaces "krateo-access-requests" not found`. No key this chart writes is
  removed or retyped in the installer's schema. It ships with child gating, so each child restarts once.
- **Intended removal (product owner's decision).** On children, installer 0.3.822 no longer emits `access-requests-page` (pin 1.8.302,
  `requiresFeatures: [identityLifecycle]`). The installer then prunes its CompositionDefinition, core-provider uninstalls the
  AccessRequestsPage instance, and the CRD is deleted. This is safe by derivation, not by measurement: this chart's child feature list
  (`chart/templates/vcluster.yaml`) never sets `identityLifecycle`, so it takes the installer default `false`; the page's RBAC never applied in
  children (`namespaces "krateo-access-requests" not found`), so no data and no PVC are lost. Nothing was read from a child; the staged
  rollout is the measurement, and a child whose AccessRequestsPage instance had RBAC applied would contradict it. Nothing is added to the
  installer's `files/allowed-component-removals.yaml`, which does not govern pinned components.
- The child CDC pool sizing generalises from `pages` alone to any pool name. In the `child-platform-profile` values,
  `childKrateo.coreProvider.cdcPool` is a map keyed by pool name, each entry `{workers, requests.memory, limits.memory}` (the
  field names `pages` already used; `pages` keeps its values), and `selfservice-krateo` renders `core-provider.cdc.pool.overrides.<name>`
  for every entry, sorted by name. With only `pages` set the child installer values are byte-identical to before (checked by render diff
  in the default, agents-on and overridden-pages shapes). The pool name is a DNS label of at most 54 characters and all three values
  are required per pool (before, a partial `pages` fell back to the chart's defaults; the shipped profile and the CRD both carry all three).
  A CRD cannot carry `propertyNames`, so the values schema keeps it for helm and the generated profile CRD drops it and carries the same
  check as a CEL rule on the map (with `maxProperties: 16`); the per-pool object stays a closed `additionalProperties` schema, which the
  CRD keeps (it prunes an unknown field, as before). Pool membership is still the child installer's pins. See docs/configuration.md.

- **BREAKING (behaviour for child admins)** Step-up gated actions are ON in every tenant child platform: `childKrateo.gatedActions.enabled`
  defaults to `true` in the `child-platform-profile` values (the product owner's decision). A child admin now needs step-up (MFA) to perform
  the 13 gated actions that enforce (the two admission-object entries stay `[Audit, Warn]`); ServiceAccounts are unaffected. Turning it off
  now reaches existing children: instead of rendering nothing, the child installer's componentValues carries `gatedActions: {enabled: false}`,
  because the installer applies componentValues as an RFC-7386 merge patch and an omitted key would leave a child that once got `true` enforcing.
  The child installer renders no policy for `enabled: false`, so its ValidatingAdmissionPolicies are removed. The generated profile CRD and
  `chart/ci` follow; five "renders as before" snapshots record the new default (additive gatedActions node only). See
  docs/child-platform-profile.md.

- **BREAKING (profile values)** Child step-up gating now enforces like the parent platform. In the `child-platform-profile` values the
  global `childKrateo.gatedActions.validationActions` is `[Deny]` and each entry of `actions` may carry its own `validationActions`
  (the shape of the installer chart's gated-actions template). By default 13 of the 15 entries inherit `[Deny]` (they were `[Audit, Warn]`),
  and `admission.vap.write` and `admission.vapbindings.write` stay `[Audit, Warn]` on purpose: the apiserver never evaluates admission
  policies against ValidatingAdmissionPolicy and ValidatingAdmissionPolicyBinding objects, so those two cannot enforce at any mode; RBAC on who
  may write them is the control. The value `entryValidationActions` is removed (a profile that sets it is refused by the closed schema; delete
  it). With gating on, children now deny the 13 gated writes without the step-up group instead of logging them. Off by default, and then
  nothing renders. The generated profile CRD, `chart/ci` and the render checks follow; tests pin 13 inheriting entries, the two at
  `[Audit, Warn]`, the global `[Deny]`, with planted controls. See docs/child-platform-profile.md.

- New, OFF by default: the platform delivers a short-lived GitHub token into each child's `github-provider-kog-config`. A new platform
  chart `git-provider-token` (installed once on the parent; every identifier is a value with no default and the render names a missing
  one) pulls a GitHub App's private key from Google Secret Manager with External Secrets Operator, mints a one-hour installation token
  every 50 minutes (permissions `administration: write`, `metadata: read`) and serves **only the token** through a ClusterSecretStore usable
  only from namespaces labelled `krateo.io/tenant=true`, whose ServiceAccount can `get` that one Secret and nothing else (not the key). Two
  new `selfservice-platform` keys, `git-provider-token-store` and `git-provider-token-secret` (set together), make selfservice-krateo
  render the ExternalSecret `<cluster>-git-provider` (`refreshInterval: 50m`) in the tenant's host namespace and add a
  `sync.fromHost.secrets.mappings.byName` entry to `<childKrateo.namespace>/git-provider-credentials`, beside the registry-pull one. With
  the keys unset the render is byte-identical. A ClusterGenerator was rejected: ESO reads the generator's private key from the referencing
  ExternalSecret's namespace and a ClusterGenerator has no namespace restriction, so it would have copied the App's key into every
  tenant namespace. Add `git-provider-token` to the platform installer's pins, with the values in its README. See docs/configuration.md.

- `tenant-onboarding`: the per-tenant Role now grants `get` and `list` on `auditrecords` in `audit.krateo.io`, in the tenant's own namespace
  only (default `role.rules`; the Kyverno background controller is granted the same rule, as for every Role rule). The platform's audit
  views include a namespace's rows only if the caller may list `auditrecords.audit.krateo.io` there, so without it a tenant's "Recent
  changes" card is empty. Read-only, no `watch`. Existing tenants' Roles are rewritten in place on their next sign-in or background scan.
  See docs/tenant-onboarding.md.

- Fix: `child-platform-profile-crd` (0.2.136) shipped no `values.schema.json`, so core-provider's crdgen (which builds the composition CRD from
  the chart's root schema) could not register it as a CompositionDefinition and the platform installer refused it. The chart now ships the
  closed no-values schema (declaring only `global`, which Helm and core-provider inject). `hack/check-package-contents.sh` now requires the
  standard furniture set (`Chart.yaml`, `values.yaml`, `values.schema.json`) in every published chart's package and lists every missing file;
  `hack/schema-global-check.sh` also refuses a root `required` key that root `properties` does not declare (it wedges the umbrella render).
  Both have planted controls (`--self-test`, run in CI): a chart without `values.schema.json`, a closed root without `global`, an undeclared
  root `required`. The four `contract-fixture-*` charts, also published, gain an open `values.schema.json`.

- Security (BREAKING for any install that relied on the wildcard): `tenant-onboarding` no longer lets a tenant write every composition kind.
  The per-tenant Role granted `create, get, list, watch, delete, update, patch` on `composition.krateo.io` `*`, so a tenant could create any
  composition kind an admin registers, including blueprints whose resources land outside its namespace and escape the tenant quota
  and isolation. Now `role.rules` grants only `get, list, watch` on `composition.krateo.io` `*`, and a second rule grants `create, update,
  patch, delete` on exactly the resources in the new value `tenantRole.compositionResources` (default `[selfservicekrateoes]`, the only
  kind tenants create on the parent). The list is validated (non-empty, unique, DNS-1123 plurals, no `*`), the Kyverno background
  controller is granted the same rule, and a `role.rules` entry that writes `composition.krateo.io` on `*` fails the render. A kind a
  tenant must launch is added to the list, after confirming its resources stay inside the tenant's namespace and limits. Existing tenants'
  Roles are rewritten in place on their next sign-in or background scan. An installer pin that overrides `role.rules` with the old
  wildcard now fails the render: drop that rule and list the kinds. See docs/tenant-onboarding.md and docs/configuration.md.


- New, OFF by default: the voice UI in every child. A new `ChildPlatformProfile` node `childKrateo.voiceUi`
  (`enabled`, `chartVersion`, `provider`, `routePath`, `maxSessionSeconds`, optional `voice`; no defaults for the last three) makes the child installer install the
  private `krateo-voice-ui` chart, pulled with the agent fleet's registry credential and served under the portal host at `/voice/` by a host-side route on the tenant edge (alias Service and HTTPRoute in `ingress.yaml`, as for the other components; the chart's own route and NetworkPolicy are off, the host's tenant-isolation policy applies). The relay URL is derived
  from the `llm-gateway-url` platform key and `routePath`; the client key Secret, the child's authn, the tenant edge Gateway and the portal host are the ones the chart already computes. It needs agents
  on, the tenant edge and the registry credential, and `enabled: true` without a required setting fails the render naming it. The composition gains no input. The child installer must declare the
  component and its values before the feature is turned on. The tenant edge's names and the child's authn moved into shared helpers; the render is unchanged. See docs/child-platform-profile.md.
- Fix: `child-platform-profile-crd` (0.2.135) shipped no `values.yaml`, and the platform installer's gate fails closed on a chart
  without one. The chart now ships a comment-only `values.yaml` (it has no values and no `values.schema.json`).
  `hack/check-package-contents.sh` now refuses any published chart (every `*/Chart.yaml`) whose package lacks `values.yaml`.

- Fix (unreleased cost sources `kind: interval`): the unpriced alert no longer applies the `gen_ai.usage.input_tokens > 0` clause
  to interval sources, which carry no tokens and so never counted. An interval source now counts the first record of each
  session with `cost_status = 'unpriced'` and `seq = '0'`, excluding the relay's `event.name = 'relay.heartbeat'` rows. The
  request part is unchanged; the budget alert is unchanged (heartbeats carry no `cost_status = 'priced'`).
- BREAKING (installer pins): `child-platform-profile` no longer ships its CRD. The installer deploys charts through chart-inspector,
  which refuses a chart that references a kind the cluster does not serve yet (HTTP 422 UnservedKind), so a chart carrying a CRD
  and its CR could never render. New chart `child-platform-profile-crd` (the CRD `childplatformprofiles.selfservice.krateo.io`
  only, published at the same version) follows the ecosystem's sibling `-crd` convention; `child-platform-profile` keeps the CR
  `default`, rendered from its values, and renders no CustomResourceDefinition (asserted in `helm unittest`, `hack/check-default-render.sh`
  and `hack/crdgen-live.sh`). Add `child-platform-profile-crd` to the installer pins at the same version and deploy it before
  `child-platform-profile`, which goes before any SelfserviceKrateo. `hack/gen-child-platform-profile-crd.py` and `hack/gen-chart-ci.sh`
  read and write the new chart; the CRD unit tests moved with it. See docs/child-platform-profile.md.

- The LLM budget and unpriced alerts select a list of cost sources, each `{serviceName, scopeName}`, so a new cost emitter is
  configuration, not a chart change. Platform: new `selfservice-platform` key `llm-cost-sources` (a JSON list); standalone: new
  value `childKrateo.agents.budgetAlert.costSources`. An emitter must write `cost_usd` / `cost_status` with the broker's
  semantics. DEPRECATED: the key `llm-gateway-service-names` and the value `budgetAlert.gatewayServiceNames`; each name maps to
  `{name, agentgateway.access}` and renders the same filter as before. Setting the old and the new in the same scope fails the
  render. The default is unchanged (`[{krateo-gateway, agentgateway.access}]`). The `gatewayServiceNames` value no longer
  defaults to `[krateo-gateway]` (the template default is the same), so that "set" can be told from "unset"; a duplicated name
  in the deprecated list is now refused. A source may carry `kind`: `request` (the default) or `interval` (one row per
  interval of a session); in the unpriced alert only the first record (`seq` = 0) of each interval session counts, so a
  session is counted once, and request-only configs render as before.
- The `llm-credit-state` ConfigMap written by trial-reaper is now a documented, tested public interface
  (docs/llm-credit-state-contract.md): name, namespace and key format, every field with its type, the complete `state` list
  (`active`, `suspended`), the consumer rule (only `active` serves; anything else, including an unknown value, is suspended),
  `owner` as the join key to the client key, the evaluation cadence, when a tenant's key is removed, in-place single-object writes, the legitimate empty map, and the reader RBAC.
  Compatibility promise: fields and states are only added; renaming or removing one is a BREAKING change with a CHANGELOG
  entry. `trial-reaper/tests/test_credit.py` (`StateContract`) fails when the written JSON and the page disagree. No behaviour change.
- BREAKING (installer values): platform features no longer belong to the blueprint. New platform chart `child-platform-profile`
  ships the cluster-scoped CRD `selfservice.krateo.io/v1alpha1` `ChildPlatformProfile` and the profile `default`, rendered from its
  values. `selfservice-krateo` reads it with `lookup` and fails to render without it; the platform-wide keys (`vcluster`,
  `nameOverride`, `logShipper`, `etcdSnapshots`, and under `childKrateo` `releaseName`, `namespace`, `installer`, `openstack`,
  `authBasic`, `operators`, `exposure`, `nodes`, `coreProvider`, `snowplow`, `blueprintRollout`, `platformStatus`,
  `telemetryGateway`, `gatedActions`, `agents.registryPull.{repo,username}`, `agents.kagentSettle.image`, `serviceDesk.platform`,
  `ssoFederation.{chart,identityChart,keystoneImage}`) and the 26 `!has` platform-owned CEL rules are gone from its values and
  schema. The composition CRD and the portal form carry tenant inputs only. The rendered child is unchanged
  (proved byte for byte in #130). See docs/child-platform-profile.md.
- **BREAKING** blueprint-rollout no longer has the image index feature: the `imageIndex` value (`prefix`, `tenantPrefix`,
  `writers`, `platformName`, `platformAnchor`, `platformAnchorRbac`), the `krateo-blueprint-image-index` policy, the anchor
  Role and RoleBinding, and the reservation of the platform index name by the record guard are removed. Nothing writes or
  reads the image indexes any more. A release whose values still carry `imageIndex` is refused by the closed schema: remove
  `imageIndex` from the values before upgrading. The chart now renders with its defaults, so it ships no `ci/` values.
  Existing `blueprint-images-*` ConfigMaps in the record namespace are left in place (no longer guarded) and can be deleted.
- Pull requests now run the same image gate the release runs (the shared `chart-images.yaml`, pinned by SHA), plus a
  planted control (on child-parent-sso, whose required values have no default) that proves it fails a chart that needs
  values and ships no ci file.
- 0.2.131 is listed in `retracted-versions.yaml`.
