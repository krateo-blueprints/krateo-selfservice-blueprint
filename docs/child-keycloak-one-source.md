---
type: Decision
title: One source for a child's Keycloak (the installer's keycloak feature)
description: Where a tenant child gets Keycloak and its Postgres operator today (the profile's init-helm entries and child-sso-federation), where it will get them (the child installer's keycloak feature, the same pins as the parent), and how an existing child with live data is moved; CRD ownership, CloudNativePG 1.26 to 1.30, Keycloak 26.6.3 to 26.8.3, the Postgres data, ordering, rollback, what the tenant sees, and what only a real child can prove.
tags: [keycloak, cloudnative-pg, installer, migration, child, sso-federation, crd, helm]
timestamp: 2026-12-20T00:00:00Z
---

# One source for a child's Keycloak

**Status.** Designed, with the chart change behind `childKrateo.keycloak.source` (default `profile`: every existing child renders
byte-identically). It cannot be switched on yet: it needs a `child-sso-federation` release that does not exist (see "What must exist
first"), and the render refuses `installer` until then. The handover and the upgrade of the stack were run on kind
(`hack/kind-child-keycloak-source.sh`, CI workflow `child-keycloak-source-kind`, passing); nothing in this document has run on a real child.

## The decision

A tenant child's Keycloak, and the PostgreSQL operator under it, come from the child installer's `keycloak` feature: the same pins as the
parent, one source of truth. They do not come from this chart's own init-helm entries. Reasons that are not obvious from the code:

- the child runs Keycloak 26.6.3, which carries GHSA-4gv3-mc9p-5wqc (critical); the installer pins 26.8.3 (keycloak-blueprint log, 2026-12-19);
- the profile pins `operators.keycloak` 0.1.3 by hand, and a hand-maintained version is the defect: it silently falls behind the installer's;
- the installer's `keycloak` feature also brings `keycloak-config-kog` and `krateo-keycloak-realm`, which the child needs to stay compatible with
  26.8 (Keycloak 26.8.2 makes the Admin REST API refuse tokens without the `kc-admin-api` scope; see "Keycloak").

## Current topology (a child created today)

What `chart/templates/vcluster.yaml` and the profile (`childKrateo.operators`, `childKrateo.ssoFederation`) put in a child when
`ssoFederation` is active. Everything is in the child's `krateo-system` (`childKrateo.namespace`).

| Object | Made by | Helm release (in the child) | Version today |
|---|---|---|---|
| CloudNativePG operator, its 9 CRDs (`*.postgresql.cnpg.io`, in the chart's `templates/crds/`, each with `helm.sh/resource-policy: keep`) | init-helm entry `operators.cnpg` | `cnpg` | chart 0.24.0 = operator 1.26.0, from the https repo `cloudnative-pg.github.io/charts` |
| Keycloak operator (Deployment, 3 ClusterRoles, Roles), 2 CRDs (`keycloaks`, `keycloakrealmimports`, in the chart's `crds/`) | init-helm entry `operators.keycloak` | `keycloak-operator` | chart 0.1.3 = Keycloak 26.6.3 |
| External Secrets Operator | init-helm entry `operators.eso` | `external-secrets` | 2.15.0 (the installer's own pin; unchanged by this work) |
| Keycloak CompositionDefinition `keycloak-operator-blueprint` (chart `keycloak` 0.1.3), `keycloak-config-kog` CompositionDefinition (0.4.3) | `child-sso-federation` 0.1.25 (`templates/00-compositiondefinitions.yaml`) | the federation release `sso-federation` | |
| Composition `Keycloak/keycloak` (`composition.krateo.io/v0-1-3`), which renders the `Keycloak` CR `keycloak`, the CNPG `Cluster` `keycloak-db` (1 instance, 2Gi, owner `keycloak`, no `imageName`), the Secrets `keycloak-db-app` (CNPG) and `keycloak-initial-admin` | a Job of `child-sso-federation` (`templates/10-job-preflight-image-freshness.yaml`) | `keycloak` (named after the composition) | |
| the realm `krateo`, clients, users, the MFA flow; the master-realm client `krateo-kog` | Jobs of `child-sso-federation` (`40`, `50`, `55`), `child-sso-identity` | | |

The Postgres data lives on the PVC `keycloak-db-1`, owned by the CNPG `Cluster`, not by any Helm release. The Keycloak server and the
database are reached in the child at `keycloak-service:8080` and `keycloak-db-rw`; the tenant edge routes `keycloak.<instance>.<domain>` to
the first.

## Target topology

The child installer is given `features.keycloak: true`. Its `keycloak` feature (installer 0.3.902, `chart/files/component-pins.yaml`)
installs `cloudnative-pg` 0.29.1 (operator 1.30.1, OCI `ghcr.io/cloudnative-pg/charts`, `kubeVersion >= 1.29`), `keycloak-operator` 0.11.0
(Keycloak 26.8.3, four CRDs rendered from `templates/`, `keep`), `keycloak` 0.11.0, `keycloak-config-kog` 0.26.0 and `krateo-keycloak-realm`
0.19.0; `external-secrets` is already there. `plugin-barman-cloud` is gated on `features.cnpgBackups` and stays off.

**What `childKrateo.keycloak.source: installer` makes this chart do** (`chart/templates/vcluster.yaml`, tests in
`chart/tests/child_keycloak_source_test.yaml`):

| | |
|---|---|
| Sets in the child installer's values | `features.keycloak: true`, and `keycloak` in `valuesOwnedFeatures` (the installer refuses a non-default feature that is not listed, and an unlisted one would apply to a new child and never to an existing one) |
| Sets in `componentValues.keycloak` | exactly what the federation puts on its Keycloak CR, so the composition's move changes the server image and nothing else: `keycloak.hostname https://keycloak.<instance>.<domain>`, `http.httpEnabled true`, `http.tlsSecretName ""`, `ingress.enabled false`, `proxyHeaders xforwarded`, `additionalOptions [hostname-strict=false]`, `db.cloudnativepg.{clusterName, instances 1, owner keycloak, storage.size}`; `clusterName` and `storage.size` come from `childKrateo.keycloak.installerSource` (defaults `keycloak-db`, `2Gi`: the live values; the keycloak chart's own default is 1Gi and a volume cannot shrink) |
| Stops rendering | the `cnpg` and `keycloak-operator` init-helm entries (ESO stays) |
| Seeds | the one-shot handover Job `keycloak-handover-handover-<hash>` (init manifests, so before any init-helm entry), its ServiceAccount, RBAC, and the dump volume `keycloak-handover-dump` |
| Passes to `child-sso-federation` | `keycloak: {source: installer}` |
| Refuses | `source: installer` while `installerSource.federationMinVersion` is empty, or `ssoFederation.chart.version` is below it. A child without SSO federation has no Keycloak and the setting is ignored |
| Does not set | `bootstrapAdmin` (the installer's schema does not declare it; see open question 4) |

The settings are platform-wide (the profile), like every other `childKrateo` key: flipping `source` flips every child at its next
composition update. There is no per-child canary. Open question 8.

### What must exist first

`child-sso-federation` 0.1.25 registers its own `keycloak` CompositionDefinition (chart 0.1.3) and `keycloak-config-kog` (0.4.3), creates the
Keycloak composition, and runs the realm and `krateo-kog` Jobs against it. The installer's feature registers the same kinds
(`Keycloak`, `KeycloakConfigKog`) at 0.11.0 and 0.26.0, and a realm of its own. Two owners of one kind and one object name cannot both stand.
So a federation release must exist that, given `keycloak.source: installer`, creates none of: the `keycloak` and `keycloak-config-kog`
CompositionDefinitions, the `Keycloak` and `KeycloakConfigKog` compositions, and waits for the installer's CRDs and Keycloak instead; and its
realm step must target what `krateo-keycloak-realm` leaves (or be replaced by it). That is a change in the federation repository, not here.
Its release number goes into `installerSource.federationMinVersion` in the same change that raises `ssoFederation.chart.version`.

## Migrating an existing child with live data

### What moves, and how

Nothing in the database, the volume, the `Cluster`, the `Keycloak` CR or the Composition is deleted or recreated. The ownership of the objects
around them moves.

| Object | Owner before | Owner after | How |
|---|---|---|---|
| 9 CloudNativePG CRDs | Helm release `cnpg` (annotations `meta.helm.sh/release-name=cnpg`) | release `cloudnative-pg` | handover Job patches `meta.helm.sh/release-name`, `meta.helm.sh/release-namespace` and the label `app.kubernetes.io/managed-by=Helm` |
| 2 Keycloak CRDs (`keycloaks`, `keycloakrealmimports`) | nobody: Helm installs `crds/` once and records nothing on the object | release `keycloak-operator` | same patch (the label is missing too) |
| 2 new Keycloak CRDs (`keycloakoidcclients`, `keycloaksamlclients`), 2 new CNPG CRDs (`databaseroles`, `failoverquorums`) | do not exist | the new releases | created by them |
| CNPG operator Deployment, RBAC, webhooks, ConfigMaps (names start `cnpg-`) | release `cnpg` | nobody; the new release makes its own (names start `cloudnative-pg-`: the chart's `fullname` is `<release>-cloudnative-pg` unless the release name contains the chart name) | `helm uninstall cnpg` by the Job. The CRDs stay (`keep`) |
| Keycloak operator Deployment, RBAC | release `keycloak-operator` | the new release of the same name | `helm uninstall keycloak-operator` by the Job (the CRDs are not in that release, so they stay); the installer's release is then a first install, not an upgrade of a release record another tool made |
| Composition `Keycloak/keycloak`, the `Keycloak` CR, the `Cluster` `keycloak-db`, the PVC, `keycloak-db-app`, `keycloak-initial-admin` | the Composition's Helm release `keycloak`, and CNPG/the operator for the generated ones | the same release `keycloak` | **in place**: the installer applies the same Composition name at `v0-11-0` and the Composition controller upgrades the same Helm release from chart 0.1.3 to 0.11.0. The `Cluster` is in both manifests, so Helm patches it (it gains `helm.sh/resource-policy: keep`, a spec of the same values) and never replaces it. Open questions 1 and 2 |
| the `krateo-kog` client, the realm, the users | the database | the database | untouched |

**Why in place and not restored from backup.** The `Cluster` is named the same (`keycloak-db`) and its fields are the same, so the same Helm
release can own it in both charts; restoring would need a second `Cluster`, a switch of the Keycloak CR's `db.host`, and a new volume, all to
reach the state an in-place upgrade already is. A restore is the **rollback**, not the path (below). The handover still takes a logical dump
first, because the one change that cannot be undone, the Keycloak schema migration, happens to this database.

**CRD ownership: the exact mechanism.** Helm does not adopt a CRD it did not create. An install or upgrade whose manifest holds a CRD that
already exists fails before applying anything: `exists and cannot be imported into the current release: invalid ownership metadata`. Helm checks
the annotation `meta.helm.sh/release-name` and `meta.helm.sh/release-namespace` and the label `app.kubernetes.io/managed-by=Helm` of every
existing object the new manifest names. Two facts make the move necessary:

1. Keycloak operator 0.1.3 keeps its CRDs in `crds/`, which Helm installs once and never records. 0.11.0 renders them from `templates/`
   (since 0.3.0, so `helm upgrade` can deliver CRD changes). The keycloak-blueprint repository measured it: "0.2.4 -> templates/ directly fails with
   `invalid ownership metadata`" (its `docs/log.md`, 2026-11-11 and 2026-11-12). Its remedy then was a hook Job in 0.2.6 that stamped the
   annotations, and it noted that a hook cannot help a direct upgrade because Helm checks ownership before hooks run; 0.3.0 removed it.
   A child never ran 0.2.6, so it needs the stamp done by something else: the handover Job.
2. The CloudNativePG CRDs are Helm-owned, but by release `cnpg`; the installer's release is `cloudnative-pg`.

Re-stamping is a patch of metadata, not of a spec: no CRD schema changes and no custom resource is touched. The new releases then own and
update the CRDs. It is also the **barrier**: until the patch, the installer's new releases cannot install, whatever their timing relative to the
Job (the e2e proves this as step B). So the Job is not racing the installer; it is what lets the installer proceed.

### CloudNativePG 1.26 to 1.30

Sources: CloudNativePG release notes for 1.27, 1.28, 1.29 and 1.30 (cloudnative-pg.io/docs/<minor>/release_notes/), and the chart at
`cloudnative-pg/charts` tags `cloudnative-pg-v0.24.0` and `-v0.29.1`.

- **Instance manager rollout.** An operator upgrade moves the instance manager inside every instance pod. With the default (rolling update),
  a one-instance Cluster restarts its only pod: the database is unavailable for the restart. The 1.28 notes mention "the in-place upgrade following an
  operator upgrade" as another path. Measured on kind (one instance, operator 1.26 to 1.30.1): the database pod was replaced (new uid) after the new
  operator started, and not by the handover itself (its uid was unchanged through the handover). For how long on a child is a measurement still
  to take (open question 5). Keycloak cannot use the database while it restarts and reconnects.
- **Default PostgreSQL image.** 1.28.0: "Updated the default PostgreSQL version to 18.1-system-trixie". The child's `Cluster` sets no `imageName`, and on
  kind the Cluster created by operator 1.26 runs `postgresql:17.5`. The 1.31 notes say existing clusters keep their image; this was not shown for
  1.26 to 1.28, and a changed image on an existing data directory would be a major upgrade. So the Job pins `spec.imageName` to the live
  `status.image` before the old operator goes. Helm's three-way merge leaves a field neither manifest sets alone: after the new `keycloak` chart's
  upgrade and operator 1.30.1, the Cluster still ran `17.5` (e2e step F). Whether it would have without the pin was not measured.
- **Deprecated or removed.** Native (in-tree) Barman Cloud is deprecated and removal moved to 1.31 (not used: the keycloak chart's backups use the
  plugin and are off here); `monitoring.enablePodMonitor` deprecated in 1.27.1; `status.latestGeneratedNode` deprecated in 1.30; 1.30 makes the cluster
  reference immutable on `Database`, `Pooler`, `Publication`, `Subscription` and `ScheduledBackup`. None appears in the `Cluster` the keycloak chart renders
  (`instances`, `storage`, `bootstrap.initdb`, optionally `backup`/`plugins`).
- **Liveness.** 1.27.0 changes the liveness probe: an isolated primary is shut down within `livenessProbeTimeout` (default 30 s). Not relevant to a
  one-instance cluster.
- **Kubernetes floor.** chart 0.29.1 has `kubeVersion: ">=1.29.0-0"`; a child runs 1.36 (`child-substrate-upgrade.md`), and 1.30 lists Kubernetes 1.36, 1.35
  and 1.34 as supported. The e2e's kind node is newer (1.37), which CloudNativePG 1.30 does not list; the same node image is used by the repository's
  other kind proofs, and a failure there that is about 1.37 is a harness finding, not a finding about children.
- **Repository switch.** `operators.cnpg.repo` is `https://cloudnative-pg.github.io/charts`; the installer's pin is the OCI chart
  `oci://ghcr.io/cloudnative-pg/charts/cloudnative-pg` (no longer the https index). A child needs egress to ghcr.io, which it already needs for the installer.
- **Release name and object names.** Different release names (`cnpg` vs `cloudnative-pg`) mean different Deployment, ClusterRole and webhook names.
  Two operators must not run at once, so the Job uninstalls the old release before it re-stamps; the databases keep running without an operator in the
  interval (the e2e reads the three rows then).

### Keycloak 26.6.3 to 26.8.3

Sources: Keycloak Upgrading Guide, "Migrating to 26.7.0" through "Migrating to 26.8.3"; "Preparing for an upgrade"; the Operator's "Avoiding
downtime with rolling updates" and installation guides.

- **Database schema.** The server migrates the schema on first start. "The database schema will no longer be compatible with the old server after the
  upgrade. Because Keycloak does not support rolling back the database changes, if you need to roll back to the previous version, first restore the
  old installation, and then restore the database from the backup copy." That is the point of no return, and the only step in this plan that cannot be
  undone by changing ownership back. 26.8.0 rebuilds offline-session indexes (`OFFLINE_USER_SESSION`, a new `LAST_SESSION_REFRESH_COARSE` column) and skips
  them above 300,000 rows (it then creates them in the background on PostgreSQL); a child's table is small.
- **Downtime.** An image change is a recreate update by default (`RecreateOnImageChange`): the StatefulSet is scaled down before the new pod starts. With one
  instance that is the whole outage: the new pod, the migration, readiness. Measured only on a real child.
- **Behaviour changes that touch what a child uses.**
  - 26.8.2, Admin REST API audience check: tokens for the Admin API need the `kc-admin-api` scope; the built-in `admin-cli` and `security-admin-console`
    get it on upgrade, but "your own clients and service accounts ... will be rejected with a 401". The child has one: the master-realm client
    `krateo-kog` that `keycloak-config-kog` uses (created by the federation's bootstrap Job). This is the strongest reason the installer's newer
    `keycloak-config-kog` and realm must come with the feature rather than the 0.4.3 the federation registers.
  - 26.8.2, protocol mapper writes need realm management permission; 26.8.0, identity provider mappers cannot grant admin roles unless
    `allowAdminRoleMapping` (false on upgrade, including existing providers); 26.7.0, identity provider aliases are immutable. The child's realm has no
    brokered provider; whether the federation changes any of these is for its release to say.
  - 26.8.0, login failures are stored in the database by default (more database connections; `login-failures:v1` restores the old behaviour);
    26.7.0, asynchronous commit on PostgreSQL for ephemeral tables (`--spi-connections-jpa--quarkus--async-commit=false` opts out). Both are server
    defaults the chart does not set.
  - 26.8.0, secrets referenced by `KeycloakOIDCClient` CRs need a label: the child has no such CRs today.
- **Operator and server move together.** "A single Operator version supports a single matching Keycloak version." Operator 0.11.0 is 26.8.3 and
  crash-loops without the two new CRDs (installer pin comment, 0.10.0), so the CRDs must exist before it starts: they are in its own chart, which is
  why the Job stamps and does not apply them.
- **The server image changes more than the version.** 0.1.3 leaves `keycloak.image` empty (the operator's `quay.io/keycloak/keycloak:26.6.3`);
  0.11.0's default is `ghcr.io/krateo-blueprints/krateo-keycloak:26.8.3-0.1.3` (theme baked in) pinned by digest. The child pulls from `ghcr.io`
  and the digest, and starts `--optimized`.

### Ordering

1. Roll the new selfservice with `source: installer` and a federation release that supports it. Each child's vcluster applies its init manifests,
   then the init-helm entries: ESO, installer, federation.
   The init manifests are part of the vcluster configuration hash, so a roll that changes them restarts the child's control plane once, as every
   change to them does.
2. **Handover Job** (first, before the installer's new releases can start):
   1. the `Cluster` must be healthy (the Job waits up to 5 minutes, then fails and retries; a child never moved while degraded);
   1b. with the platform key `postgres-image` (child-sso-federation 0.5.0 and later; docs/configuration.md): the image it names must be of the same
      major version as the running one and the same or a newer patch, read from the tags; an older patch, another major version or an unreadable
      tag stops the Job with exit 1 before anything moves (a render cannot know what a running database runs; `hack/check-handover-image.sh` tests the comparison);
   2. a logical dump (`pg_dump -Fc`) of the `keycloak` database to the volume `keycloak-handover-dump`, listed back with `pg_restore -l`, with its
      sha-256 recorded; kept after the migration;
   3. `spec.imageName` pinned to the running image;
   4. refuse unless every CloudNativePG CRD carries `helm.sh/resource-policy: keep` (uninstalling release `cnpg` would otherwise delete every `Cluster`);
   5. `helm uninstall cnpg` and `helm uninstall keycloak-operator`; assert the `Cluster` has the same uid;
   6. stamp the CRDs (the barrier); write the ConfigMap `keycloak-handover` (`result`, `clusterUid`, `dumpSha256`, `at`).
   Every step is idempotent. A fresh child (no `Cluster`, no old release) gets `result=fresh` and nothing else.
3. The installer's `keycloak` feature installs `cloudnative-pg`, `keycloak-operator`, upgrades the Composition `keycloak` to the pinned chart, and
   adds `keycloak-config-kog` and the realm. The database operator restarts the instance (unavailability), then the Keycloak operator recreates the
   Keycloak pod (outage and schema migration).

### Rollback

| Until | Possible | How |
|---|---|---|
| the Job's step 5 | trivially | remove `source: installer`; nothing was changed but the dump and the image pin (both harmless) |
| the new Keycloak server first starts (stage 3, last part) | yes | set `source: profile` and `childKrateo.keycloak.revertHandover: true`. The Job runs in revert mode: it stamps the CloudNativePG CRDs back to release `cnpg` and clears the marker, and refuses if the Keycloak StatefulSet already runs a non-26.6 image. The profile's init-helm entries then install `cnpg` 0.24.0 and `keycloak-operator` 0.1.3 again (e2e step D proves the CNPG half, including that the Cluster keeps its uid). The Keycloak composition goes back to 0.1.3 with the federation release before the change. Operators go back; the data was never touched |
| after the new server has migrated the schema | **no, by ownership** | stop the new server, restore `keycloak-handover-dump` (or a backup) into a new `Cluster`, start 26.6.3 against it, point the Keycloak CR at it. Realms, users and sessions created after the dump are lost, and so are the sessions. The dump restoring into a new database is e2e step F2; running 26.6.3 over it is not exercised (open question 6) |

The rollback is the only part of this that needs a human decision about data loss. There is therefore no automatic rollback after the migration.

### What the tenant sees, and for how long

- **Child portal sign-in** goes through the parent's Keycloak when parent SSO is on (the usual case), and is not affected.
- **Everything that signs in through the child's own Keycloak** is unavailable during the recreate of its pod and the schema migration: the step-up
  MFA gate (the child's apiserver reads `https://keycloak.<instance>.<domain>/realms/krateo` through its `AuthenticationConfiguration`; a token the
  apiserver cannot verify is refused), OpenStack/Horizon sign-in, and the config controllers of `keycloak-config-kog`.
  The duration is the pod recreate plus the migration; unmeasured on a child (open question 5).
- **The database operator restart** is a shorter unavailability of the database inside the same window.
- Sessions: Keycloak keeps persistent sessions in the database, so users signed in before stay signed in on a patch upgrade, but a 26.6 to 26.8
  minor upgrade runs "recreate" and in-flight authentication flows are lost ("currently ongoing authentication flows are only stored in the internal
  caches that are cleared when Keycloak is shut down").

### How `selfservice-status` and the child report it

- The marker ConfigMap `keycloak-handover` in the child's `krateo-system` is the Job's machine-readable result; `kubectl logs job/keycloak-handover-handover-*`
  has one line per step.
- The `selfservice-status` RESTAction (parent) reads the child's frontend, authn and snowplow pods and the portal route; it does **not** read Keycloak
  (`child-readiness.md`). The tenant's `SelfserviceKrateo` therefore stays `Ready` through the whole move: this is the "parent blind to child health"
  limit, and this change does not widen the stages. A stage for the Keycloak composition is possible later and is not in this change.
- Inside the child, the platform-status page (`child-platform-status.md`) lists every composition whose `Ready` condition is not `True`: the
  `cloudnative-pg`, `keycloak-operator`, `keycloak` and `keycloak-config-kog` compositions show there with their reason while they converge.

## Tests

- `chart/tests/child_keycloak_source_test.yaml` (11 tests): the default and `source: profile` render the five entries and no handover; `installer`
  is refused with an empty floor and below it, refused for an unknown value; at the floor the entries are ESO, installer, federation and the parent-SSO entry after them, with
  `features.keycloak`, `valuesOwnedFeatures`, the `componentValues` and the federation's `keycloak.source`; the cluster name and size pass through;
  the Job is seeded in handover mode; without SSO federation the setting is ignored; `revertHandover` seeds the revert Job.
- `hack/kind-child-keycloak-source.sh`, run by `.github/workflows/child-keycloak-source-kind.yaml` (on a throw-away kind cluster, on pull requests
  that change the handover and on demand). It runs the **old** stack with the pins a child has today, writes a realm, a client, a user with a password and
  three rows, then proves: the new pins are refused before the handover (the barrier), the Job runs and leaves the same `Cluster`, volume and
  database pod and no old release, a revert restores the profile's release, a second handover works, the new releases install, Keycloak 26.8
  starts over the same database, the master admin of the old stack still signs in, the realm is there, the user signs in with the same password and
  the same id, the user count and the rows are unchanged, and the dump restores into a new database. It passes in CI (the run on the head of the pull
  request). Two things it found: a Secret made by hand for the operator's `bootstrapAdmin` collides with the operator's own creation (409), so the old stack
  is built as the federation builds it, with the operator generating it; and the move removes that Secret (open question 4).

What kind **cannot** prove, and only a real child can:

1. that the Composition `Keycloak/keycloak` moves from chart 0.1.3 to 0.11.0 as one Helm release (here it is a plain `helm upgrade` of release `keycloak`);
2. that the child's installer, not the federation, can own that Composition: who holds its Helm ownership annotations, and what the installer does
   with an object it did not create;
3. the vcluster init-helm behaviour: that it does not uninstall a release removed from the list, that its release records are ordinary Helm secrets in
   the child's `krateo-system` (the Job's `helm uninstall` reads them), and what re-applying the init manifests does to the completed Job;
4. real storage, `volumeSnapshot`/CSI behaviour of the host, and the real duration of the instance restart and the migration on a production-sized realm;
5. the federation release itself, the realm that `krateo-keycloak-realm` leaves, and `keycloak-config-kog` 0.26.0 against a realm built by 0.4.3;
6. running Keycloak 26.6.3 back over the restored dump.

## Open questions (each needs a read of a real child, or a decision)

1. **Who owns Composition `Keycloak/keycloak` in a child, and is its Helm release named `keycloak`?** The design assumes the Composition controller names
   the release after the Composition (the federation CR is named `keycloak`) and that the installer can apply the same Composition at the new apiVersion.
   If the installer's release needs the existing object stamped for adoption, that is a Job step not written here, because the annotation to write is not
   known. Read: `helm list -n krateo-system` and `kubectl get keycloaks.composition.krateo.io keycloak -o yaml` in a child.
2. **Does the Composition controller upgrade an existing release, or fail on an existing record?** `helm upgrade --install` semantics are assumed.
3. **Does vcluster uninstall a release removed from `experimental.deploy.vcluster.helm`?** It is believed not to; the design is safe either way (the
   Job's uninstall is idempotent), but a vcluster that did uninstall `cnpg` itself would do it without the keep check.
4. **`bootstrapAdmin`: measured on kind, and a break for the federation's Jobs.** The installer's schema does not declare it, so the new chart renders its
   defaults and the Keycloak CR names the Secret `keycloak-bootstrap-admin` instead of `keycloak-initial-admin`. After the move `keycloak-initial-admin`
   (which the operator had generated, because the federation sets `secret.create: false`) **no longer exists**, and `keycloak-bootstrap-admin` does. The
   master admin is in the database and still signs in with its old password (e2e step F, with the password read before the move), but nothing in
   the child holds that password any more, and `child-sso-federation`'s Jobs read `keycloak-initial-admin`. The federation release that supports this mode
   must stop doing so; declaring `bootstrapAdmin` in the installer's schema (so the move can keep the old Secret name) is the clean fix, and is a change in
   the installer.
5. **How long** is the database unavailable (rolling restart or in-place instance manager update) and the Keycloak recreate with the 26.8 migration on a
   real child?
6. **Is 26.6.3 over a restored dump** a working rollback? The restore is proven; the server over it is not.
7. **Egress and exposure.** The installer's `keycloak` pin has `expose: true`; a child has no Gateway API, and its tenant edge routes the host. The child
   installer render with `features.keycloak` must be checked (it is covered by `hack/check-child-installer-schema.py` for keys, not for what the installer
   emits).
8. **A per-child canary.** `source` is a profile key, so every child follows the roll. A single-child trial needs either a second profile, or this key
   moving to the tenant-choosable values. Neither is in this change.
9. **ESO.** With `features.keycloak` on, the installer's `external-secrets` component is enabled by it (it is already by `serviceDesk`), and it is the same
   release the profile's `operators.eso` makes; the two must stay equal (checked by `hack/check-child-eso-pin.py`).
