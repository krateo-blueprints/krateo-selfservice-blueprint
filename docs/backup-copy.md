---
type: Runbook
title: Write-once backup copy
description: The backup-copy chart keeps a destination bucket that refuses overwrite and delete a faithful, restorable copy of a source bucket, for a barman-cloud backup set, any prefix of write-once objects, or every version of an Object Lock bucket.
tags: [backup, s3, barman, cloudnativepg, write-once, object-lock, disaster-recovery]
timestamp: 2026-12-19T00:00:00Z
---

# Write-once backup copy

A backup tool writes to a bucket nobody retains. A second bucket, in another account or provider, has a retention policy that refuses
every overwrite and every delete. The `backup-copy` chart keeps the second a faithful, restorable copy of the first.

One entry of `jobs` is one CronJob, one NetworkPolicy and two Alerts. Each job has a `layout`:

| layout | copies |
|---|---|
| `barman` | a barman-cloud server directory (what the CloudNativePG barman-cloud plugin writes): every object under `wals/` (the `.history` files included, `.partial` files never), and a `base/<id>/` directory only when that backup's `backup.info` at the source says `status=DONE`, with `backup.info` copied last |
| `plain` | every object under the source prefix. For objects that are written once: session recordings, sealed audit exports |
| `locked-versions` | every **version** of every object under the source prefix, for a versioned bucket with S3 Object Lock (see below), with a manifest per run and a `restore` subcommand |

## Layout `locked-versions`: every version of an Object Lock bucket

For a source bucket that is versioned and has S3 Object Lock (for example session recordings kept in COMPLIANCE mode), the copy must hold
every version, not only the newest, and must be able to rebuild the locked bucket. Layout `locked-versions` does that; it is off unless a job
names it, and it follows the same rules as the other layouts (never overwrite, never delete, SHA-256 verified on read-back from the destination,
the destination never listed).

- **One destination object per version.** The source is listed with `ListObjectVersions`. Version `<id>` of the source key `<prefix>/<path>` is
  written once to `<destination prefix>/objects/<path>/<id>` (the id is path-escaped, so it is always the last path segment and the pair
  key and version is recovered from the destination key unambiguously; two versions of one key can never collide). A version is found again
  by a HEAD of that key, so a re-run skips what is there without listing the destination. An unversioned object has the version id `null`.
  Delete markers carry no content and are not copied: a restore makes every copied version present.
- **Verified like every object.** The version is read once to compute its SHA-256, read again as the upload body, written with the user metadata
  `krateo-copy-sha256`, `krateo-copy-src-version`, `krateo-copy-src-etag`, `krateo-copy-manifest`, `krateo-copy-lock-mode` and
  `krateo-copy-retain-until`, and read back from the destination and hashed again (reason `verify`). An object that exists with other content or size
  is a `mismatch` and is left alone.
- **A manifest per run.** A run that copied something (or found versions in no manifest, see below) writes one object,
  `<destination prefix>/_manifests/<run start, UTC, 20261220T101500Z>-<run id>.json`, under the same write-once rules (its key must be free, it is
  written once, read back and hashed). It is the record a restore reads:

  ```json
  {
    "format": "krateo.backup.manifest/v1",
    "job": "recordings", "run_id": "backup-copy-recordings-29412345", "started": "2026-12-20T10:15:00Z",
    "versions": [
      {"key": "2026/12/s1.rec", "source_version_id": "7d1f...", "copy_key": "objects/2026/12/s1.rec/7d1f...",
       "sha256": "9f86...", "size": 1048576, "last_modified": "2026-12-20T09:58:12Z",
       "lock_mode": "COMPLIANCE", "retain_until": "2027-12-20T09:58:12Z", "legal_hold": "OFF", "status": "copied"}
    ]
  }
  ```

  `key` is relative to the source prefix and `copy_key` to the destination prefix; `lock_mode` and `retain_until` are the source version's Object Lock
  retention (both empty for a version without one), read per version with `GetObjectRetention`, never from the bucket default. `legal_hold` is the version's legal-hold status (`ON`, `OFF`, or empty when none is set); it is recorded only, a restore does not re-apply it. `status` is `copied` (written by this run) or `present`: at the destination already but in no
  manifest. That second case is a run that died between its last write and its manifest: each version carries the key of the manifest meant to
  list it in its metadata, the next run HEADs that manifest, and a version whose manifest is missing goes into this run's manifest, so a restore
  never misses a version. The only extra HEADs of a run are one per distinct manifest named.
- **The source credential** needs `s3:GetObject`, `s3:GetObjectVersion`, `s3:GetObjectRetention`, `s3:GetObjectLegalHold`, `s3:ListBucket` and `s3:ListBucketVersions`.
  The destination credential is the same as for every layout (`s3:PutObject`, `s3:GetObject`); the destination bucket's own retention is what
  makes the copy immutable (the copier sets no lock itself).

### `backup-copier restore`

Rebuilds a locked bucket from a `locked-versions` copy. It is a subcommand of the same image, not a CronJob: run it as a Job when a restore
is needed (the kind test shows one). Variables: `SRC_ENDPOINT`, `SRC_BUCKET`, `SRC_PREFIX` (the copy's destination prefix), `SRC_REGION`,
`SRC_PATH_STYLE`, `SRC_ACCESS_KEY_ID`, `SRC_SECRET_ACCESS_KEY` name the copy and **a credential that can list and read it** (the copier's own
destination credential cannot list; restoring needs the manifests listed); `DST_*` (and `DST_PREFIX`, prepended to every restored key) name the
**fresh** target and a credential that can write with Object Lock headers (`s3:PutObject`, `s3:PutObjectRetention`), read versions and list it.

1. The target must be Object Lock enabled (versioned) and **empty**, versions and delete markers included; otherwise the run is refused (reason
   `refused`) before anything is read or written.
2. Every manifest under `<prefix>/_manifests/` is read and checked before the first write (format, a `copy_key` that is the key of that
   version, a SHA-256, a lock mode of COMPLIANCE or GOVERNANCE with a retain-until date). A manifest that is unreadable, of another format, or
   that disagrees with another about the same version stops the run with reason `manifest`. A version listed by several manifests is restored once.
3. For each key, versions are written oldest first (source last-modified), so the newest ends up the latest version. Each copy object is hashed
   and compared with the manifest's SHA-256 before it is written (reason `verify` if it differs, nothing written for it), written with
   `x-amz-object-lock-mode` and `x-amz-object-lock-retain-until-date` set to the original mode and date, then read back by the new version
   id and hashed again. A version without a lock is written without lock headers. A version whose retain-until date has already passed
   (S3 refuses a past date) is written without a lock and counted in `lock_expired`: its retention was over at the source too.

Version ids of the new bucket are new ones; the manifest is the map from source ids. The result line is
`{"event":"krateo.backup.restore","result":"ok","reason":"none","manifests":2,"restored":6,"lock_expired":0,"bytes":1234}`; the exit code is 0 for
ok, 1 for failed, 2 for a configuration error. A restore that failed midway cannot be resumed into the same bucket (it is no longer empty): use
another fresh bucket.

## What a run guarantees

1. **Never overwrite, never delete.** The copier's destination type has no list and no delete operation, and a write is only attempted
   after a per-object check said the key is free.
2. **Skip what is already there.** An object that exists at the destination with the same size and the same SHA-256 is counted as skipped.
3. **Fail on a different object.** An object that exists with other content (or another size) fails the run, reason `mismatch`. It is left
   exactly as it is; the other objects are still copied.
4. **Verify what it writes.** After each write the object is read back from the destination and its SHA-256 compared with the source's
   (reason `verify`).
5. **Never list the destination.** The destination credential cannot list the bucket (listing is bucket-level and its IAM is
   prefix-conditional), so existence is a HEAD per object, never a listing. Only the source is listed.
6. **Barman: `backup.info` means complete.** For each DONE backup the order is: its data files; then every object under `wals/`; then
   its `backup.info`, and only if all of those are at the destination and verified. A `STARTED` or `FAILED` backup, or one with no
   `backup.info`, is never copied. The backups are inspected before `wals/` is listed, so the WAL a backup needed at the time it was seen DONE
   is in the listing.

Re-running is always safe: a run that was cut short continues where it stopped, and a run on an unchanged source writes nothing.

## The result line

One JSON line on stdout per run, the keys in this order (the Alerts match the start of the line); free text goes to stderr.

```json
{"event":"krateo.backup.copy","job":"db-main","result":"ok","reason":"none","copied":12,"skipped":340,"bytes":41943040,"newest":"2026-12-19T10:31:07Z","run_id":"backup-copy-db-main-29412345"}
```

`result` is `ok` or `failed`; `reason` is `none`, or the first failure of the run: `source` (a listing or a read at the source failed or
the source changed under the copier), `destination` (a HEAD or a write at the destination failed, or a 403 where `forbiddenIsAbsent`
is off), `mismatch` (an object exists with other content), `verify` (what was read back differs; for `locked-versions` this includes the manifest). `newest` is the last-modified time of
the newest source object that was copied or already present; for layout `barman` it counts WAL segments only (not `.history`, `.backup`, base-backup files), so its age is the copy's recovery point and a restore test can compare it with what a recovery reached. `run_id` is the Job's
name. The exit code is 0 for ok, 1 for failed, 2 for a configuration error (no line: nothing ran).

The keys are copied byte for byte: `<source prefix>/<path>` becomes `<destination prefix>/<path>`, so a barman server directory
`<prefix>/<serverName>/{base,wals}/` keeps its layout and a recovery needs only another `destinationPath`.

A destination that already holds objects (WAL written straight there before the copier existed, with no base backup, say) is handled by the
same rules: a segment with the same size and content is skipped, one with other content is a `mismatch` and is left alone, new ones are copied.
While any WAL object is in doubt no `backup.info` is written, so the destination never claims a backup is complete that it cannot replay.

**Cadence is the recovery point.** The default schedule is hourly (`defaults.schedule`); the copy is at best as recent as its last
successful run, and that run's `newest` says how recent.

## Checksums, and why this is not rclone

The first choice was rclone (`--immutable --checksum`, with `--no-traverse` so the destination is not listed). Its documentation
(the S3 backend, "Hashes" and "Multipart uploads") shows why it cannot be the copier here:

- For an S3 object the hash rclone compares is the `ETag` as an MD5. That holds only for a single-part upload. A barman-cloud base backup
  is a multipart upload, its `ETag` is the MD5 of the part MD5s with the part count, and rclone's multipart hash lives in
  `X-Amz-Meta-Md5chksum`, a metadata key that **rclone itself** writes when it uploads. An object written by barman has none. With no hash
  on the source side `--checksum` compares size only, so two objects of the same size and different content are called equal.
  That is the one case a write-once copy must catch.
- The same holds for the Google Cloud Storage S3-compatible (XML) API: the `ETag` of an object that was not uploaded in a single request
  (a multipart upload, or a composed object) is not an MD5 of its content, so it cannot be compared with another store's.
- The barman ordering (a backup's `backup.info` last, only after its files are verified, only for DONE backups) and the
  one-line result are not something rclone can express, so a wrapper script would have to drive rclone several times and parse its logs.

So the copier is a small Go program (`backup-copier/`, the image `ghcr.io/krateo-blueprints/backup-copier`), using the S3 API through
minio-go, which also speaks to AWS, to the compatible stores and to GCS's XML API. The checksum is a **SHA-256 computed over the bytes**,
never an `ETag`:

- On a write, the source object is read once to compute its SHA-256, then read again as the upload body (a change between the two
  reads is reported), written with two user metadata keys (`krateo-copy-sha256` and `krateo-copy-src-etag`), then read back from
  the destination and hashed again. A multipart upload is therefore verified by its content, not by a part-dependent `ETag`.
- On a later run, an object whose destination metadata carries the source's current `ETag` is skipped without reading either side (it is
  the very object the copier wrote). Otherwise the source is hashed and compared with the destination's `krateo-copy-sha256`. An
  object with no such metadata (written by something else) is hashed by reading it from the destination. The metadata is a shortcut, never
  the authority: an object without it is compared by content.

## `backup-copier inventory`: what is in a copy (read-only)

`backup-copier inventory` (layout `barman`) is the read-only subcommand the restore-check chart runs as an init container, with the
read-only restore credential, before it restores from the copy. It builds only the **source** side (the `store.Source` interface: list
and read), so it has no way to write, delete or even stat; `internal/inventory` is guarded by a Go test and a CI step that fail if it
ever imports the copier, names `Destination` or calls a write. It reads the `SRC_*` variables (and `LAYOUT=barman`, `SRC_PREFIX` = the
server directory) and prints one line, also written to `INVENTORY_OUT` when set (a read-only root filesystem shares it through an
emptyDir). Exit code 0 when an inventory was made (its line says ok or failed), 2 for a configuration error.

```json
{"event":"krateo.backup.inventory","layout":"barman","result":"ok","reason":"none","backup_id":"20261218T020000","end_xlog":"0/30110B8","begin_time":"2026-12-18T02:00:10Z","end_time":"2026-12-18T02:00:30Z","oldest_begin_time":"2026-12-01T00:00:00Z","newest_wal":"000000010000000000000005","timeline":1,"backups":2,"wals":3}
```

The newest DONE backup is the newest id whose `backup.info` exists and says `status=DONE` (the copier writes `backup.info` last, so one
that exists is complete). `result` is `failed` with `reason` `source` (a list or read failed), `empty` (no DONE backup or no WAL) or
`parse` (a `backup.info` or its `end_xlog`/times cannot be read: never skipped silently).

## Credentials, network and permissions

- **Credentials** are Secret references (`credentialsSecretRef`: the Secret name and the two keys, default `ACCESS_KEY_ID` and
  `ACCESS_SECRET_KEY`). They reach the pod as `secretKeyRef` environment variables; the chart never renders a value, and the schema refuses an
  inline key.
- **Declaring the Secret with External Secrets Operator.** Where the credential lives in a secret store, set `externalSecret` next to
  `credentialsSecretRef` on the endpoint and the chart declares the Secret itself:

  ```yaml
  credentialsSecretRef: {name: copier-destination}          # the Secret the copier reads, and the ExternalSecret's target
  externalSecret:
    enabled: true
    storeRef: {kind: ClusterSecretStore, name: <store>}      # kind defaults to ClusterSecretStore
    accessKeyIdRemoteKey: <remote key of the access key id>
    secretAccessKeyRemoteKey: <remote key of the secret access key>
    refreshInterval: 1h                                      # the default
  ```

  It renders an `external-secrets.io/v1` ExternalSecret named and targeting `credentialsSecretRef.name`, whose two entries are written under
  `credentialsSecretRef.accessKeyIdKey` and `secretAccessKeyKey` (default `ACCESS_KEY_ID` and `ACCESS_SECRET_KEY`). The chart still renders no
  value and the pod still reads the Secret through `secretKeyRef`. When enabled, the store name and both remote keys are required. Several
  endpoints that name the same Secret with the same definition get one ExternalSecret; the same Secret with another store, remote key, key
  name or interval is refused at render time. Off by default: with it off the Secret is yours to create.
- **The destination credential** needs `s3:PutObject` and `s3:GetObject` (HEAD) on the destination prefix, and nothing else. The source
  credential needs `s3:GetObject` and `s3:ListBucket`.
- **A 403 where a key is missing.** AWS S3 and several compatible stores answer 403, not 404, to a HEAD of a key that does not exist
  when the caller cannot list the bucket. By default a 403 is a `destination` failure (a copier that read "forbidden" as "absent" would
  write where it must not). Set `destination.forbiddenIsAbsent: true` for such a store: a 403 is then "absent" and every write carries
  `If-None-Match: *`, so the store itself refuses to replace an object that exists after all. Google Cloud Storage answers 404 and
  needs neither.
- **The pod** runs as a non-root user, with a read-only root filesystem, no capabilities, no privilege escalation and the runtime default
  seccomp profile. It uses a dedicated ServiceAccount that no Role or ClusterRole is bound to, and its token is not mounted.
- **The NetworkPolicy** (one per job) allows no ingress and egress to cluster DNS and to the two endpoints on their ports (443, 80, or
  the port in the endpoint, or `egress.port`). The peers of each endpoint (`egress.cidrs` and/or `egress.to`) have no default and the
  chart refuses to render without them: an in-cluster store is a `namespaceSelector`/`podSelector`, a public one is the CIDRs its name
  resolves to. This is the repository's pattern (see `blueprint-sandbox`); plain NetworkPolicy has no FQDN rule.
- **One run at a time** per job (`concurrencyPolicy: Forbid`).

## Alerts

Per job, in `alerts.namespace`, both reading the result line (they need the platform's log shipping):

- `backup-copy-<job>-missing`: no `"result":"ok"` line of the job in `alerts.missingAfterHours` (default 2) consecutive hourly windows.
- `backup-copy-<job>-failed`: at least one `"result":"failed"` line of the job in an hourly window.

They are modelled on the restore-check chart's. They are validated in the kind test against the real Alert CRD, the alert provider's
`helm/alert-provider-crds/templates/crd.alert.yaml` at tag `0.2.99` (commit `1b1ffb9c1986e0170a50a5ed321cca6564ace86b`, in
`krateo-platformops/alert-provider`), vendored unmodified in `backup-copy/hack/crds/`: the API server admits them with its schema and CEL
rules, and an Alert with an invalid `thresholdType` is refused. Set `alerts.enabled: false` on a cluster without the alert provider.

## Use

```yaml
jobs:
  - name: db-main
    schedule: "*/30 * * * *"
    layout: barman
    source:
      endpoint: http://object-store.storage.svc:9000
      bucket: <source bucket>
      prefix: <cluster path>/<serverName>      # the directory that holds base/ and wals/
      pathStyle: true
      credentialsSecretRef: {name: copier-source}
      egress: {to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: storage}}}]}
    destination:
      endpoint: https://storage.googleapis.com
      bucket: <destination bucket>
      prefix: <cluster path>/<serverName>
      credentialsSecretRef: {name: copier-destination}
      egress: {cidrs: [<the CIDRs the endpoint resolves to>]}
```

Restoring from the copy is an ordinary CloudNativePG recovery whose `ObjectStore` names the destination bucket and a credential that can
read **and list** it (barman-cloud lists `base/` to find a backup; the copier's own destination credential cannot). That credential needs no
write permission: the kind test restores with a read-only identity and checks that the destination has the same keys and versions after the
recovery. A copy that lacks a WAL segment the recovery needs does not recover silently: the test removes one and the Cluster never becomes Ready.

## Limits

- Layout `locked-versions` copies content, not delete markers, and keeps no record of the source's current latest version beyond each version's last-modified time. A version that is deleted at the source (only possible once its retention is over) stays at the destination.
- The copier never deletes, so the destination grows until its own retention expires objects. A backup removed at the source stays at
  the destination.
- A backup whose files all copied but whose WAL could not be, is not given its `backup.info`; the next run completes it.
- An endpoint is `http(s)://host[:port]`; a private CA is not supported in this version.
- Objects are verified by reading them back, so a run reads every new object twice at the source and once at the destination.

## Tested

`backup-copy/hack/kind-e2e-locked.sh` (same workflow) proves layout `locked-versions` and `restore` on two RustFS stores with Object Lock: every version copied once with its own bytes, one manifest per run, nothing written by a second run, a restore into a fresh locked bucket that re-applies COMPLIANCE and the retain-until dates, and the refusal of an unlocked and of a non-empty target.

`backup-copy/hack/kind-e2e.sh` (workflow `backup-copy-kind`), on a kind cluster the script creates and deletes; its copier credentials are
synced by the External Secrets Operator (fake provider) from the chart's own ExternalSecrets. See the script header for
the list of what it asserts; the unit tests of the copier (`backup-copier`, in-memory stores that record every call) and the render tests
(`helm unittest backup-copy`) cover the rest.
