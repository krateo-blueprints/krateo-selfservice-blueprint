# restore-check

A backup that was never restored is a hope. This chart restores the platform's backups into a throwaway copy every week, checks the
data, records how long it took (RTO) and how old the newest restored transaction was (RPO) as log lines the platform alerts on, and
deletes the copy. Live data is never written. It is a platform singleton, off by default (the default render is empty).

This version tests one backup set: the Keycloak PostgreSQL database, backed up by CloudNativePG (1.30) through plugin-barman-cloud
(0.16). Other sets are added as one function in `files/restore-check.sh` plus their templates and values.

## What a run does (set `keycloak`)

1. Takes no action if a copy from another run is still in the scratch namespace (`restore-check-skipped reason=other_run_in_progress`).
2. In the scratch namespace, creates its OWN **recovery-only ObjectStore** that points at `destinationPath` (the protected COPY of the backup, never the live
   cluster's ObjectStore, which holds a writer credential and a retention policy) and reads it with the
   **read-only** credential (no `retentionPolicy`; `sets.keycloak.objectStore.sidecar.checksumsWhenRequired: true` sets the two boto3 checksum variables for S3-compatible stores such as Google Cloud Storage), then a one-instance **Cluster** with `bootstrap.recovery` from `externalClusters` through the plugin
   (`serverName` from `sets.keycloak.serverName`). The Cluster has no `plugins` and no `backup` stanza, so it can never archive into the
   live `serverName` path; the script refuses to create one that has either.
3. Waits for the Cluster to be Ready, up to `readyTimeoutSeconds`. The wait is the **RTO** (the time from creating the Cluster).
4. Reads what the copy holds, as evidence: the commit time of its last replayed transaction (`pg_last_xact_replay_timestamp()`, found
   **NULL** on the promoted copy in the kind test, so the `last completed transaction was at log time` line of the recovery Job's pod
   is the working source) and the LSN the recovery replayed to (`redo done at <lsn>` in the same pod log; CloudNativePG deletes that pod
   once the copy is up, so the script reads it while the copy comes up). Both go to stderr (`evidence`). The last commit time is **not**
   the RPO: an idle database has an old one.
5. Checks the copy against **the backup copy itself**, not the live cluster. Before the run, an init container runs
   `backup-copier inventory` (the read-only subcommand of the backup copier, `docs/backup-copy.md`; image `inventory.image`, by default the backup copier of the same release: the tag is the chart version, as in backup-copy) with the
   read-only restore credential. It lists `base/` and `wals/` of the backup copy and reads each `backup.info`, and writes one JSON line:
   the newest **DONE** backup (its `backup.info` exists; the copier writes that last), its `end_xlog`, `end_time` and `begin_time`, the
   oldest DONE backup's `begin_time`, and the newest WAL segment. The test then requires the copy's redo LSN to reach that backup's
   `end_xlog`, the copy's redo position to be at or after the newest WAL segment of the backup copy (compared by the copy's own
   `pg_walfile_name`, so its segment size is respected), and the recovered point to lie inside `[oldest begin_time, now]`; otherwise
   `verify_failed`. **There is no weaker fallback:** an inventory that is missing, failed or unreadable, an unreadable LSN or segment
   name, all fail the set with `verify_failed` and stderr says which, before anything is created when the inventory is the problem.
   `backup_id` is that newest DONE backup. The **recovered point** (`newest`) is the later of the last commit and that backup's
   `end_time`, and the **RPO** is `now - newest`, against the per-set target `rpoTargetSeconds.<set>` (values: audit 7200 s because
   it keeps hourly incrementals, every other set 93600 s; only keycloak runs in this version). It is measured against the backup chain,
   so a quiet database does not age it, and a copier that stops makes the newest `backup.info` age until `rpo_exceeded`. The inventory
   cannot write: it takes a `store.Source` (list and read), names no destination, and a Go test and a CI step fail if its package ever
   imports the copier, names `Destination` or calls a write, delete or stat. A private CA (`endpointCA`) is not supported by it yet.

   **What this test does not cover:** WAL archiving that stops while backups continue. Neither CNPG 1.30's Cluster status nor the
   plugin's ObjectStore status (empty for a recovery-only store, measured in kind) carries the archive's newest WAL time (the kind test dumps the fields they have). The existing signal is
   the source Cluster's `ContinuousArchiving` condition and the archiver metrics (`cnpg_pg_stat_archiver_*`, last archived time and
   failed count). A search of the krateo-platformops and krateo-blueprints organisations found no Alert or other runtime alert on
   either; the Keycloak blueprint's end-to-end test only asserts the condition once at install. So nothing alerts on it today.
   The copy runs the **source Cluster's own image** (`status.image`, a `get` of the source Cluster: the only thing read from the live cluster), never a default: a Cluster with no
   image gets the operator's current PostgreSQL major, and a physical restore needs the source's. If the image cannot be read, the run
   fails with `reason: restore` before anything is created.
   Once the copy is up, its `server_version_num` major must equal the major in the source image's tag, else the run fails with `reason: restore` and a stderr line naming the PostgreSQL major mismatch (a copy restored from a backup of an older major cannot start).
6. Runs the read-only `counts` (a single SELECT each) in the copy through `psql` in its own container, and fails a run in which a count
   is below its `min`. With `live.enabled` it runs the same counts on the live database and fails unless the copy has no more rows than
   live and lags it by at most `toleranceRows`.
7. Prints the result line, then deletes the Cluster, waits until its pods and disks are gone, and deletes the ObjectStore copy.

The result is **one JSON object per set per run on stdout**, closed-set values only, no free text:

```json
{"event":"krateo.backup.restore_check","set":"keycloak","result":"ok","reason":"none","backup_id":"20261218T020000","newest":"2026-12-18T13:20:00Z","rto_seconds":53,"rpo_seconds":3600,"run_id":"20261219t033000z-1a2b3c4d"}
```

- `result`: `ok` or `failed`. `reason`: `none`, `restore`, `timeout`, `verify_failed`, `count_mismatch`, `rpo_exceeded`, `rpo_unknown` (reserved, no longer printed; the schema also reserves `download` and `chain_mismatch` for later sets).
- A field that is not known is **omitted**, never 0 or -1: no `rto_seconds` when the copy never became Ready, no `rpo_seconds` and no `newest` when the recovered point could not be shown, no `backup_id` when the source's Backup could not be read.
- Everything else (progress, the RPO source, the counts, diagnostics, the cleanup outcome, what the sweeper deleted) is free text on **stderr**, for people.

## Alerts

Per enabled set, in `alerts.namespace` (`alerts.observability.krateo.io`, read by the alert provider; they need the platform's log
shipping, like the etcd snapshot Alert). Both match the start of the JSON line, whose key order the script fixes:

- `restore-check-<set>-missing`: no `"result":"ok"` line for the set in `alertAfterDays` consecutive daily windows (default 8, for a weekly run); `thresholdType: below`, threshold 1.
- `restore-check-<set>-failed`: at least one `"result":"failed"` line for the set in a daily window; `thresholdType: above`, threshold 1 (a count of 1 or more). An RPO over its target is one of them (`reason: rpo_exceeded`).

Set `alerts.enabled: false` on a cluster that has no alert provider. The Alerts are validated in the kind test against the real CRD, the
alert provider's `helm/alert-provider-crds/templates/crd.alert.yaml` at tag `0.2.99` (commit `1b1ffb9c`), vendored unmodified in
`hack/crds/`: both are admitted by the API server with its schema and CEL rules, and an Alert with an invalid `thresholdType` is refused.

## Credentials

The scratch copy reads the bucket with **one read-only credential**. The chart never references a writer credential and holds no value.
With `s3Reader.externalSecret.enabled`, the chart renders an ExternalSecret in the scratch namespace that builds the Secret
`s3Reader.secretName` from two remote keys in the store you name (`store.kind`, `store.name`, `remoteKeys`). Without it, create that
Secret in the scratch namespace yourself, with the two keys named by `accessKeyIdKey` and `secretAccessKeyKey`.

Some secret managers store each secret as a JSON object. Without a property the whole object is read, so a credential that is one field of such an object needs `s3Reader.externalSecret.remoteProperties.accessKeyId` / `.secretAccessKey` (a `remoteRef.property`). With External Secrets 2.14.0 and the `ovh` provider the property is a gjson path, so a `.` or other path character in a field name has a special meaning (hyphens are fine: `access-key-id`); a property that does not exist makes the sync fail; with no property the provider returns the whole object as JSON. Other providers differ: check yours. Unset, no `property` is rendered. Both may name fields of the same remote key.

The Secret is read by the plugin's sidecar in the copy's pod, never by the job: the job's ServiceAccount has no right on Secrets. For the
optional live comparison, the connection Secret (keys `host`, `port`, `dbname`, `user`, `password`, the names of a CloudNativePG
application Secret) lives in the release namespace and reaches the job as environment through the kubelet. Use a role that can only
SELECT. The copy's pod connects to the live database, so a NetworkPolicy must allow that traffic; the password goes to `psql` on stdin,
never in an argument.

## Guarantees

- One run at a time: `concurrencyPolicy: Forbid`, plus the check above.
- **Nothing outside the scratch namespace is written.** The chart renders no ClusterRole. Its two Roles (the job's and the sweeper's) are in
  the scratch namespace, plus one read-only Role (`get` on the one Cluster, for its image) in the source namespace; the job creates and deletes only `clusters.postgresql.cnpg.io` and `objectstores.barmancloud.cnpg.io` there. The
  script has two `kubectl` call sites: one pins the scratch namespace, the other can only `get` in the source namespace. The kind test proves it with impersonated access reviews.
- Cleanup always runs (on success, failure, SIGTERM). A stuck finalizer is never removed by the job: it prints
  `restore-check-cleanup ... result=failed`, and the sweeper retries.
- The sweeper (hourly) deletes the ObjectStores and Clusters in the scratch namespace that carry the label `restore-check.krateo.io/run`,
  whose name starts `rc-` and that are older than `ttlHours` (6): a killed pod or a lost node leaves nothing for long.

## Values and refusals

See `values.yaml`. The render is refused, naming the value, when: the chart is on and no set is; a set lacks its `serverName`,
`objectStore.destinationPath`, `objectStore.endpointURL` (the S3 API of the backup copy; an empty value no longer means AWS, so name the
AWS endpoint, `https://s3.amazonaws.com`, if that is where the copy is), or `database`; the ExternalSecret is on without a store
name or a remote key; the live comparison is on without its connection Secret; the scratch namespace is the release namespace or does not
start with `restore-check-`.

## Tests

- `helm unittest restore-check` for every template and refusal (`tests/*_test.yaml`).
- `tests/script.sh`: the script as rendered, against a fake `kubectl` (selection by the sweeper, the guard, every result line, the password
  kept out of every argument).
- `hack/kind-live.sh` (workflow `restore-check-kind`): CloudNativePG 1.30.1, plugin-barman-cloud v0.16.0 and an S3 stand-in, a restore with
  a key that is read-only on the bucket, a wrong-serverName control, the live comparison, the sweeper and the access reviews.

The kind test cannot validate any cloud's S3 interoperability; the first run against a real bucket is the acceptance.

## Not here (later slices)

The ClickHouse and MongoDB sets. The quarterly switch-over drill is manual.
