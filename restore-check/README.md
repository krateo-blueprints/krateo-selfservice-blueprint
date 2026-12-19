# restore-check

A backup that was never restored is a hope. This chart restores the platform's backups into a throwaway copy every week, checks the
data, records how long it took (RTO) and how old the newest restored transaction was (RPO) as log lines the platform alerts on, and
deletes the copy. Live data is never written. It is a platform singleton, off by default (the default render is empty).

This version tests one backup set: the Keycloak PostgreSQL database, backed up by CloudNativePG (1.30) through plugin-barman-cloud
(0.16). Other sets are added as one function in `files/restore-check.sh` plus their templates and values.

## What a run does (set `keycloak`)

1. Takes no action if a copy from another run is still in the scratch namespace (`restore-check-skipped reason=other_run_in_progress`).
2. In the scratch namespace, creates an **ObjectStore copy** that points at the same `destinationPath` and reads it with the
   **read-only** credential, then a one-instance **Cluster** with `bootstrap.recovery` from `externalClusters` through the plugin
   (`serverName` from `sets.keycloak.serverName`). The Cluster has no `plugins` and no `backup` stanza, so it can never archive into the
   live `serverName` path; the script refuses to create one that has either.
3. Waits for the Cluster to be Ready, up to `readyTimeoutSeconds`. The wait is the **RTO** (the time from creating the Cluster).
4. Reads the **RPO** from the restored data: the `last completed transaction was at log time` line PostgreSQL writes when WAL replay
   ends. CloudNativePG replays the WAL in the recovery Job's pod and deletes that pod once the copy is up, so the script reads the line
   from the Job's pod while the copy comes up. `pg_last_xact_replay_timestamp()` is tried first on the promoted copy, but the kind test
   found it **NULL** there (the instance pod runs a fresh postgres after the Job), so the log line is the working source
   (`rpo_source=log` in the `restore-check-info` line). With neither the run fails (`reason=rpo_unknown`, with diagnostics). RPO is
   `now - that timestamp`. It is an upper bound: a database with no write for hours reports that age.
5. Runs the read-only `counts` (a single SELECT each) in the copy through `psql` in its own container, and fails a run in which a count
   is below its `min`. With `live.enabled` it runs the same counts on the live database and fails unless the copy has no more rows than
   live and lags it by at most `toleranceRows`.
6. Prints the result lines, then deletes the Cluster, waits until its pods and disks are gone, and deletes the ObjectStore copy.

Lines (stdout of the job; the platform's log shipping carries them):

| line | meaning |
|---|---|
| `restore-check-ok set=<set> rto_seconds=<n> rpo_seconds=<n> run=<id>` | the copy recovered and its checks passed |
| `restore-check-rpo-exceeded set=<set> rpo_seconds=<n> target_seconds=<n> run=<id>` | printed after the ok line when the RPO is over the target; the job then fails |
| `restore-check-failed set=<set> reason=<code> run=<id> [detail="..."]` | codes: `timeout`, `rpo_unknown`, `count_failed`, `count_below_min`, `live_unreachable`, `live_mismatch`, `create_failed`, `no_primary`, `refused_template`, `bad_template` |
| `restore-check-info`, `restore-check-counts`, `restore-check-cleanup` | for people: RPO source and replay time, the counts, the outcome of the cleanup |

## Alerts

Per enabled set, in `alerts.namespace` (`alerts.observability.krateo.io`, read by the alert provider; they need the platform's log
shipping, like the etcd snapshot Alert):

- `restore-check-<set>-missing`: no `restore-check-ok set=<set>` line for `alertAfterDays` daily windows (default 8, for a weekly run).
- `restore-check-<set>-rpo`: a `restore-check-rpo-exceeded set=<set>` line.

Set `alerts.enabled: false` on a cluster that has no alert provider.

## Credentials

The scratch copy reads the bucket with **one read-only credential**. The chart never references a writer credential and holds no value.
With `s3Reader.externalSecret.enabled`, the chart renders an ExternalSecret in the scratch namespace that builds the Secret
`s3Reader.secretName` from two remote keys in the store you name (`store.kind`, `store.name`, `remoteKeys`). Without it, create that
Secret in the scratch namespace yourself, with the two keys named by `accessKeyIdKey` and `secretAccessKeyKey`.

The Secret is read by the plugin's sidecar in the copy's pod, never by the job: the job's ServiceAccount has no right on Secrets. For the
optional live comparison, the connection Secret (keys `host`, `port`, `dbname`, `user`, `password`, the names of a CloudNativePG
application Secret) lives in the release namespace and reaches the job as environment through the kubelet. Use a role that can only
SELECT. The copy's pod connects to the live database, so a NetworkPolicy must allow that traffic; the password goes to `psql` on stdin,
never in an argument.

## Guarantees

- One run at a time: `concurrencyPolicy: Forbid`, plus the check above.
- **Nothing outside the scratch namespace is written.** The chart renders no ClusterRole. Its two Roles (the job's and the sweeper's) are in
  the scratch namespace; the job creates and deletes only `clusters.postgresql.cnpg.io` and `objectstores.barmancloud.cnpg.io` there. The
  script has one `kubectl` call site, which pins the namespace. The kind test proves it with impersonated access reviews.
- Cleanup always runs (on success, failure, SIGTERM). A stuck finalizer is never removed by the job: it prints
  `restore-check-cleanup ... result=failed`, and the sweeper retries.
- The sweeper (hourly) deletes the ObjectStores and Clusters in the scratch namespace that carry the label `restore-check.krateo.io/run`,
  whose name starts `rc-` and that are older than `ttlHours` (6): a killed pod or a lost node leaves nothing for long.

## Values and refusals

See `values.yaml`. The render is refused, naming the value, when: the chart is on and no set is; a set lacks its `serverName`,
`objectStore.destinationPath`, `database` or `postgres.imageName` (pinned by tag and digest); the ExternalSecret is on without a store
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
