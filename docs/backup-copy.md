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

- **One destination object per version.** The source is listed with `ListObjectVersions`; version `<id>` of the source key `<prefix>/<path>` is
  written once to `<destination prefix>/objects/<path>/<id>`. The id is path-escaped, so it is always the last path segment and the pair key and
  version is recovered from the destination key unambiguously; two versions of one key never collide. A re-run finds each by a HEAD of that key,
  without listing the destination. An unversioned object has the version id `null`. The source key that equals the source prefix itself (the
  empty relative key, e.g. a console "folder") is kept apart as `<destination prefix>/prefix-object/<id>`. A version whose destination key
  would be longer than 1024 bytes cannot be written: it fails the run with reason `key` (the other versions are still copied), it is never
  silently dropped. Delete markers carry no content and are not copied.
- **Order is an order key, fixed once.** Every version carries `order`, a string that sorts byte-wise in the order the versions of its key were
  created (a base 36 fraction, e.g. `i`, `r`, `v`). It is assigned when the version is first recorded in a manifest and **never changes**: a version
  that is new gets a key strictly between the keys of its neighbours in the current listing (after the newest recorded one, when it is the
  newest), so an older version expiring at the source never shifts the others, and a version copied late (an earlier run failed on it) still
  lands in its place. The source's own statement of which version is newest decides: exactly one version of a key must be flagged `IsLatest`
  and sit at an end of that key's listing, or the key fails by name with reason `order` and none of its versions is copied (the order is never
  assumed). `last_modified` (nanoseconds, informational) is not used to order.
- **A version counts as copied only when it was read back.** It is read once to compute its SHA-256, read again as the upload body, written with
  user metadata, then read back from the destination and hashed again (reason `verify`). The metadata is a hint and is **never** trusted on a
  later run: a version is skipped without being read only when a manifest that passes its integrity check lists it with the same digest. An
  object that exists but is in no valid manifest (its run died before the manifest, or its own read-back failed, or the manifest it names is cut
  short) is read on both sides, at the source and at the destination, and listed only if the two agree; if they differ the run fails with reason
  `mismatch` every time, and the object is left as it is and listed nowhere. A version recovered this way is covered by a `_covers/<copy key>`
  object that names the manifest that lists it, so it is not read again.
- **Write-once at the store, in every configuration.** The destination must say which create-only precondition its store enforces:
  `destination.conditionalWrite` (env `DST_CONDITIONAL_WRITE`) is **required** for this layout and is never guessed from the endpoint host.
  `ifNoneMatch` sends `If-None-Match: *` (S3, RustFS, MinIO). `gcsGeneration` sends `x-goog-if-generation-match: 0` (Google Cloud Storage's
  S3-compatible API, where `If-None-Match` is documented for reads only; https endpoints only), and the header is signed with the request like
  every other. Exactly one of the two is sent, on every write (objects, manifests, states, covers), whatever `forbiddenIsAbsent` says. A
  `gcsGeneration` write is **one PUT, never multipart** (the GCS XML API takes no precondition on a multipart upload): a version above 5 GiB
  is not written and the run fails with reason `size`, naming it; there is no fallback. `ifNoneMatch` keeps multipart for objects above 64 MiB
  and sends `If-None-Match: *` on the CompleteMultipartUpload request (S3 honours it there); one part is held in memory at a time, and a
  failed upload is aborted. A `412` is "already exists": nothing was changed, the run reports the key
  as refused (reason `destination`), and the next run reads the object back and compares it with the source like any object it finds
  (`mismatch` when the content differs). `hack/gcs-live-copier-proof.yaml` runs the copier itself against such a bucket (two runs: copy, then skip); `hack/gcs-conditional-proof.yaml` is a Job that proves the header against a throwaway GCS bucket (new
  object 200, same key again 412, what an unconditional overwrite does, the header among the signed headers); it is run by hand, not by CI. The
  destination bucket's own retention is still what refuses overwrite and delete once an object exists.
- **A manifest per run.** A run that copied something, or recovered or re-recorded something, writes one object,
  `<destination prefix>/_manifests/<run start, UTC, 20261220T101500Z>-<run id>.json`, under the same write-once rules (its key must be free, it
  is written once, read back and hashed). It carries an `integrity` field (the SHA-256 of the document without it), so a cut-short or altered
  manifest is recognised and trusted by nothing. It is the record a restore reads:

  ```json
  {
    "format": "krateo.backup.manifest/v1",
    "job": "recordings", "run_id": "backup-copy-recordings-29412345", "started": "2026-12-20T10:15:00Z", "source_prefix": "sessions/",
    "versions": [
      {"key": "2026/12/s1.rec", "source_version_id": "7d1f...", "copy_key": "objects/2026/12/s1.rec/7d1f...",
       "sha256": "9f86...", "size": 1048576, "last_modified": "2026-12-20T09:58:12.123456789Z", "order": "i", "is_latest": true,
       "lock_mode": "COMPLIANCE", "retain_until": "2027-12-20T09:58:12Z", "legal_hold": "OFF", "status": "copied"}
    ],
    "integrity": "sha256:..."
  }
  ```

  `key` is relative to the source prefix and `copy_key` to the destination prefix. `lock_mode` and `retain_until` are the version's own Object Lock
  retention read with `GetObjectRetention` (never the bucket default; both empty for a version without one) and `legal_hold` its legal hold
  (`ON`, `OFF` or empty). `status` is `copied` (written and verified by this run), `present` (at the destination already but in no valid manifest,
  verified by this run) or `lock-update`.
- **Locks are re-read.** On every run the lock state of each already copied version is read again at the source (`GetObjectRetention` and
  `GetObjectLegalHold`, plus one HEAD at the destination). When it differs from the last recorded state (a retention extended, a legal hold
  placed or released) the new state is written once as `_locks/<copy key>/<n>` (n counts from 2; state 1 is the manifest's) and listed in that
  run's manifest with status `lock-update`, with `lock_n` and the SHA-256 of the state's body (`lock_sha256`); the result line says
  `lock_updates`. **A state counts only when a valid manifest lists it so**: one whose run died before its manifest, or whose body no longer
  matches, is ignored (WARN) and the next number after it is used, so a damaged state never wedges a job. A restore applies the
  **longest** retain-until among the states valid manifests list (a retention is never shortened) and a legal hold when any of them says ON
  (so a released hold comes back as ON: lifting it again is a decision for whoever restores). Each version restored ON although the newest recorded
  state says OFF is counted in `legal_hold_from_union` and has a WARN, so it is never silent.
- **The manifest is written in parts.** A run writes its manifest as it goes: a part after 500 entries or one minute
  (`<run start>-<run id>.json`, then `….p000002.json`, …; part numbers are six digits wide and a run is refused a part beyond 999999, after which
  the last part simply grows), each part complete and valid on its own, and the objects written after a part name the next one. Every flush,
  checkpoint or final, runs on a fresh context with a 30-second bound, so a run that is stopped (SIGTERM, the deadline) loses at most the
  version in flight. A part that cannot be written is never dropped: its entries are kept in memory and written with the next part (and
  `_covers/` objects tell later runs which manifest lists them, since the objects name the part that failed). If the final part cannot be
  written either, the run is `failed` and its result line says `unrecorded` with the number of versions written but listed by no manifest.
- **A per-key index.** For every source key the copier keeps numbered write-once states `_index/<sha256 of the key>/<n>.json` that list EVERY
  version of the key a valid manifest has recorded, with its order key and time, including the versions the source has expired since. A late
  copy (a version that failed earlier, or a new one after every older version expired) is placed among all of them, so the order of a key
  never depends on what the source still lists. The newest state is found by name (probing 1, 2, 4, ... and bisecting; the destination is never
  listed). A state counts only when a valid manifest lists its key, number and SHA-256 (the manifest's `indexes`). One whose run died before
  its manifest (no valid manifest lists it) is ignored and the next number is used. One that a valid manifest DOES list but whose body no longer
  matches is damage: that key fails with reason `index`, naming the state, and nothing of it is copied (the history needed to place a new
  version is gone); other keys are unaffected. Runs of one job never overlap (see "One run at a time"), so an index number that is already taken
  means a writer outside this job's lease is using the destination: the key fails with reason `index`, naming it, and nothing is retried or
  merged. A restore does not read the index: it sorts by the order keys in
  the manifests.
- **A legal hold without a retention** is read like any other lock: the retention and the legal hold are two requests, each with its own
  "nothing is set" answer, and S3 answers the retention request of such a version with 404.
- **Memory.** The source is listed page by page and processed one key at a time: the copier holds the versions of ONE key (and their order
  keys), however large the bucket. A restore holds one small record per version of the copy (the manifests' entries) and the key list of the
  copy: memory grows with the number of versions, about a few hundred bytes each; the copy's objects are streamed.
- **The source credential** needs `s3:GetObject`, `s3:GetObjectVersion`, `s3:GetObjectRetention`, `s3:GetObjectLegalHold`, `s3:ListBucket` and
  `s3:ListBucketVersions`. The destination credential is the same as for every layout (`s3:PutObject`, `s3:GetObject`); the destination bucket's own
  retention is what makes the copy immutable (the copier sets no lock itself).
- **An empty source** is judged against the destination's memory of it. Before the first copy a run writes `<destination prefix>/_state/versions-seen`
  (write-once); a run whose source has no version (or only delete markers) under the prefix then fails with reason `source-empty`, every time,
  because the source was emptied or the prefix is wrong. A job that has copied nothing yet (no marker) ends `ok`, copied 0, with a WARN, since
  an empty source is legitimate before the first backup. Watch `newest` as well (the Alerts of the chart read the run line, not the age of the
  newest copied version).

### `backup-copier restore`

Rebuilds a locked bucket from a `locked-versions` copy. It is a subcommand of the same image, not a CronJob: run it as a Job when a restore is
needed (the kind test shows one). Variables: `SRC_ENDPOINT`, `SRC_BUCKET`, `SRC_PREFIX` (the copy's destination prefix), `SRC_REGION`,
`SRC_PATH_STYLE`, `SRC_ACCESS_KEY_ID`, `SRC_SECRET_ACCESS_KEY` name the copy and **a credential that can list and read it** (the copier's own
destination credential cannot list; a restore must list the manifests and the copy); `DST_*` name the **fresh** target and a credential that can
write with Object Lock headers (`s3:PutObject`, `s3:PutObjectRetention`, `s3:PutObjectLegalHold`), read versions and list it. **Keys are written
under `DST_PREFIX`** (prepended to each manifest key); the manifest keys are relative to the source prefix, so pass the source prefix (the
manifest's `source_prefix`) as `DST_PREFIX` to get the source's own keys back. The source's prefix object needs a `DST_PREFIX` to have a key.

Writes into a COMPLIANCE bucket cannot be undone, so nothing is written until everything is known:

1. **Target:** it must be Object Lock enabled and **empty**, versions and delete markers included, or the run is refused (reason `refused`),
   unless `RESTORE_RESUME=true` (see below).
2. **Pass 1, no writes.** Every manifest under `<prefix>/_manifests/` is read; one that is unreadable or fails its integrity check is not used
   (WARN, counted in `manifests_invalid`). No usable manifest at all is a failure, reason `manifest` (a wrong prefix or bucket, or a copy whose run
   never finished a manifest), never `ok`. Entries are checked (a `copy_key` that is the key of that version, a SHA-256, a lock mode of COMPLIANCE
   or GOVERNANCE with a date, a legal hold of ON or OFF, a well-formed order key) and manifests that disagree about a version stop the
   run (`manifest`). The copy is then listed (`objects/`, `prefix-object/`): **every object must be listed by a valid manifest** (an object a run wrote
   and never listed, because the copier has not run since, fails the restore with reason `uncovered` naming it; see `RESTORE_UNCOVERED`), and every listed version must have
   its object, with its size. The lock is the longest retain-until among the lock states valid manifests list, and the legal hold is ON when any says ON (the
   `_locks/` objects are only cross-checked against it: one that no valid manifest lists, or whose body is damaged, is ignored and counted in `lock_states_ignored`). Target keys are checked (at most 1024 bytes).
   Finally every copy object is read and its SHA-256 compared with its manifest's (`verify`).
3. **Pass 2, writes.** Versions of a key are written by their `order` key and by nothing else (not the version id, not the position in a
   listing; two equal keys, which only a version older than an already expired copy can have, fall back to the source's last-modified time and
   then the version id), so the newest is the latest. Each is written with `x-amz-object-lock-mode`,
   `x-amz-object-lock-retain-until-date` and the legal hold, hashed on the way, and read back by its new version id and hashed again. A version
   without a lock is written without lock headers.
4. **Expired retention (a decision, stated here on purpose).** S3 refuses a retain-until date that is past when the request lands, so a version whose date is past (or within two minutes
   of now) is written **without its lock**: the result is still `ok`, but the line says `lock_expired` with the count and the log has one WARN per
   version (key, source version id, mode and date). A restore later than the retention of the oldest versions will report them here: read that
   count before treating the restored bucket as equal to the source.

Version ids of the new bucket are new ones; the manifest is the map from source ids. The result line is
`{"event":"krateo.backup.restore","result":"ok","reason":"none","manifests":3,"manifests_invalid":0,"lock_states_ignored":0,"restored":6,"already_present":0,"lock_expired":0,"legal_hold_from_union":0,"skipped":0,"bytes":1234}`;
the exit code is 0 for ok, 1 for failed or partial, 2 for a configuration error.

- **`RESTORE_UNCOVERED=refuse|skip`** (default `refuse`). An object of the copy that no valid manifest lists (a run died between its object
  and its manifest) refuses the whole restore, by default. `skip` is the **disaster-recovery choice for when the source is gone** and the copier
  can never cover the orphan: everything that is covered is restored, every skipped key is logged (WARN) and listed in `skipped_keys`, and the
  run ends `result: "partial"` (never `ok`) with `skipped` counting them. A skipped object holds content nobody verified: read it by hand
  before relying on it.
- **`RESTORE_RESUME=true`.** A restore that failed in pass 2 (the target refused a write, a throttle) leaves a target that holds part of the
  copy. Run the same restore again with this set: the target must hold only versions of this copy, the first ones of their key in the plan's
  order, each with the content the manifest gives (read and hashed) and the lock it would be written with now (a retention that has expired
  since is accepted); anything else (a foreign object, a delete marker, other content, another lock, more versions than planned) refuses the
  run and writes nothing. Verified versions are kept (`already_present`), the rest are written. Without it a non-empty target is refused.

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
is off), `mismatch` (an object exists with other content), `verify` (what was read back differs; for `locked-versions` this includes the manifest), `key` (locked-versions only: a version whose destination key would exceed 1024 bytes), `order` (locked-versions only: the store does not say which version of a key is the newest), `size` (locked-versions only: a version above the 5 GiB a gcsGeneration write can send in one PUT), `source-empty` (locked-versions only: the source has no version although the job copied some before). `newest` is the last-modified time of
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
  seccomp profile. It uses a dedicated ServiceAccount whose token is not mounted, except in the pods of a `locked-versions` job (see "One run at a time"); no
  ClusterRole is ever rendered.
- **The NetworkPolicy** (one per job) allows no ingress and egress to cluster DNS and to the two endpoints on their ports (443, 80, or
  the port in the endpoint, or `egress.port`), and for a `locked-versions` job to the API server at `networkPolicy.apiServer` (`cidrs` and/or `to`,
  `port` 443 by default; no default address, the chart refuses to render without it unless `networkPolicy.apiServerEgress` is `port`, see below, and every CIDR of the chart, in `cidrs`, `to[].ipBlock.cidr` and `dnsCIDRs`, is parsed: a malformed one is refused, and so is any prefix length 0 in any spelling, such as `0.0.0.0/0`, `1.2.3.4/0`, `::/0` or `0::0/0`). Take the address
  and port from `kubectl get endpoints kubernetes`: where the policy sees the control plane after the Service is translated, not the
  Service's ClusterIP (GKE with Calico or Dataplane V2, most CNIs), name that address and port. `networkPolicy.apiServerEgress` chooses how the
  API server is named: `address` (default, the behaviour above; an empty `cidrs` and `to` is refused) or `port`. Where the API server address is on every
  node (a Cilium cluster) a NetworkPolicy `ipBlock` never selects it: set `apiServerEgress: port`, leave `cidrs` and `to` empty (both at once is refused) and set `apiServer.port`
  to the API server's own port (6443 there); the rule is then that one port with no destination. Port 443 in port mode is
  refused at render, because it would open every HTTPS destination. The peers of each endpoint (`egress.cidrs` and/or `egress.to`) have no default and the
  chart refuses to render without them: an in-cluster store is a `namespaceSelector`/`podSelector`, a public one is the CIDRs its name
  resolves to. This is the repository's pattern (see `blueprint-sandbox`); plain NetworkPolicy has no FQDN rule.
  A store on the public internet that publishes no address ranges has no honest CIDR list: set `egress.publicInternet: true` on that endpoint
  (`source.egress` or `destination.egress`) instead. It renders ONE rule, `0.0.0.0/0` except `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`,
  `100.64.0.0/10` and `169.254.0.0/16` (the private, carrier-grade NAT and link-local ranges, the last of which holds the cloud metadata
  service), on the endpoint's port only (the DNS rule and the API server rule are unchanged). It is IPv4 only: an IPv6 address of the store is not
  reachable through it. `egress.exceptExtra` adds IPv4 CIDRs to the exceptions (parsed like every CIDR; a prefix length 0, a malformed value
  or an IPv6 one is refused). The chart refuses `publicInternet` together with `cidrs` or `to` (it takes no other peer), with an `http://`
  endpoint (the credentials would cross the internet in clear), and `exceptExtra` without `publicInternet`; each error names the job, the side
  and the keys. A hand-written `0.0.0.0/0` (or any prefix length 0) stays refused, and its error points here. Splitting `0.0.0.0/0` into
  two halves to get round the refusal would defeat the point of the rule; `publicInternet` is the one place where "every public address" is said openly.
- **One run at a time** per job. The CronJob has `concurrencyPolicy: Forbid`; a `locked-versions` job is stricter, because a manual Job
  would not be covered by it and two runs writing one destination can lose history (a late version placed without knowing what the other
  run recorded). The run holds a `coordination.k8s.io` Lease named `backup-copy-<job>` in its own namespace (holder = run id), with the
  timings of client-go's leader election: valid 60 s, renewed every 5 s, **lost** when no renewal succeeded within 40 s (a deadline timer,
  not a check on the next tick; one failed renewal is not a loss). The deadline runs from the START of the last successful renewal attempt, not
  from when its response arrived, so a slow response cannot push it past the moment a taker may take over; a request is cut off after 10 s. The renew deadline is shorter than the lease, so a holder has always
  stopped before anyone may take over.
  - A run that finds the Lease held by a live run ends within a few seconds, `result: failed`, `reason: concurrent`, naming the holder,
    having written nothing. "Live" is judged on the taker's own clock, never by comparing the holder's `renewTime` with it (the pods'
    clocks may differ): the taker watches the Lease's `resourceVersion`; if it moves the holder is renewing, if it has not moved for a
    whole 60 s the holder is dead and the Lease is taken over with an update that carries that `resourceVersion`, so two takers cannot
    both win. A released Lease (empty holder) is taken at once.
  - A run that loses its Lease while running stops at once and ends `concurrent`. After the loss the **only** writes it makes are its
    final manifest part and that part's `_covers/` objects, on a fresh context, to record what it had already written (every object is
    write-once); it starts no new copy, lock state or index state.
  - The chart renders, per `locked-versions` job, its own ServiceAccount, Role and RoleBinding, so job A cannot touch job B's Lease:
    `get` and `update` on `leases` scoped with `resourceNames` to that job's Lease, and `create` on `leases`, which cannot be scoped (the
    API server authorises a create before the object has a name to match). Only these jobs' pods mount their token; the other layouts
    keep the shared account that is bound to nothing.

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

- Layout `locked-versions` copies content, not delete markers. A version that is deleted at the source (only possible once its retention is over) stays at the destination, and a restore brings it back. Its per-version lock re-read costs two source calls and a HEAD per version per run.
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
