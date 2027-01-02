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
3b. **A recovery that succeeds does not prove intact data.** A changed byte in a base backup restores without an error; it is noticed only when the
   page is read, and only if data checksums are on. So, on the Ready copy: (1) `SHOW data_checksums` is read and printed as `data_checksums`
   (`on` or `off`) in the result line; (2) a **complete read**, `pg_dump` of EVERY database to `/dev/null` (all rows, TOAST included; `select count(*)`
   can skip columns and TOAST), which the dump itself never leaves: it is sign-in data and reaches no log and no file; (3) `pg_amcheck --all
   --heapallindexed`, because `pg_dump` does not read indexes. A failure is `data_corrupt`, and the line and stderr name the database and the table
   (identifiers only). One time budget (`sets.keycloak.integrityTimeoutSeconds`, 1800) covers all of it; running out is `check_timeout`; a tool that
   is missing from the image is `verify_failed`. **With data checksums OFF, what is not found:** a changed byte inside row data that leaves the page
   structure intact (a different value in a text column, a changed number) reads back as a valid row, so neither `pg_dump` nor `pg_amcheck`
   notices it. Structural damage (line pointers, tuple headers, index entries that disagree with the table, TOAST pointers) is found by `pg_amcheck`.
   Whether checksums are on is decided when the source cluster is created (CloudNativePG: `spec.bootstrap.initdb.dataChecksums`; PostgreSQL 18 turns
   them on by default); the run says which case it found and does not assume.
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
   `end_time`, and the **RPO** is `now - newest`, against the per-set target `rpoTargetSeconds.<set>` (values: keycloak 93600 s; the ClickHouse sets audit and billing have NO default and must name
   it, because it belongs to the backup's schedule: the interval between two backups plus a margin, e.g. a nightly backup 93600 s = 26 h). It is measured against the backup chain,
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

- `result`: `ok` or `failed`. `reason`: `none`, `restore`, `timeout`, `verify_failed`, `live_unreachable` (the optional live comparison could not read the live database: the copy itself restored and passed its checks, this is not shown to be a broken backup and it still alerts; check `networkPolicy.keycloak.livePeers`, `livePorts`, the connection Secret and that its role can SELECT), `count_mismatch`, `rpo_exceeded`, `rpo_unknown` (reserved, no longer printed), and, for the ClickHouse sets, `download`, `chain_mismatch` and `version_unlisted` and `definition_unrecognised` (below).
- A field that is not known is **omitted**, never 0 or -1: no `rto_seconds` when the copy never became Ready, no `rpo_seconds` and no `newest` when the recovered point could not be shown, no `backup_id` when the source's Backup could not be read.
- Everything else (progress, the RPO source, the counts, diagnostics, the cleanup outcome, what the sweeper deleted) is free text on **stderr**, for people.

## What `rpoTargetSeconds` means, and what it does not measure

`rpoTargetSeconds.<set>` is a number of seconds (an integer, at least 60) per backup set: the **greatest age the newest complete backup of
that set may have**. At the end of a check the chart works out the age of that backup (`now` minus the backup's end time; for the
`keycloak` set, minus the later of the end time and the last transaction found in the restored copy) and prints it as `rpo_seconds` in the
result line. If the age is **greater than** the target, the result is `failed` with reason `rpo_exceeded`, the job fails and the set's
Alert fires; an age equal to or under it passes (a backup 25 h old passes a 26 h target, one 27 h old fails).

What it is: a **staleness limit for the backup chain**, nothing more. It belongs to the backup's schedule, which this chart cannot read: set
it to the interval between two backups plus a margin (a nightly backup: 24 h + 2 h = 93600). Too small, and a healthy chain fails every
day; too large, and a stopped backup goes unnoticed for that long. For that reason the ClickHouse sets (`audit`, `billing`) have no default
and an enabled set without a value is refused; `keycloak` defaults to 93600 for a nightly copy.

What it does **not** measure:

- **Not a promise about data loss.** `rpo_seconds` is the age of a backup, not how much data would be lost in a disaster: writes made since
  the last backup are in no backup, whatever the target says.
- **Not how long a restore takes.** That is `rto_seconds`, a separate field, with its own limit (`readyTimeoutSeconds`).
- **Not the age of the data's last write.** It is taken against the backup chain, so an idle database does not age it, and a backup of an
  unchanged database counts as fresh.
- **Not continuous archiving.** For the `keycloak` set, WAL archiving that stops while nightly backups carry on is not seen by this check.
- **Not that the data is intact.** Integrity is judged by the separate checks in a run (the complete read, the counts, the comparison with
  the backup copy); a backup can be young and still fail them, and the reverse.
- **Not continuous.** It is evaluated when a check runs: the weekly restore (`schedule`, default Sunday 03:20 UTC) and, for the ClickHouse
  sets, the daily light check (`probe`, default 04:40 UTC). A backup that stops is found at the next of those, not at once.

## The ClickHouse sets (`audit`, `billing`)

Two more sets, each off by default (`sets.audit.enabled`, `sets.billing.enabled`), for ClickHouse tables backed up with
`BACKUP ... TO S3` by the backup chart. Objects are `<store.url>/<set>/<chain>/<backup>/`, with a `metadata.json` beside each backup; a
backup without one is incomplete and is ignored. Nothing in the defaults names a provider, a bucket, an endpoint or a version.

Per set, in this order, in a **throwaway ClickHouse pod of its own** in the scratch namespace (never the platform's ClickHouse; it listens
on localhost only, has no Service, no Keeper, and its data is an `emptyDir`):

1. A first pod, started from the newest version the set lists, only lists and reads: ClickHouse itself finds the newest complete backup
   with its `s3` function over `<url>/<set>/*/*/metadata.json` (list and read only; a `.lock` object, its delete marker and its old
   versions are not matched, no version call is made). The greatest path is the newest chain's newest backup. None: `reason: download`.
2. **The version comes from the backup.** `metadata.json` has `clickhouse_version`; the check starts exactly that version, from
   `clickhouse.images` (version to `sha256:` digest, no default, required while the set is on), never another and never an image a bucket
   names. A version with no entry fails with `reason: version_unlisted` ("backup made by X, no image listed for it") and the missing-success
   alert fires; there is no fallback. Keep the entry of an old version until the last backup made by it has expired. An incremental
   restores through its base, which has its own `metadata.json`: when the two versions differ the newer one is started and the line
   carries `"mixed_versions": true` (untested territory). When the first pod's version is not the backup's, it is replaced.
3. For EVERY table, one way: the table is created first from its definition read out of the backup, then `SYSTEM STOP MERGES <db>.<table>`
   and `SYSTEM STOP TTL MERGES <db>.<table>` run for it, then the `RESTORE`. A server-wide stop before the restore would reach only tables
   that already exist, and a table created by the `RESTORE` could merge before the counts (an aggregating table came back with half its
   rows that way), so nothing changes between the restore and the counts only when the stop follows the create.
4. Then one `RESTORE TABLE ... SETTINGS create_table = 'must-exist'` per table in `tables`, in a database named as in the source, under `restoreTimeoutSeconds` (tables, never views;
   an incremental restores its whole state in ONE RESTORE). Reading the metadata has its own `readTimeoutSeconds`. These limits make an
   untrusted storage certificate fail (`reason: timeout`) instead of ClickHouse retrying for minutes.
   Every definition is read from
   the backup itself (`<backup>/metadata/<db>/<table>.sql`) and created as it is, except that a **Replicated** table (it cannot be created on
   a server without Keeper) has only its engine changed (the `Replicated` prefix and its two path arguments removed, so
   `ReplicatedMergeTree(...)` becomes `MergeTree()`); the restore into such a table adds `allow_different_table_def = 1`. No column is written in this chart. A definition that cannot be read is `reason: restore`. The engine is edited by text, so the edit must match exactly once and leave no Replicated engine behind; otherwise the run fails with `reason: definition_unrecognised` and the unedited statement is never run.
   An incremental backup stores only the files that differ from its base, so an unchanged definition is not in it. The definition is looked
   for in the newest backup first and, only when the answer is "not found" (HTTP 404 / NoSuchKey), in its base from `metadata.json`, on
   through the chain to the full backup; any other error is an error, and a definition found nowhere is `reason: restore` naming the
   backups looked at. The check walks the chain rather than parsing the backup's `.backup` index: that index is ClickHouse's own XML
   format, and the walk needs nothing but the existence of the file at its documented path. The `RESTORE` itself runs from the newest
   backup, which resolves its base on its own.
   A definition comes from the bucket, so it is never trusted as SQL with the key: each one is sent alone to the server's HTTP interface on 127.0.0.1:8123 from inside the pod (one statement
   per request, no client-side features such as reading a local file, no key replacement, the key variables removed from the call's
   environment; the pod's bash does the HTTP, nothing is installed), one containing `@@` is `definition_unrecognised`, and only the chart's own statements (the stops and the restore)
   are sent with the key. What clickhouse-client prints on failure (it includes the query) leaves the pod with both key values replaced
   by `[hidden]`.
4b. **A restore that succeeds does not prove intact data.** A flipped byte in a stored part restores without an error; only reading it fails
   (`CHECKSUM_DOESNT_MATCH`). So after the restore, `CHECK TABLE <table> SETTINGS check_query_single_value_result = 1` runs on EVERY restored table
   (it reads every part and checks it against its checksums; merges are still stopped). Anything but a result of 1, or an error, is `data_corrupt`;
   the line and stderr name the table, never the data or the server's text. One time budget (`restoreTimeoutSeconds`) covers the checks of all tables together, because a damaged table can take minutes to fail where an intact one is read in a fraction of a second; running out of it is `check_timeout`, not `data_corrupt`, and the throwaway pod's own deadline holds that budget on top of the restore's. The statement is read as one value (1 only when every part of the table passes, so one damaged part among several fails the table). **Why this check exists:** a backup job reports success even when a table is already damaged in the live database, so this weekly restore and check is the only place where the damage shows; it only helps while backups are kept longer than the distance between two checks (weekly checks against 35 days of backups). The time all checks took is logged as `check_table ... seconds=`.
5. Counts (`ch_compare`, one function), against the table's entry of `metadata.json`: the plain count must lie between the smaller and the larger of `rows_before` and
   `rows_after` (rows can fall during a backup) (equal bounds: exact); for a table with `merges_rows` the `count() FINAL` of the restore must lie between `rows_final_before`
   and `rows_final_after`. A count the backup could not take (null, or FINAL skipped above its size limit) is **not compared**: never a pass
   of that comparison and never zero, the note is logged, and the line says `"comparison": "not_compared"`. No plain count at all is
   `verify_failed`. Otherwise the line says `exact` or `range` (a table written during the backup). A mismatch is `count_mismatch`. The
   closed-day count that very large tables may later carry is not read yet.
5b. **The seal chain, when the set has one** (`sealChain.enabled`; for the audit set that holds krateo-audit-worm's two tables, both among `tables`).
   The check is that chart's OWN verifier, not a copy of it: the run reads its three scripts (`verify.sh`, `lib.sh`, `verify-chain.sql`) from the ConfigMap
   that chart made (`sealChain.scripts.namespace` / `.configMap`, default `krateo-system` / `krateo-audit-worm-scripts`) at run time, so they are always
   the version the platform runs. The run's ServiceAccount gets one Role there: `get` on that ONE ConfigMap by name. The scripts are placed in the
   throwaway pod (a `/scripts` emptyDir) and `verify.sh` runs there against the restored server. **Its JSON line is kept in a file in the pod and never
   printed**: the platform's log collectors would read it as a live "audit trail unprotected" incident. Only the verdict is logged. PASS needs all of:
   no problem seal, `checked_seals` above 0 and equal to the rows of the restored seal table, and a status of `ok`, `unprotected` (normal on restored
   data: the copying view is not part of a backup), `stale` or `unsealed`. `tampered` (a row that no longer matches its seal, or a seal that does not verify) is `chain_broken`; a restore with
   no seal at all is `verify_failed`; a ConfigMap or script that cannot be read or run is `verify_failed`. stderr names the seals and rules that failed
   (`2:segment`), and the line carries `chain_seals`. The table names inside those scripts are the audit-worm chart's values; give `sealTable` and `wormTable`
   the same names, in the database its scripts use (`default` on the platform). A backup is not one instant: list the seal table BEFORE the WORM
   table in the backup set, so a seal never covers rows the backup's WORM copy lacks.
6. Two queries: `max(newest.column)` and `min(newest.column)` of `newest.table`. An empty or epoch value is `verify_failed`; so is an oldest value later
   than the newest, or a newest value later than the end of the backup that holds it (five minutes of slack). They are printed as `newest` and `oldest`.
7. The age of the backup (`now - end_time`) against `rpoTargetSeconds.<set>` (required for an enabled ClickHouse set; the interval between its backups plus a margin: nightly = 93600): over it is `rpo_exceeded`. A backup 25 h old passes a 26 h limit, one 27 h old fails.
8. The pod is deleted, also after a failure; the sweeper removes any pod of a run older than `ttlHours`.

The result line is the same as for `keycloak` (`set` is `audit` or `billing`); `rpo_seconds` is the backup's age and `newest` the newest
record. New fields: `comparison` and, when it applies, `mixed_versions`. New reasons: `download`, `chain_mismatch` (a metadata.json read from
another directory than it names), `data_corrupt` (a restored table fails CHECK TABLE, or the restored PostgreSQL copy fails its complete read or pg_amcheck: the backup holds damaged data), `check_timeout` (all the checks together took longer than `restoreTimeoutSeconds`), `chain_broken` (the seal chain or a row hash of the restored tables does not verify), `version_unlisted`. New fields: `oldest`, `chain_seals`. Alerts: the same `missing` and `failed` pair per enabled set.

**The daily light check (`probe`).** A CronJob `restore-check-probe` (`probe.schedule`, default 04:40 UTC; `probe.enabled`, rendered only when a
ClickHouse set is on) runs `restore-check.sh probe`: with the same read-only key it only finds the newest complete backup of each set (the
same function as the weekly restore, `ch_newest_backup`), reads its `metadata.json` and checks its age against `rpoTargetSeconds`. No restore,
no counts, no version list (any listed image will do, since only the `s3` function is used). Its line is
`{"event":"krateo.backup.backup_probe",...,"result":"ok|failed"}` with the same reasons (`download`, `timeout`, `rpo_exceeded`,
`verify_failed`, `chain_mismatch`). Why: whoever holds the backup writer's key could hide every backup while the backup job still reports
success, and a week is too long to notice. Alerts per set: `restore-check-<set>-probe-failed` (a failed line) and `-probe-missing` (no ok line
for 3 days).

**Credential.** One key that can only list and read: by default the shared `s3Reader` Secret in the scratch namespace. It needs only
`s3:ListBucket` and `s3:GetBucketLocation` on the bucket and `s3:GetObject` on the set's prefix (measured: a RESTORE works with this key, a
write with it is refused); nothing more is asked for. `credentials` overrides it for one set: `existingSecret` (a Secret of the scratch
namespace) or `externalSecret` (`storeRef {name, kind}`, `accessKeyId` and `secretAccessKey` as `remoteRef {key, property}`, the Secret
`restore-check-<set>-s3`). The key reaches the pod as environment and is substituted inside it; the script never reads it. The same key and
two properties of one store entry work.

**Sizes and the namespace.** The pod requests 500m CPU and 2Gi, limits 4Gi, with a data `emptyDir` limit of 20Gi (`clickhouse.resources`,
`clickhouse.storage.sizeLimit`). The chart renders no ResourceQuota or LimitRange in the scratch namespace. It does render one NetworkPolicy for these pods
(`networkPolicy`, on by default): no ingress, egress only to DNS and to `networkPolicy.storePorts` (443) on a public address (`allowPrivate: true` for a store
inside the cluster network); the CNI must enforce it. The sets of one run go one after the other.

**The keycloak copy has its own rule** (`restore-check-keycloak`, `networkPolicy.keycloak`, on by default). The copy is as sensitive as the live
sign-in database: password hashes, the seeds of code apps and the realm's signing keys. The rule selects every pod of the scratch namespace that
carries the label `cnpg.io/cluster` (the copy's pods and the recovery job's), so it covers a copy from its first pod on, and it is rendered with
the namespace, not with a run: the script reads it (`get` on that one name) before it creates anything and fails the set (`restore`) when it is not
there. Ingress: only the database operator (namespace `networkPolicy.keycloak.operator.namespace`, pod labels `operator.podLabels`, ports
`operator.ports`: 8000 the instance manager, 5432 PostgreSQL; no name is wired in) and the copy's own pods. The job never connects to the database
port: it reads the copy through `kubectl exec`, which goes through the API server. Egress: DNS, the copy's own pods, the Kubernetes API, and the
object store (`storePorts`, public addresses only unless `allowPrivate`). The API server is named as in the platform's own chart: `networkPolicy.keycloak.apiServerEgress: port` (default) allows
`apiServerPorts` (default `[6443]`, the API server's own port; 443 is refused) to any destination and names no address; `address` allows those ports to
the `/32` addresses in `apiServerCIDRs` (required then). **Cilium does not match an address that belongs to a node** (measured on Cilium 1.20 in kind, with kube-proxy and with its replacement, where the API server is a node: blocked with `/32` addresses, with whole ranges and with `policyCIDRMatchMode=nodes`, also after an API server restart); on a managed cluster, where the API server is not a node, this has not been measured. `cilium` renders a `CiliumNetworkPolicy` with `toEntities: [kube-apiserver]` on `apiServerPorts` next to the standard rule (measured: it reaches the API server and opens nothing else, only where the API server is a node); without Cilium's CRD the render fails with a clear sentence. The port form works on both measured clusters: the pod reaches the API server by its Service address and by its node address. **Plainly, the port form also opens that port to every pod and to the internet** (the copy's pods can open it anywhere); no other port is open and not the kubelet's. Read the port, read-only: `kubectl get endpointslices -n default -l
kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].ports[0].port}'` (the addresses, for the address form only, with `{range
.items[*].endpoints[*]}{.addresses[*]}{"\n"}{end}`). The optional live comparison (`sets.keycloak.live.enabled`) runs from the copy's pod, so the live database must be named in `networkPolicy.keycloak.livePeers` (and `livePorts`, default 5432); the render refuses a live comparison without it. A store inside the cluster is reached by `networkPolicy.keycloak.storePeers`
(namespace or pod selectors), because a CNI matches pods by identity and never by `ipBlock`. Turning the rule off
(`networkPolicy.keycloak.enabled: false`) is only for a cluster where another policy isolates the scratch namespace.
With Cilium, `address` does not reach the API server (measured on kind and on one OVH managed cluster, Kubernetes 1.36). `port` reaches it and also opens that port to other pods. `cilium` reaches the API server and nothing else. List only port 6443 with `port`: adding 443 also opens 443 to the internet.
Proof: `hack/kind-live.sh` runs on Cilium with the rule ON for every restore, then keeps a stand-in copy up and shows that a foreign pod (another
namespace, and the scratch namespace) cannot reach its database port, with the positive control that the same pod connects once the rule is off,
that the operator still brings the copy up and scales it to two instances, and that the copy reaches the API server by both of its addresses and nothing else private.

Tested: `tests/clickhouse_test.yaml` (renders, refusals), `tests/script-clickhouse.sh` (the script against a fake `kubectl`: the comparison
rules, the age, the version list and the pod replacement, mixed versions, the Replicated definition, the limits, the cleanup) and
`hack/kind-clickhouse.sh` (CI: kind with MinIO, a versioned object-locked bucket with a `.lock` marker, a read-only key, a real
ReplicatedMergeTree source with its own Keeper, a ReplacingMergeTree with duplicate keys, real `BACKUP` and `RESTORE`).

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
**The Secret `s3Reader.secretName` must exist in TWO namespaces**, with the same two keys (`accessKeyIdKey`, `secretAccessKeyKey`): the
scratch namespace, where the copy's pod reads it, and the release namespace, where the job's inventory step reads it (a Secret reference is
namespaced). With `s3Reader.externalSecret.enabled`, the chart renders an ExternalSecret in each of them, from two remote keys in the store you
name (`store.kind`, `store.name`, `remoteKeys`). Without it, create the Secret in both namespaces yourself. When it is missing, the run says
so at once, in one sentence naming the Secret and the namespace (never a value): the inventory step prints `the read-only key is empty: the
Secret ... is not in the namespace ..., or it has neither of the keys ...` (or, when the Secret is there and one key is not, `... has no key K`)
and ends, and the run of a copy whose pod cannot read it fails the set with reason `restore` and either `the Secret ... is not in the scratch
namespace ...` or `the Secret ... in the scratch namespace ... has no key K that the pod reads`, instead of waiting for the timeout.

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
- With `scratchStore.enabled` the chart also makes a Role and RoleBinding `<scratchStore.name>-token` in the scratch namespace: External Secrets' controller
  (`externalSecretsController`, default `external-secrets` in `krateo-system`) gets a token for the store's own account, and for no other.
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
- `hack/kind-gone.sh` (same workflow, job `kind-gone`): the whole cluster is gone. Cluster A backs up the sign-in database (CloudNativePG)
  into a MinIO container outside both clusters and is deleted; cluster B starts empty, the store's owner issues a NEW read-only key and it is
  piped in, and B restores. Counts and a hash of every row must equal A's; the old key is shown to work, is deleted and is then refused, and the
  bucket is unchanged. The ClickHouse sets (audit, billing) are not covered yet: that waits for a tested recipe. The shared pins and helpers are in `hack/lib.sh`.

The kind test cannot validate any cloud's S3 interoperability; the first run against a real bucket is the acceptance.

## Not here (later slices)

The ClickHouse and MongoDB sets. The quarterly switch-over drill is manual.
