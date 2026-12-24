#!/usr/bin/env bash
# The ClickHouse sets of restore-check (audit, billing), live, on a disposable local kind cluster that this script creates and deletes:
# MinIO as the S3 stand-in with a versioned, object-LOCKED bucket (a default retention, a `.lock` object with a delete marker and an
# old version), a source ClickHouse that writes real BACKUP ... TO S3 backups (a full and an incremental) plus the metadata.json the
# backup chart writes, and this chart's job with a key that is READ-ONLY on the bucket.
#
#   usage: SCRATCH=<empty dir for the kubeconfig> bash hack/kind-clickhouse.sh
#
# Every kubectl and helm call names --kubeconfig and --context; the default kubeconfig is never read or written. The credentials are
# random ones this script makes for the throwaway cluster, held in memory and in cluster Secrets; none is printed.
#
# What it proves:
#   1. The passing run, both sets: result ok, the newest COMPLETE backup (the one after it has no metadata.json and is ignored), rows
#      equal to the backup's, the newest record read; the pod is gone; the bucket holds nothing the job wrote (versions counted).
#   2. The key is read-only: a write and a delete with it are refused, while list and read work (the run above used it).
#      The audit table is a real ReplicatedMergeTree on a source with its own Keeper; the check's throwaway server has none, so it
#      creates the table from the definition read out of the backup (same columns, plain engine) and restores into it. The billing
#      table is a ReplacingMergeTree with duplicate keys: its plain and FINAL counts differ and both are compared.
#   3. A planted wrong row count: count_mismatch. A metadata.json that names a ClickHouse version the set does not list:
#      version_unlisted, and no restore is attempted. A stale backup (limit 60 s): rpo_exceeded.
#   4. A store that does not answer (a blackhole address): the read hits its own limit and fails as timeout, within it.
#   4b. The daily light check (no restore): ok on the newest complete backup; with every audit metadata.json deleted by the writer
#      key it fails with download, and billing stays ok.
#   5. After every one of these runs no pod of the run is left in the scratch namespace.
set -uo pipefail
: "${SCRATCH:?an empty scratch directory for the kubeconfig}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
NAME=${NAME:-rc-ch}
KC="$SCRATCH/kubeconfig"; CTX="kind-$NAME"
k() { kubectl --kubeconfig "$KC" --context "$CTX" "$@"; }
h() { helm --kubeconfig "$KC" --kube-context "$CTX" "$@"; }

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"


cleanup() {
  rc=$?
  echo; echo "== delete the cluster $NAME =="
  kind delete cluster --name "$NAME" 2>&1 | tail -2
  if kind get clusters 2>/dev/null | grep -qx "$NAME"; then echo "FAIL  cluster $NAME still exists"; rc=1; else echo "PASS  cluster $NAME is gone"; fi
  [ "$FAILS" = 0 ] || rc=1
  echo; echo "$N checks, $FAILS failed"
  exit "$rc"
}
trap cleanup EXIT
for t in kind helm kubectl jq openssl; do command -v "$t" >/dev/null || { echo "need $t"; exit 2; }; done
S=$(mktemp -d); export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
cp -R "$HERE" "$S/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$S/chart/Chart.yaml"
rand() { openssl rand -hex 12; }
ROOT_USER=root$(rand); ROOT_PASS=$(rand); RO_USER=reader$(rand); RO_PASS=$(rand)

step "kind cluster $NAME"
kind create cluster --name "$NAME" --kubeconfig "$KC" --image "$NODE_IMAGE" --wait 180s > "$S/kind.log" 2>&1 || { tail -5 "$S/kind.log"; exit 1; }

step "MinIO with a versioned, object-locked bucket, and a read-only user"
k create namespace store >/dev/null
k -n store create secret generic minio-root --from-literal=user="$ROOT_USER" --from-literal=pass="$ROOT_PASS" >/dev/null
cat <<YAML | k apply -f - >/dev/null
apiVersion: apps/v1
kind: Deployment
metadata: {name: minio, namespace: store}
spec:
  replicas: 1
  selector: {matchLabels: {app: minio}}
  template:
    metadata: {labels: {app: minio}}
    spec:
      containers:
        - name: minio
          image: $MINIO_IMAGE
          args: ["server", "/data", "--address", ":9000"]
          env:
            - {name: MINIO_ROOT_USER, valueFrom: {secretKeyRef: {name: minio-root, key: user}}}
            - {name: MINIO_ROOT_PASSWORD, valueFrom: {secretKeyRef: {name: minio-root, key: pass}}}
          ports: [{containerPort: 9000}]
          volumeMounts: [{name: data, mountPath: /data}]
      volumes: [{name: data, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: minio, namespace: store}
spec: {selector: {app: minio}, ports: [{port: 9000, targetPort: 9000}]}
YAML
k -n store rollout status deploy/minio --timeout=300s >/dev/null || { k -n store describe pods | tail -30; fail "MinIO did not start"; exit 1; }
mcn=0
MINIO_HP=minio.store":9000"   # written so, because the Docker Hub reference check reads host:port as an image
# Every mc call that is not fed through stdin runs as a plain pod and is read from the LOG of the finished pod: kubectl run --rm -i can lose or
# cut output, and a decision (a refusal, a version id, a listing) must never rest on that. The exit status is the pod's phase (Succeeded or
# Failed); a pod that does not finish is a failure of the call, never a result, and the call is tried again twice.
mc_phase() { k -n store get pod "$1" -o jsonpath='{.status.phase}' 2>/dev/null; }
mc_done() { case "$(mc_phase "$1")" in Succeeded|Failed) return 0 ;; *) return 1 ;; esac; }
mc() { # <alias user> <alias pass> <mc args...>
  local u=$1 p=$2 try n ph; shift 2
  for try in 1 2 3; do
    mcn=$((mcn+1)); n="mc$mcn"
    k -n store run "$n" --restart=Never --image="$MC_IMAGE" --env="MC_HOST_a=http://$u:$p@$MINIO_HP" -- "$@" >/dev/null 2>&1 || { sleep 2; continue; }
    if waitFor 90 mc_done "$n"; then
      ph=$(mc_phase "$n"); k -n store logs "$n" 2>&1; k -n store delete pod "$n" --wait=false >/dev/null 2>&1
      [ "$ph" = Succeeded ]; return $?
    fi
    k -n store delete pod "$n" --wait=false >/dev/null 2>&1
  done
  return 1
}
# The refusal checks read mc's --json error by its fields (hack/denied-by.sh, tested against real answers in tests/denied-by.sh).
. "$HERE/hack/denied-by.sh"
mcr() { mc "$ROOT_USER" "$ROOT_PASS" "$@"; }
waitFor 60 mcr ls a || { fail "mc cannot reach MinIO"; exit 1; }
mcr mb --with-lock a/bkt >/dev/null && pass "bucket created with object lock (and so versioning)" || fail "mb --with-lock"
mcr retention set --default governance 1d a/bkt >/dev/null && pass "a default retention is set on the bucket" || fail "default retention"
# MinIO's built-in `readonly` policy has no ListBucket, so a list-and-read policy of our own: list the bucket, read objects, nothing else.
cat <<YAML | k apply -f - >/dev/null
apiVersion: v1
kind: ConfigMap
metadata: {name: ro-policy, namespace: store}
data:
  policy.json: '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:ListBucket","s3:GetBucketLocation"],"Resource":["arn:aws:s3:::bkt"]},{"Effect":"Allow","Action":["s3:GetObject"],"Resource":["arn:aws:s3:::bkt/*"]}]}'
---
apiVersion: v1
kind: Pod
metadata: {name: mc-policy, namespace: store}
spec:
  restartPolicy: Never
  containers:
    - name: mc
      image: $MC_IMAGE
      args: ["admin", "policy", "create", "a", "listread", "/pol/policy.json"]
      env: [{name: MC_HOST_a, value: "http://$ROOT_USER:$ROOT_PASS@$MINIO_HP"}]
      volumeMounts: [{name: pol, mountPath: /pol}]
  volumes: [{name: pol, configMap: {name: ro-policy}}]
YAML
waitFor 60 bash -c "[ \"\$(kubectl --kubeconfig '$KC' --context '$CTX' -n store get pod mc-policy -o jsonpath='{.status.phase}')\" = Succeeded ]" && pass "the list-and-read policy exists" || { k -n store logs mc-policy | tail -5; fail "policy create"; }
mcr admin user add a "$RO_USER" "$RO_PASS" >/dev/null && mcr admin policy attach a listread --user "$RO_USER" >/dev/null && pass "a read-only user (list and read) exists" || fail "read-only user"

step "the source ClickHouse (with its own Keeper) writes a full and an incremental backup and their metadata.json"
k -n store create secret generic writer --from-literal=ak="$ROOT_USER" --from-literal=sk="$ROOT_PASS" >/dev/null
# A real Replicated table needs Keeper and macros on the SOURCE; the throwaway server of the check has neither.
cat <<'YAML' | k apply -f - >/dev/null
apiVersion: v1
kind: ConfigMap
metadata: {name: src-config, namespace: store}
data:
  source.xml: |
    <clickhouse>
      <macros><shard>01</shard><replica>source</replica></macros>
      <keeper_server>
        <tcp_port>9181</tcp_port>
        <server_id>1</server_id>
        <log_storage_path>/var/lib/clickhouse/coordination/log</log_storage_path>
        <snapshot_storage_path>/var/lib/clickhouse/coordination/snapshots</snapshot_storage_path>
        <raft_configuration><server><id>1</id><hostname>127.0.0.1</hostname><port>9234</port></server></raft_configuration>
      </keeper_server>
      <zookeeper><node><host>127.0.0.1</host><port>9181</port></node></zookeeper>
    </clickhouse>
YAML
cat <<YAML | k apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: ch-src, namespace: store}
spec:
  securityContext: {runAsUser: 101, runAsGroup: 101, fsGroup: 101}
  containers:
    - name: clickhouse
      image: $CH_REPO:$CH_TAG@$CH_DIGEST
      env:
        - {name: AK, valueFrom: {secretKeyRef: {name: writer, key: ak}}}
        - {name: SK, valueFrom: {secretKeyRef: {name: writer, key: sk}}}
      volumeMounts: [{name: cfg, mountPath: /etc/clickhouse-server/config.d/source.xml, subPath: source.xml}]
      readinessProbe: {exec: {command: ["clickhouse-client", "-q", "select 1"]}, periodSeconds: 3}
  volumes: [{name: cfg, configMap: {name: src-config}}]
YAML
k -n store wait --for=condition=Ready pod/ch-src --timeout=300s >/dev/null || { k -n store describe pod ch-src | tail -20; fail "ch-src not Ready"; exit 1; }
chq() { k -n store exec -i ch-src -- bash -c 'shopt -u patsub_replacement 2>/dev/null; s=$(cat); s=${s//@@AK@@/$AK}; s=${s//@@SK@@/$SK}; printf "%s" "$s" | clickhouse-client -n'; }
CHV=$(echo 'select version()' | chq); check "the source runs the pinned ClickHouse" "$CHV" "$CH_TAG"
U=http://minio.store:9000/bkt/pre
# audit: a ReplicatedMergeTree table. billing: a ReplacingMergeTree with duplicate keys, so its plain and FINAL counts differ. Merges are
# stopped on the source so the counts taken around a backup are the backup's.
chq <<'SQL' >/dev/null || { fail "source tables"; exit 1; }
SYSTEM STOP MERGES;
CREATE DATABASE exampledb;
CREATE TABLE exampledb.events (event_time DateTime, n UInt64) ENGINE = ReplicatedMergeTree('/clickhouse/tables/{shard}/events', '{replica}') ORDER BY event_time;
CREATE TABLE exampledb.records (rated_at DateTime, id UInt64, v UInt64) ENGINE = ReplacingMergeTree(v) ORDER BY id;
CREATE TABLE exampledb.aged (ts DateTime, n UInt64) ENGINE = MergeTree ORDER BY ts;
CREATE TABLE exampledb.evolved (ts DateTime, n UInt64) ENGINE = MergeTree ORDER BY ts;
CREATE TABLE exampledb.agg (k UInt64, s AggregateFunction(sum, UInt64)) ENGINE = AggregatingMergeTree ORDER BY k;
-- the audit trail's tamper-evident pair, with the columns and engines of the audit-worm chart's schema
CREATE TABLE default.krateo_audit_worm (ingested_at DateTime64(9), Timestamp DateTime64(9), TraceId String, SpanId String, SeverityText LowCardinality(String), ServiceName LowCardinality(String), Body String, ResourceAttributes Map(LowCardinality(String), String), LogAttributes Map(LowCardinality(String), String), row_hash String) ENGINE = MergeTree ORDER BY (ingested_at, row_hash);
CREATE TABLE default.krateo_audit_seal (seal_seq UInt64, window_start DateTime64(9), window_end DateTime64(9), row_count UInt64, segment_hash String, prev_seal_hash String, seal_hash String, sealed_at DateTime64(9)) ENGINE = MergeTree ORDER BY seal_seq;
SQL
ROWHASH="lower(hex(SHA256(concat(toString(Timestamp), '|', TraceId, '|', SpanId, '|', toString(SeverityText), '|', toString(ServiceName), '|', Body, '|', toString(mapSort(ResourceAttributes)), '|', toString(mapSort(LogAttributes))))))"
worm_rows() { # <n> <label>: n audit rows, stamped like the chart's materialized view, with their row_hash
  echo "INSERT INTO default.krateo_audit_worm SELECT ingested_at, Timestamp, TraceId, SpanId, SeverityText, ServiceName, Body, ResourceAttributes, LogAttributes, $ROWHASH FROM (SELECT now64(9) AS ingested_at, now64(9) - number AS Timestamp, '' AS TraceId, '' AS SpanId, 'INFO' AS SeverityText, 'svc' AS ServiceName, concat('$2 ', toString(number)) AS Body, map('k', 'v') AS ResourceAttributes, map('n', toString(number)) AS LogAttributes FROM numbers($1))" | chq
}
seal_now() { # seals the window since the last seal, by the audit-worm chart's rule: segment = SHA256 of the sorted row hashes, seal = SHA256(segment || previous seal)
  local seq pe ph end seg hash n
  seq=$(echo "SELECT ifNull(max(seal_seq), 0) FROM default.krateo_audit_seal" | chq)
  if [ "$seq" = 0 ]; then pe='1970-01-01 00:00:00.000000000'; ph=$(echo "SELECT lower(hex(SHA256('krateo-audit-genesis')))" | chq)
  else IFS=$'\t' read -r pe ph <<<"$(echo "SELECT toString(window_end), seal_hash FROM default.krateo_audit_seal WHERE seal_seq = $seq FORMAT TSV" | chq)"; fi
  end=$(echo "SELECT toString(now64(9))" | chq)
  seg=$(echo "SELECT lower(hex(SHA256(arrayStringConcat(arraySort(groupArray(row_hash)), '')))) FROM default.krateo_audit_worm WHERE ingested_at > toDateTime64('$pe', 9) AND ingested_at <= toDateTime64('$end', 9)" | chq)
  n=$(echo "SELECT count() FROM default.krateo_audit_worm WHERE ingested_at > toDateTime64('$pe', 9) AND ingested_at <= toDateTime64('$end', 9)" | chq)
  hash=$(echo "SELECT lower(hex(SHA256(concat('$seg', '$ph'))))" | chq)
  echo "INSERT INTO default.krateo_audit_seal VALUES ($((seq+1)), '$pe', '$end', $n, '$seg', '$ph', '$hash', now64(9))" | chq >/dev/null
}
check "the audit source table really is a ReplicatedMergeTree" "$(echo "SELECT engine FROM system.tables WHERE database = 'exampledb' AND name = 'events'" | chq)" ReplicatedMergeTree
table_meta() { # <set> <table> -> the backup chart's per-table entry, from the source's own counts and engine
  local t=$2 eng n f merges=false ttl=false
  eng=$(echo "SELECT engine FROM system.tables WHERE database = '${t%%.*}' AND name = '${t#*.}'" | chq)
  [ "$(echo "SELECT engine_full LIKE '%TTL%' FROM system.tables WHERE database = '${t%%.*}' AND name = '${t#*.}'" | chq)" = 1 ] && ttl=true
  n=$(echo "SELECT count() FROM $t" | chq)
  case "$eng" in *Replacing*|*Summing*|*Aggregating*|*Collapsing*) merges=true; f=$(echo "SELECT count() FROM $t FINAL" | chq) ;; *) f=null ;; esac
  jq -nc --arg e "$eng" --argjson m "$merges" --argjson ttl "$ttl" --argjson n "$n" --argjson f "$f" \
    '{engine:$e,row_ttl:$ttl,merges_rows:$m,rows_before:$n,rows_after:$n,exact:(($m or $ttl)|not),rows_final_before:$f,rows_final_after:$f,final_exact:(if $m then true else null end),note:null}'
}
for s in audit billing; do
  t=events; [ "$s" = billing ] && t=records
  if [ "$s" = audit ]; then
    printf 'INSERT INTO exampledb.events SELECT now() - number, number FROM numbers(100);\nINSERT INTO exampledb.aged SELECT now() - INTERVAL 10 DAY - number, number FROM numbers(50);\n' | chq >/dev/null
    # The row TTL is added AFTER the rows exist, and without materializing it: a table with a TTL drops expired rows as it is written, so
    # the way to have rows past their TTL in a backup is a TTL that has not been applied to them (merges are stopped on the source).
    echo "ALTER TABLE exampledb.aged MODIFY TTL ts + INTERVAL 1 DAY SETTINGS materialize_ttl_after_modify = 0" | chq >/dev/null
    # The guard: the source really holds the expired rows (never a pass on an empty table) and they are past the TTL they now carry.
    [ "$(echo "SELECT count() FROM exampledb.aged" | chq)" = 50 ] && pass "the source's aged table holds its 50 rows" || { fail "the source's aged table does not hold 50 rows"; exit 1; }
    [ "$(echo "SELECT countIf(ts + INTERVAL 1 DAY < now()) FROM exampledb.aged" | chq)" = 50 ] && pass "and all 50 are past their TTL" || { fail "the aged rows are not past their TTL"; exit 1; }
    # four parts of the same 20 keys: left unmerged (merges are stopped on the source) they count 80 plain and 20 with FINAL. A merge on the
    # throwaway server before the counts would turn 80 into fewer, which is what stopping merges per table, after its create, prevents.
    for _ in 1 2 3 4; do echo "INSERT INTO exampledb.agg SELECT number, sumState(toUInt64(1)) FROM numbers(20) GROUP BY number" | chq >/dev/null; done
    echo "INSERT INTO exampledb.evolved SELECT now() - number, number FROM numbers(10)" | chq >/dev/null
    worm_rows 6 first >/dev/null; sleep 1; seal_now
    tl="TABLE exampledb.events, TABLE exampledb.aged, TABLE exampledb.agg, TABLE exampledb.evolved, TABLE default.krateo_audit_seal, TABLE default.krateo_audit_worm"
  else
    printf 'INSERT INTO exampledb.records SELECT now() - number, number, 1 FROM numbers(100);\nINSERT INTO exampledb.records SELECT now() - number, number, 2 FROM numbers(40);\n' | chq >/dev/null
  fi
  [ "$s" = audit ] || tl="TABLE exampledb.$t"
  chq <<SQL >/dev/null || fail "backup of $s"
BACKUP $tl TO S3('$U/$s/c1/c1/', '@@AK@@', '@@SK@@');
SQL
  tl_incr=$tl
  if [ "$s" = audit ]; then
    echo "INSERT INTO exampledb.events SELECT now() + number, number + 1000 FROM numbers(20)" | chq >/dev/null
    # between the full backup and the increment: one table's definition changes (a column is added: the increment stores the new
    # definition) and one table is created (it exists only in the increment). The others keep their definition, which the increment
    # does not store, so it is read from the full backup.
    echo "ALTER TABLE exampledb.evolved ADD COLUMN extra String DEFAULT 'x'" | chq >/dev/null
    echo "CREATE TABLE exampledb.late (ts DateTime, n UInt64) ENGINE = MergeTree ORDER BY ts" | chq >/dev/null
    echo "INSERT INTO exampledb.late SELECT now() - number, number FROM numbers(7)" | chq >/dev/null
    worm_rows 4 second >/dev/null; sleep 1; seal_now
    worm_rows 3 third >/dev/null; sleep 1; seal_now
    [ "$(echo "SELECT count() FROM default.krateo_audit_seal" | chq)" = 3 ] && pass "the source holds a chain of three seals over thirteen audit rows" || fail "source seals"
    tl_incr="$tl, TABLE exampledb.late"
  else
    echo "INSERT INTO exampledb.records SELECT now() + number, number + 1000, 1 FROM numbers(20)" | chq >/dev/null
  fi
  chq <<SQL >/dev/null || fail "incremental backup of $s"
BACKUP $tl_incr TO S3('$U/$s/c1/c2/', '@@AK@@', '@@SK@@') SETTINGS base_backup = S3('$U/$s/c1/c1/', '@@AK@@', '@@SK@@');
SQL
  entry=$(table_meta "$s" "exampledb.$t")
  tables_json=$(jq -nc --arg t "exampledb.$t" --argjson e "$entry" '{($t):$e}')
  if [ "$s" = audit ]; then
    tables_json=$(jq -c --argjson e "$(table_meta audit exampledb.aged)" '. + {"exampledb.aged": $e}' <<<"$tables_json")
    for t2 in evolved late; do tables_json=$(jq -c --arg t "exampledb.$t2" --argjson e "$(table_meta audit "exampledb.$t2")" '. + {($t): $e}' <<<"$tables_json"); done
    tables_json=$(jq -c --argjson e "$(table_meta audit exampledb.agg)" '. + {"exampledb.agg": $e}' <<<"$tables_json")
    for t2 in seal worm; do tables_json=$(jq -c --arg t "default.krateo_audit_$t2" --argjson e "$(table_meta audit "default.krateo_audit_$t2")" '. + {($t): $e}' <<<"$tables_json"); done
    [ "$(jq -r '.["exampledb.agg"].rows_before' <<<"$tables_json")" = 80 ] && pass "the aggregating table has four unmerged parts (80 rows, 20 with FINAL)" || fail "agg source rows"
    [ "$(jq -r '.["exampledb.aged"].row_ttl' <<<"$tables_json")" = true ] && pass "the aged table's metadata says it has a row TTL" || fail "ttl flag"
  fi
  # The full backup's metadata (its own counts at its own time) and the incremental's, as the backup chart writes them.
  for id in c1 c2; do
    kind=full; [ "$id" = c2 ] && kind=incremental
    meta=$(jq -nc --arg s "$s" --arg id "$id" --arg kind "$kind" --arg v "$CHV" --argjson tb "$tables_json" --arg et "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{set:$s,chain:"c1",id:$id,kind:$kind,base:"c1",end_time:$et,clickhouse_version:$v,tables:$tb}')
    [ "$id" != c2 ] || printf "%s" "$meta" > "$S/meta-$s.json"
    [ "$id" = c2 ] || meta=$(jq -c '.tables[].rows_before = 0 | .tables[].rows_after = 0 | .tables[].rows_final_before = null | .tables[].rows_final_after = null | .tables[].final_exact = null | .tables[].note = "full backup entry, not compared"' <<<"$meta")
    printf 'INSERT INTO FUNCTION s3(%s, %s, %s, %s) SELECT %s SETTINGS s3_truncate_on_insert = 1;\n' "'$U/$s/c1/$id/metadata.json'" "'@@AK@@'" "'@@SK@@'" "'RawBLOB'" "'$meta'" | chq >/dev/null && pass "$s: c1/$id and its metadata.json written" || fail "$s metadata $id"
  done
  # An INCOMPLETE newer backup (data, no metadata.json), the .lock object with its delete marker and an old version.
  printf "INSERT INTO FUNCTION s3(%s, %s, %s, %s) SELECT 'partial';\n" "'$U/$s/c1/c3/.backup'" "'@@AK@@'" "'@@SK@@'" "'RawBLOB'" | chq >/dev/null
  printf "INSERT INTO FUNCTION s3(%s, %s, %s, %s) SELECT 'lock';\n" "'$U/$s/.lock'" "'@@AK@@'" "'@@SK@@'" "'RawBLOB'" | chq >/dev/null
  mcr rm a/bkt/pre/$s/.lock >/dev/null
done

step "the chart, from this working tree, with a key that is read-only on the bucket"
k create namespace krateo-system >/dev/null 2>&1 || true
h upgrade --install restore-check "$S/chart" --namespace restore-check-system --create-namespace --wait=false \
  --set enabled=true --set "image=$JOB_IMAGE" --set networkPolicy.allowPrivate=true --set-json "networkPolicy.storePorts=[9000]" --set alerts.enabled=false \
  --set sets.audit.enabled=true --set sets.billing.enabled=true \
  --set "sets.audit.store.url=$U" --set "sets.billing.store.url=$U" \
  --set "sets.audit.clickhouse.repository=$CH_REPO" --set "sets.billing.clickhouse.repository=$CH_REPO" \
  --set-json "sets.audit.clickhouse.images={\"$CH_TAG\":\"$CH_DIGEST\"}" --set-json "sets.billing.clickhouse.images={\"$CH_TAG\":\"$CH_DIGEST\"}" \
  --set "sets.audit.tables[0]=exampledb.events" --set "sets.audit.tables[1]=exampledb.aged" --set "sets.audit.tables[2]=exampledb.agg" --set "sets.audit.tables[3]=exampledb.evolved" --set "sets.audit.tables[4]=exampledb.late" --set "sets.audit.tables[5]=default.krateo_audit_seal" --set "sets.audit.tables[6]=default.krateo_audit_worm" --set sets.audit.sealChain.enabled=true --set sets.audit.sealChain.sealTable=default.krateo_audit_seal --set sets.audit.sealChain.wormTable=default.krateo_audit_worm --set "sets.billing.tables[0]=exampledb.records" \
  --set sets.audit.newest.table=exampledb.events --set sets.audit.newest.column=event_time \
  --set sets.billing.newest.table=exampledb.records --set sets.billing.newest.column=rated_at \
  --set sets.audit.credentials.existingSecret.name=reader --set sets.billing.credentials.existingSecret.name=reader \
  --set sets.audit.readTimeoutSeconds=30 --set sets.audit.restoreTimeoutSeconds=300 \
  --set rpoTargetSeconds.audit=7200 --set rpoTargetSeconds.billing=93600 > "$S/helm.log" 2>&1 && pass "the chart installed" || { tail -20 "$S/helm.log"; fail "helm install"; exit 1; }

# krateo-audit-worm's own scripts, rendered from the chart at the pinned commit (the same ConfigMap the platform has in krateo-system)
OBS_COMMIT=afeea2cbe292c92dfa11be510e285d42b3cb3fea
curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "https://codeload.github.com/krateo-platformops/observability/tar.gz/$OBS_COMMIT" -o "$S/obs.tgz" && tar xzf "$S/obs.tgz" -C "$S" || { fail "fetch the audit-worm chart"; exit 1; }
h template aw "$S/observability-$OBS_COMMIT/charts/krateo-audit-worm" --namespace krateo-system -s templates/configmap-scripts.yaml > "$S/aw-scripts.yaml" 2>"$S/aw.err" \
  && grep -q 'verify.sh: |' "$S/aw-scripts.yaml" && pass "the audit-worm scripts ConfigMap rendered from its chart" || { cat "$S/aw.err"; head -20 "$S/aw-scripts.yaml"; fail "render the audit-worm scripts"; exit 1; }
sed -E 's/^  name: .*-scripts$/  name: krateo-audit-worm-scripts/' "$S/aw-scripts.yaml" | k apply -f - >/dev/null && pass "and applied under the name the platform uses" || { fail "apply the scripts"; exit 1; }
k -n restore-check-scratch create secret generic reader --from-literal=ACCESS_KEY_ID="$RO_USER" --from-literal=ACCESS_SECRET_KEY="$RO_PASS" >/dev/null

runs=0
job_done() { local st; st=$(k -n restore-check-system get job "$JOB" -o jsonpath='{.status.succeeded}/{.status.failed}' 2>/dev/null); [ "$st" = "1/" ] || [ "${st#*/}" -ge 1 ] 2>/dev/null; }
run_check() { # [cronjob]: starts the weekly job (or the named CronJob), waits, leaves its log in $S/run.log, the JSON lines in $S/lines
  runs=$((runs+1)); local j="rc-run-$runs"
  k -n restore-check-system create job "$j" --from="cronjob/${1:-restore-check}" >/dev/null || return 1
  JOB=$j; waitFor 400 job_done || { echo "job $j did not finish"; k -n restore-check-system get pods -o wide; }
  k -n restore-check-system logs "job/$j" --tail=-1 > "$S/run.log" 2>&1 || true
  grep -E '^\{"event":"krateo\.backup\.(restore_check|backup_probe)"' "$S/run.log" > "$S/lines" || : > "$S/lines"
  echo "      --- job $j: succeeded/failed = $(k -n restore-check-system get job "$j" -o jsonpath='{.status.succeeded}/{.status.failed}' 2>&1), $(wc -l < "$S/lines" | tr -d ' ') result lines ---"
  echo "      --- job log of run $runs (no key is ever in it) ---"; cut -c1-400 "$S/run.log" | tail -25 | sed 's/^/      | /'
}
line() { jq -r --arg s "$1" "select(.set == \$s) | $2" "$S/lines"; }   # a jq expression over the line of a set
nopods() { check "$1: no pod of a run is left in the scratch namespace" "$(k -n restore-check-scratch get pods -o name 2>/dev/null | tr '\n' ' ')" ""; }
# Every object version of the bucket, read from the LOG of a pod that has finished (not through kubectl run --rm -i, which can lose or cut
# output), and accepted only if the listing proves its own end: `mc ls --summarize` prints "Total Objects: N" after the last entry, and the
# number of entries read must be N. Otherwise it is read again; after 5 tries it is "listing incomplete", never a count.
mc_pod_ok() { [ "$(k -n store get pod "$1" -o jsonpath='{.status.phase}' 2>/dev/null)" = Succeeded ]; }
versions_list() {
  local i n out total entries
  for i in 1 2 3 4 5; do
    mcn=$((mcn+1)); n="mcl$mcn"
    k -n store run "$n" --restart=Never --image="$MC_IMAGE" --env="MC_HOST_a=http://$ROOT_USER:$ROOT_PASS@$MINIO_HP" -- ls --versions --recursive --summarize a/bkt >/dev/null 2>&1
    if waitFor 60 mc_pod_ok "$n"; then
      out=$(k -n store logs "$n" 2>/dev/null)
      total=$(sed -nE 's/^Total Objects: *([0-9]+).*/\1/p' <<<"$out" | tail -1)
      entries=$(grep -cE '^\[[0-9-]+ ' <<<"$out")
      k -n store delete pod "$n" --wait=false >/dev/null 2>&1
      if [ -n "$total" ] && [ "$total" -gt 0 ] && [ "$total" = "$entries" ]; then
        grep -E '^\[[0-9-]+ ' <<<"$out" | sed -E 's/^\[[^]]*\] +//' | sort; return 0
      fi
      echo "      (listing try $i: $entries entries read, summary says '${total:-none}')" >&2
    else
      k -n store delete pod "$n" --wait=false >/dev/null 2>&1
    fi
    sleep 2
  done
  return 1
}

step "1. the passing run, both sets"
# CONTROL for the refused write of step 2: the same command with the writer's key (the root key here) succeeds on a path outside the set,
# so a refusal later means the store refused, not that the command or the address was wrong. Done before the "before" listing.
mcr --json cp /etc/hosts a/bkt/pre/control/written-by-the-writer >/dev/null 2>&1 && pass "CONTROL: the same PutObject with the writer's key works outside the set" || { fail "CONTROL: the writer's key could not write"; exit 1; }
versions_list > "$S/versions.before" || { fail "listing incomplete (before the run)"; exit 1; }; V0=$(wc -l < "$S/versions.before" | tr -d " ")
run_check
check "audit: ok" "$(line audit '.result + "/" + .reason')" "ok/none"
check "audit: the newest COMPLETE backup (c3 has no metadata.json and is ignored)" "$(line audit .backup_id)" c2
check "audit: the line has a newest record time and an RTO" "$(line audit '(.newest | length > 0) and has("rto_seconds")')" true
check "billing: ok" "$(line billing '.result + "/" + .reason')" "ok/none"
check "audit: the counts were compared exactly" "$(line audit .comparison)" exact
check "billing: plain and FINAL counts were both compared exactly" "$(line billing .comparison)" exact
# absent_in_log <needle> <fail text> <pass text>: "not in the log" only counts when the log is there and holds the chart's own lines.
absent_in_log() {
  if ! [ -s "$S/run.log" ] || ! grep -q 'restore-check' "$S/run.log"; then fail "$3 (the log is missing or holds no restore-check line: this proves nothing)"; return; fi
  if grep -qF -- "$1" "$S/run.log"; then fail "$2"; else pass "$3"; fi
}
has_in_log() { grep -qF -- "$1" "$S/run.log"; }
has_in_log "exampledb.agg=80" && pass "audit: the aggregating table kept its 80 unmerged rows (merges were stopped for it after it was created)" || fail "agg rows in the log"
has_in_log "audit definition of exampledb.events read from backup c1" && pass "audit: an unchanged definition came from the full backup (the increment does not store it)" || fail "definition of events from c1"
has_in_log "audit definition of exampledb.evolved read from backup c2" && pass "audit: a changed definition came from the increment" || fail "definition of evolved from c2"
has_in_log "audit definition of exampledb.late read from backup c2" && pass "audit: a table created after the full backup came from the increment" || fail "definition of late from c2"
has_in_log "audit seal chain PASS (3 seals)" && has_in_log "status=unprotected checked_seals=3 seal_rows=3 problem_seals=0" && pass "audit: audit-worm's own verifier checked the restored chain (3 seals, 0 problems, status unprotected as expected on restored data)" || fail "seal chain in the log"
check "audit: the line says how many seals were verified, and has an oldest record" "$(line audit '(.chain_seals|tostring) + " " + (.oldest|length > 0 | tostring)')" "3 true"
absent_in_log "krateo.audit.status" "the verifier's JSON line is in the job's output" "the verifier's JSON line is nowhere in the job's output"
has_in_log "exampledb.late=7" && has_in_log "exampledb.evolved=10" && pass "audit: both restored with their rows" || fail "evolved/late rows"
has_in_log "exampledb.aged=50" && pass "audit: 50 rows past their TTL survived the restore (merges and TTL clean-up were stopped)" || fail "aged rows in the log"
has_in_log "audit counts exampledb.events=120" && pass "audit: the Replicated table restored 120 rows" || fail "audit row count in the log"
has_in_log "billing counts exampledb.records=160" && pass "billing: the plain count includes the duplicates (160), FINAL is compared separately" || fail "billing plain count in the log"
check "billing: the newest complete backup" "$(line billing .backup_id)" c2
nopods "pass"
versions_list > "$S/versions.after" || { fail "listing incomplete (after the run)"; exit 1; }
check "the bucket holds nothing the job wrote (object versions before and after)" "$(wc -l < "$S/versions.after" | tr -d ' ')" "$V0"
appeared=$(comm -13 "$S/versions.before" "$S/versions.after"); gone=$(comm -23 "$S/versions.before" "$S/versions.after")
check "no object version appeared" "$(printf '%s\n' "$appeared" | grep -c .)" 0
check "no object version disappeared" "$(printf '%s\n' "$gone" | grep -c .)" 0
[ -z "$appeared" ] || echo "$appeared" | head -20 | sed 's/^/      | appeared: /'
[ -z "$gone" ] || echo "$gone" | head -20 | sed 's/^/      | disappeared: /'
grep -q "$RO_PASS" "$S/run.log" && fail "the secret key is in the job log" || pass "the secret key is not in the job log"

step "2. the key is read-only"
out=$(mc "$RO_USER" "$RO_PASS" ls a/bkt/pre/audit/ 2>&1) && pass "list works with it" || fail "list with the read-only key: $out"
out=$(mc "$RO_USER" "$RO_PASS" --json rm a/bkt/pre/audit/c1/c2/metadata.json 2>&1); rc=$?
echo "      | delete with the read-only key (rc=$rc): $(head -c 300 <<<"$out" | tr '\n' ' ')"
w=$(denied_by "$out") && [ "$rc" != 0 ] && pass "a delete with it is refused by the store (AccessDenied, seen as $w)" || fail "the delete was not answered with AccessDenied (rc=$rc)"
out=$(mc "$RO_USER" "$RO_PASS" --json cp /etc/hosts a/bkt/pre/audit/c1/written-by-the-read-only-key 2>&1); rc=$?
echo "      | PutObject with the read-only key (rc=$rc): $(head -c 300 <<<"$out" | tr '\n' ' ')"
w=$(denied_by "$out") && [ "$rc" != 0 ] && pass "a PutObject with it into the set's prefix is refused by the store (AccessDenied, seen as $w)" || fail "the PutObject was not answered with AccessDenied (rc=$rc)"
versions_list > "$S/versions.put" || { fail "listing incomplete (after the refused write)"; exit 1; }
check "and no such object exists" "$(grep -c written-by-the-read-only-key "$S/versions.put")" 0
out=$(mc "$RO_USER" "$RO_PASS" --json mb a/other 2>&1); rc=$?
w=$(denied_by "$out") && [ "$rc" != 0 ] && pass "a bucket creation with it is refused by the store (AccessDenied, seen as $w)" || fail "the bucket creation was not answered with AccessDenied (rc=$rc): $(head -c 200 <<<"$out")"

step "2b. the run's reach in the scripts namespace is one ConfigMap, get only"
RSA=system:serviceaccount:restore-check-system:restore-check
can() { k auth can-i "$@" 2>/dev/null; }
check "get the audit-worm scripts ConfigMap" "$(can get configmap/krateo-audit-worm-scripts -n krateo-system --as=$RSA)" yes
check "CONTROL: not another ConfigMap" "$(can get configmap/kube-root-ca.crt -n krateo-system --as=$RSA)" no
check "CONTROL: not list ConfigMaps" "$(can list configmaps -n krateo-system --as=$RSA)" no
check "CONTROL: not update that ConfigMap" "$(can update configmap/krateo-audit-worm-scripts -n krateo-system --as=$RSA)" no
check "CONTROL: no Secret in the namespace" "$(can get secrets -n krateo-system --as=$RSA)" no
check "CONTROL: no pod in the namespace" "$(can get pods -n krateo-system --as=$RSA)" no
check "CONTROL: nothing in another namespace" "$(can get configmap/krateo-audit-worm-scripts -n default --as=$RSA)" no

step "3a. a planted wrong row count"
bad=$(jq -c '.tables["exampledb.events"].rows_after += 1 | .tables["exampledb.events"].rows_before += 1' "$S/meta-audit.json")
printf "INSERT INTO FUNCTION s3(%s, %s, %s, %s) SELECT %s SETTINGS s3_truncate_on_insert = 1;\n" "'$U/audit/c1/c2/metadata.json'" "'@@AK@@'" "'@@SK@@'" "'RawBLOB'" "'$bad'" | chq >/dev/null
run_check
check "audit: count_mismatch" "$(line audit '.result + "/" + .reason')" "failed/count_mismatch"
check "billing is unaffected" "$(line billing .result)" ok
nopods "count_mismatch"

step "3b. a backup made by a ClickHouse version the set does not list"
newer=$(jq -c '.clickhouse_version = "99.1.1.1"' "$S/meta-audit.json")
printf "INSERT INTO FUNCTION s3(%s, %s, %s, %s) SELECT %s SETTINGS s3_truncate_on_insert = 1;\n" "'$U/audit/c1/c2/metadata.json'" "'@@AK@@'" "'@@SK@@'" "'RawBLOB'" "'$newer'" | chq >/dev/null
run_check
check "audit: version_unlisted" "$(line audit '.reason')" version_unlisted
nopods "version"
printf "INSERT INTO FUNCTION s3(%s, %s, %s, %s) SELECT %s SETTINGS s3_truncate_on_insert = 1;\n" "'$U/audit/c1/c2/metadata.json'" "'@@AK@@'" "'@@SK@@'" "'RawBLOB'" "'$(cat "$S/meta-audit.json")'" | chq >/dev/null

step "3c. a stale backup (limit 60 s)"
h upgrade restore-check "$S/chart" --namespace restore-check-system --reuse-values --set rpoTargetSeconds.audit=60 > "$S/up.log" 2>&1 || { tail -5 "$S/up.log"; fail "helm upgrade"; }
run_check
check "audit: rpo_exceeded" "$(line audit '.result + "/" + .reason')" "failed/rpo_exceeded"
nopods "rpo"

step "3c2. a definition in the bucket that holds a second statement"
# The writer's key could plant text in a definition file. The audit definition of exampledb.evolved (stored in the increment) gets a
# second statement that would create a table called planted. (a) end to end: the check must fail on it. (b) directly, against the real
# server in the source pod, with the exact script the check uses for a definition: nothing is created, and a control shows that the same
# text through a multi-statement client DOES create the table, so the test can see a planted table at all.
orig=$(printf "SELECT raw FROM s3('%s','@@AK@@','@@SK@@','RawBLOB','raw String') FORMAT TSVRaw;\n" "$U/audit/c1/c2/metadata/exampledb/evolved.sql" | chq)
[ -n "$orig" ] && pass "the increment holds the changed definition of exampledb.evolved" || fail "no definition of evolved in the increment"
planted_sql="CREATE TABLE exampledb.planted (x UInt8) ENGINE = Memory"
tampered="${orig/#ATTACH TABLE/CREATE TABLE}; $planted_sql"
printf "INSERT INTO FUNCTION s3(%s, %s, %s, %s) SELECT %s SETTINGS s3_truncate_on_insert = 1;\n" "'$U/audit/c1/c2/metadata/exampledb/evolved.sql'" "'@@AK@@'" "'@@SK@@'" "'RawBLOB'" "'${tampered//\'/\\\'}'" | chq >/dev/null || fail "plant the definition"
run_check
r=$(line audit .reason)
case "$r" in restore|definition_unrecognised) pass "audit: the check fails on the planted definition ($r)" ;; *) fail "audit: planted definition gave '$r'" ;; esac
nopods "planted definition"
printf "INSERT INTO FUNCTION s3(%s, %s, %s, %s) SELECT %s SETTINGS s3_truncate_on_insert = 1;\n" "'$U/audit/c1/c2/metadata/exampledb/evolved.sql'" "'@@AK@@'" "'@@SK@@'" "'RawBLOB'" "'${orig//\'/\\\'}'" | chq >/dev/null || fail "restore the definition"
ONE_SCRIPT=$(sed -n "/^CH_ONE_SCRIPT='/,/^ch_one()/p" "$S/chart/files/restore-check.sh" | sed '$d' | sed "1s/^CH_ONE_SCRIPT='//" | sed '$s/'"'"'$//')
exists() { echo "EXISTS TABLE exampledb.$1" | chq; }
printf '%s; %s' "CREATE TABLE exampledb.one_ok (x UInt8) ENGINE = Memory" "$planted_sql" | k -n store exec -i ch-src -- bash -c "$ONE_SCRIPT" _ 8123 >/dev/null 2>"$S/one.err" && fail "the one-statement call accepted two statements" || pass "the one-statement call refuses two statements: $(head -c 120 "$S/one.err" | tr '\n' ' ')"
check "nothing of it was created: no planted table" "$(exists planted)" 0
check "nor the first statement" "$(exists one_ok)" 0
printf '%s' "CREATE TABLE exampledb.one_ok (x UInt8) ENGINE = Memory" | k -n store exec -i ch-src -- bash -c "$ONE_SCRIPT" _ 8123 >/dev/null 2>&1 && pass "a single statement runs" || fail "a single statement was refused"
check "and creates its table" "$(exists one_ok)" 1
printf '%s; %s' "SELECT 1" "$planted_sql" | chq >/dev/null 2>&1
check "CONTROL: the same two statements through a multi-statement client do create the planted table" "$(exists planted)" 1
echo "DROP TABLE exampledb.planted; DROP TABLE exampledb.one_ok" | chq >/dev/null 2>&1

step "3d. a failed restore: its log never holds the key"
# One data object of the billing backup is hidden (a delete marker, written with the root key), so ClickHouse fails to read it during the
# RESTORE and prints the failed query with its error. The job log is searched for both halves of the read-only key.
# The data of billing lies in its FULL backup (c1/c1), not in the increment. An empty answer is a lost output (kubectl run --rm -i can lose
# it), so it is read again, and no object found is a clear failure, never a quiet pass of a step that tested nothing.
list_objects() { local i out; for i in 1 2 3 4 5 6; do out=$(mcr ls --recursive "$1" 2>/dev/null | awk '{print $NF}' | grep -v '/$'); [ -n "$out" ] && { echo "$out"; return 0; }; sleep 3; done; return 1; }
objs=$(list_objects a/bkt/pre/billing/c1/c1/) || { fail "no object listed under the billing full backup"; exit 1; }
obj=$(grep '^data/' <<<"$objs" | grep 'data\.bin$' | head -1); [ -n "$obj" ] || obj=$(grep '^data/' <<<"$objs" | head -1)
[ -n "$obj" ] || { fail "the billing full backup lists no data object: $(head -c 300 <<<"$objs" | tr '\n' ' ')"; exit 1; }
mcr rm "a/bkt/pre/billing/c1/c1/$obj" >/dev/null 2>&1 && pass "a data object of the billing full backup is hidden ($obj)" || { fail "could not hide $obj"; exit 1; }
run_check
check "billing: the restore failed" "$(line billing '.result + "/" + .reason')" "failed/restore"
absent_in_log "$RO_PASS" "the secret key is in the log of a failed restore" "the secret key is not in the log of a failed restore"
absent_in_log "$RO_USER" "the access key is in the log of a failed restore" "the access key is not in the log of a failed restore"
nopods "failed restore"
# The delete marker's version id, from mc's JSON (isDeleteMarker, versionId), read from the finished pod's log. What was seen is printed.
vlist=$(mcr --json ls --versions "a/bkt/pre/billing/c1/c1/$obj" 2>&1)
echo "      | versions of $obj: $(head -c 500 <<<"$vlist" | tr '\n' ' ')"
vid=$(jq -r 'select(.isDeleteMarker == true) | .versionId' <<<"$vlist" 2>/dev/null | head -1)
[ -n "$vid" ] && mcr rm --version-id "$vid" "a/bkt/pre/billing/c1/c1/$obj" >/dev/null 2>&1 && pass "the delete marker is removed again" || { fail "could not remove the delete marker of $obj (version id '${vid:-none}')"; exit 1; }

step "3g. a flipped byte in a stored data part: the RESTORE succeeds, CHECK TABLE must fail the run"
# The age limit of audit is back to a working value first (3c left it at 60 s, which would make every run red for another reason).
h upgrade restore-check "$S/chart" --namespace restore-check-system --reuse-values --set rpoTargetSeconds.audit=7200 > "$S/up.log" 2>&1 || { tail -5 "$S/up.log"; fail "helm upgrade"; }
# One byte in the MIDDLE of the LARGEST data object of the set's full backup (small files are partly metadata, where the restore itself
# fails at once, which would not show the silent case) is replaced by its complement, with the root key (a new object version; the set's own
# key is read-only). XOR 255 is its own inverse, so the same call puts the original back; the sha256 of the object is read before the
# flip, after it and after putting it back, and the last must equal the first. Written through a second object first, because one statement
# that reads and writes the same object cannot be trusted. A data_corrupt result can only come after the RESTORE itself succeeded
# (a failed RESTORE is the reason `restore`), so it is the silent case.
objsha() { printf "SELECT lower(hex(SHA256(c))), length(c) FROM s3('%s', '@@AK@@', '@@SK@@', 'RawBLOB', 'c String');\n" "$U/$1" | chq | tr '\t' ' '; }
flip_obj() { # <object path under the bucket prefix>: flips the middle byte in place
  local o=$1
  printf "INSERT INTO FUNCTION s3('%s', '@@AK@@', '@@SK@@', 'RawBLOB') SELECT concat(substring(c, 1, intDiv(length(c), 2)), char(bitXor(reinterpretAsUInt8(substring(c, intDiv(length(c), 2) + 1, 1)), 255)), substring(c, intDiv(length(c), 2) + 2)) FROM s3('%s', '@@AK@@', '@@SK@@', 'RawBLOB', 'c String') WHERE length(c) > 24 SETTINGS s3_truncate_on_insert = 1;\n" "$U/flip-tmp/x" "$U/$o" | chq >/dev/null || return 1
  printf "INSERT INTO FUNCTION s3('%s', '@@AK@@', '@@SK@@', 'RawBLOB') SELECT c FROM s3('%s', '@@AK@@', '@@SK@@', 'RawBLOB', 'c String') SETTINGS s3_truncate_on_insert = 1;\n" "$U/$o" "$U/flip-tmp/x" | chq >/dev/null
}
pick_obj() { # <set>: the largest data.bin of the set's full backup
  local i out o
  for i in 1 2 3 4 5 6; do
    out=$(mcr --json ls --recursive "a/bkt/pre/$1/c1/c1/data/" 2>/dev/null | jq -r 'select(.type == "file" and (.key | endswith("data.bin"))) | "\(.size) \(.key)"' | sort -rn | head -1)
    [ -n "$out" ] && { o=${out#* }; echo "$1/c1/c1/data/$o"; return 0; }; sleep 3
  done
  return 1
}
for target in audit billing; do
  obj=$(pick_obj $target) || { fail "no data object under the $target full backup"; exit 1; }
  sha0=$(objsha "$obj") || { fail "could not read $obj"; exit 1; }
  flip_obj "$obj" || { fail "could not flip a byte of $obj"; exit 1; }
  sha1=$(objsha "$obj")
  [ -n "$sha1" ] && [ "${sha0% *}" != "${sha1% *}" ] && [ "${sha0#* }" = "${sha1#* }" ] && pass "$target: the middle byte of the largest data object ($obj, ${sha0#* } bytes) is flipped: sha256 ${sha0:0:12} -> ${sha1:0:12}" || { fail "$target: the object did not change as planned ($sha0 / $sha1)"; exit 1; }
  run_check
  check "$target: the RESTORE succeeded (no restore failure) but the run is red, data_corrupt" "$(line $target '.result + "/" + .reason')" "failed/data_corrupt"
  grep -q "does not pass CHECK TABLE" "$S/run.log" && pass "and the log names the table" || fail "$target: no table named in the log"
  other=audit; [ "$target" = audit ] && other=billing
  check "$other: the unflipped set of the same run is green" "$(line $other '.result')" ok
  nopods "data_corrupt ($target)"
  flip_obj "$obj" || { fail "could not put the byte of $obj back"; exit 1; }
  sha2=$(objsha "$obj")
  check "$target: after putting the byte back the object is the original (sha256)" "$sha2" "$sha0"
done
run_check
check "audit: with both bytes back, the run is green again (nothing of the damaged restore is left over)" "$(line audit '.result + "/" + .reason')" "ok/none"
check "billing: with both bytes back, the run is green again" "$(line billing '.result + "/" + .reason')" "ok/none"
grep -E 'check_table tables=' "$S/run.log" | sed 's/^/      | /'

step "3e. the daily light check, then every backup of audit hidden from the key"
h upgrade restore-check "$S/chart" --namespace restore-check-system --reuse-values --set rpoTargetSeconds.audit=7200 > "$S/up.log" 2>&1 || { tail -5 "$S/up.log"; fail "helm upgrade"; }
run_check restore-check-probe
check "probe: audit ok, with its own event, on the newest complete backup" "$(jq -r 'select(.set == "audit") | .event + " " + .result + " " + .backup_id' "$S/lines")" "krateo.backup.backup_probe ok c2"
check "probe: billing ok" "$(jq -r 'select(.set == "billing") | .result' "$S/lines")" ok
grep -q "RESTORE" "$S/run.log" && fail "the light check restored something" || pass "the light check restored nothing"
nopods "probe"
# What a holder of the writer key could do: delete the metadata.json of every audit backup (on a versioned bucket a delete marker).
mcr rm a/bkt/pre/audit/c1/c1/metadata.json a/bkt/pre/audit/c1/c2/metadata.json >/dev/null && pass "the metadata.json of every audit backup is deleted with the root key" || fail "hide the backups"
run_check restore-check-probe
check "probe: audit now fails with download (nothing can be found), though the backup job knows nothing of it" "$(jq -r 'select(.set == "audit") | .result + "/" + .reason' "$S/lines")" "failed/download"
check "probe: billing is unaffected" "$(jq -r 'select(.set == "billing") | .result' "$S/lines")" ok
nopods "probe-hidden"

step "3f. a planted tamper in the audit trail, in a backup that is complete and counts right"
# Two new full backups of the audit tables, each made after one change on the source that the counts cannot see: (c4) the text of one audit
# row edited, its stored row_hash left as it was; (c5) a seal's stored segment hash edited. Each change is undone on the source afterwards.
# Both are written with a metadata.json (so they are the newest complete backup) and the check must fail on them with chain_broken.
tamper_backup() { # <id> <what>
  local id=$1 m
  chq <<SQL >/dev/null || { fail "backup $id"; return 1; }
BACKUP TABLE exampledb.events, TABLE exampledb.aged, TABLE exampledb.agg, TABLE exampledb.evolved, TABLE exampledb.late, TABLE default.krateo_audit_seal, TABLE default.krateo_audit_worm TO S3('$U/audit/$id/$id/', '@@AK@@', '@@SK@@');
SQL
  m=$(jq -c --arg id "$id" --arg et "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '.chain = $id | .id = $id | .base = $id | .kind = "full" | .end_time = $et' "$S/meta-audit.json")
  printf 'INSERT INTO FUNCTION s3(%s, %s, %s, %s) SELECT %s SETTINGS s3_truncate_on_insert = 1;\n' "'$U/audit/$id/$id/metadata.json'" "'@@AK@@'" "'@@SK@@'" "'RawBLOB'" "'$m'" | chq >/dev/null
}
# merges and mutations are stopped on the source (SYSTEM STOP MERGES); a mutation needs them for the table it changes
echo "SYSTEM START MERGES default.krateo_audit_worm" | chq >/dev/null
echo "ALTER TABLE default.krateo_audit_worm UPDATE Body = 'edited after the fact' WHERE Body = 'first 2' SETTINGS mutations_sync = 2" | chq >/dev/null \
  && [ "$(echo "SELECT count() FROM default.krateo_audit_worm WHERE Body = 'edited after the fact'" | chq)" = 1 ] && pass "the source: one audit row's text is edited, its row_hash is not" || fail "could not edit the audit row on the source"
tamper_backup c4 row
echo "ALTER TABLE default.krateo_audit_worm UPDATE Body = 'first 2' WHERE Body = 'edited after the fact' SETTINGS mutations_sync = 2" | chq >/dev/null
echo "SYSTEM STOP MERGES default.krateo_audit_worm; SYSTEM START MERGES default.krateo_audit_seal" | chq >/dev/null
SEG1=$(echo "SELECT segment_hash FROM default.krateo_audit_seal WHERE seal_seq = 1" | chq)
echo "ALTER TABLE default.krateo_audit_seal UPDATE segment_hash = repeat('0', 64) WHERE seal_seq = 1 SETTINGS mutations_sync = 2" | chq >/dev/null \
  && [ "$(echo "SELECT count() FROM default.krateo_audit_seal WHERE segment_hash = repeat('0', 64)" | chq)" = 1 ] && pass "the source: the first seal's segment hash is edited" || fail "could not edit the seal on the source"
tamper_backup c5 seal
echo "ALTER TABLE default.krateo_audit_seal UPDATE segment_hash = '$SEG1' WHERE seal_seq = 1 SETTINGS mutations_sync = 2" | chq >/dev/null
[ "$(echo "SELECT segment_hash FROM default.krateo_audit_seal WHERE seal_seq = 1" | chq)" = "$SEG1" ] && pass "the source: the first seal is whole again" || fail "could not restore the seal on the source"
echo "SYSTEM STOP MERGES default.krateo_audit_seal" | chq >/dev/null
# c5 is the newest: the seal edit
run_check
check "audit: a seal that no longer matches its rows is chain_broken" "$(line audit '.result + "/" + .reason + "/" + .backup_id')" "failed/chain_broken/c5"
grep -qF ":segment" "$S/run.log" && pass "and the log names the seal and the rule (segment)" || fail "the log does not name the failed rule"
absent_in_log "krateo.audit.status" "the verifier's JSON line is in the output of a failing run" "the verifier's JSON line is not in the output of a failing run either"
check "billing is unaffected" "$(line billing .result)" ok
nopods "chain_broken (seal)"
mcr rm a/bkt/pre/audit/c5/c5/metadata.json >/dev/null && pass "c5's metadata.json is hidden again" || fail "hide c5"
run_check
check "audit: an audit row edited after it was hashed is chain_broken, though every count is right" "$(line audit '.result + "/" + .reason + "/" + .backup_id')" "failed/chain_broken/c4"
has_in_log "status=tampered" && has_in_log "rows:1" && pass "the verifier calls it tampered and names the row check (rows:1)" || fail "tampered in the log"
has_in_log "problem_seals=0" && pass "and the seal chain itself is clean (the stored hashes were not touched): the verifier's own row-hash check caught it" || fail "problem seals in the log"
nopods "chain_broken (row)"
mcr rm a/bkt/pre/audit/c4/c4/metadata.json >/dev/null && pass "c4's metadata.json is hidden again" || fail "hide c4"

# CONTROL 3: a seal deleted from the middle of the chain (seal 2 of 3), the rows and all counts of the others unchanged but the seal table's
echo "CREATE TABLE default.seal_keep AS default.krateo_audit_seal; INSERT INTO default.seal_keep SELECT * FROM default.krateo_audit_seal WHERE seal_seq = 2" | chq >/dev/null
echo "SYSTEM START MERGES default.krateo_audit_seal" | chq >/dev/null
echo "ALTER TABLE default.krateo_audit_seal DELETE WHERE seal_seq = 2 SETTINGS mutations_sync = 2" | chq >/dev/null \
  && [ "$(echo "SELECT count() FROM default.krateo_audit_seal" | chq)" = 2 ] && pass "the source: seal 2 of 3 is deleted" || fail "could not delete the middle seal on the source"
tamper_backup c6 middle-seal
echo "INSERT INTO default.krateo_audit_seal SELECT * FROM default.seal_keep; DROP TABLE default.seal_keep; SYSTEM STOP MERGES default.krateo_audit_seal" | chq >/dev/null
# the metadata of c6 records the count the source has now (2 seals), as the backup chart would, so only the chain can tell
m6=$(jq -c '.tables["default.krateo_audit_seal"].rows_before = 2 | .tables["default.krateo_audit_seal"].rows_after = 2' "$S/meta-audit.json" | jq -c --arg et "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '.chain = "c6" | .id = "c6" | .base = "c6" | .kind = "full" | .end_time = $et')
printf 'INSERT INTO FUNCTION s3(%s, %s, %s, %s) SELECT %s SETTINGS s3_truncate_on_insert = 1;\n' "'$U/audit/c6/c6/metadata.json'" "'@@AK@@'" "'@@SK@@'" "'RawBLOB'" "'$m6'" | chq >/dev/null
run_check
check "audit: a seal deleted from the middle of the chain is chain_broken" "$(line audit '.result + "/" + .reason + "/" + .backup_id')" "failed/chain_broken/c6"
absent_in_log "krateo.audit.status" "the verifier's JSON line is in the output" "and the verifier's JSON line is not in the output"
nopods "chain_broken (middle seal)"
mcr rm a/bkt/pre/audit/c6/c6/metadata.json >/dev/null && pass "c6's metadata.json is hidden again" || fail "hide c6"

step "3h0. the queries for rows without a time, on a real ClickHouse (a planted row with the epoch and one in the future)"
echo "CREATE TABLE default.nt_probe (event_time DateTime) ENGINE = MergeTree ORDER BY event_time; INSERT INTO default.nt_probe VALUES (0), (toDateTime('2026-12-01 10:00:00', 'UTC')), (toDateTime('2026-12-02 10:00:00', 'UTC')), (toDateTime('2036-01-01 00:00:00', 'UTC'))" | chq >/dev/null
check "rows without a time are counted (one planted)" "$(printf 'SELECT countIf(toUnixTimestamp(%s) = 0) FROM %s;\n' event_time default.nt_probe | chq)" 1
check "the oldest value leaves them out (the first of December, not 1970)" "$(printf 'SELECT toUnixTimestamp(minIf(%s, toUnixTimestamp(%s) > 0)) FROM %s;\n' event_time event_time default.nt_probe | chq)" "$(date -u -d '2026-12-01 10:00:00' +%s)"
check "rows beyond a given end are counted (one planted)" "$(printf 'SELECT countIf(toUnixTimestamp(%s) > %s) FROM %s;\n' event_time "$(date -u -d '2026-12-10' +%s)" default.nt_probe | chq)" 1
echo "DROP TABLE default.nt_probe SYNC" | chq >/dev/null

step "3h. time and memory of CHECK TABLE on a larger table (the source ClickHouse, same image)"
# 30 million rows of an audit-shaped table (a time, an id, two strings and a value), merged to a few parts, checked once; the figures come from the
# server's own query log, and are printed, not asserted (except that the check passes).
echo "CREATE TABLE default.size_probe (t DateTime, id UInt64, actor String, action String, payload String) ENGINE = MergeTree ORDER BY (t, id)" | chq >/dev/null
echo "INSERT INTO default.size_probe SELECT now() - number, cityHash64(number), concat('user-', toString(number % 5000)), arrayElement(['create','read','update','delete'], 1 + number % 4), randomPrintableASCII(120) FROM numbers(30000000) SETTINGS max_insert_threads = 4" | chq >/dev/null \
  && pass "30 million rows inserted" || fail "insert of the size probe"
echo "SYSTEM START MERGES default.size_probe; OPTIMIZE TABLE default.size_probe FINAL" | chq >/dev/null 2>&1
echo "SELECT formatReadableSize(sum(bytes_on_disk)), formatReadableSize(sum(data_uncompressed_bytes)), count() FROM system.parts WHERE table = 'size_probe' AND active" | chq | sed 's/^/      | on disk, uncompressed, parts: /'
sleep 3; rss0=$(echo "SELECT formatReadableSize(value) FROM system.asynchronous_metrics WHERE metric = 'MemoryResident'" | chq)
t0=$(date +%s); r=$(echo "CHECK TABLE default.size_probe SETTINGS check_query_single_value_result = 1" | chq); t1=$(date +%s)
check "the larger table passes CHECK TABLE" "$r" 1
sleep 3; rss1=$(echo "SELECT formatReadableSize(value) FROM system.asynchronous_metrics WHERE metric = 'MemoryResident'" | chq)
echo "      | CHECK TABLE of the larger table: $((t1 - t0)) s wall clock, server resident memory before $rss0, after $rss1 (the data was just written: files are warm in the page cache)"
echo "SYSTEM FLUSH LOGS; SELECT query_duration_ms, formatReadableSize(memory_usage), formatReadableSize(read_bytes) FROM system.query_log WHERE type = 'QueryFinish' AND query LIKE 'CHECK TABLE default.size_probe%' ORDER BY event_time DESC LIMIT 1" | chq | sed 's/^/      | query_log (ms, peak memory, read): /'
echo "DROP TABLE default.size_probe SYNC" | chq >/dev/null

step "4. a store that does not answer: the read hits its own limit (30 s)"
h upgrade restore-check "$S/chart" --namespace restore-check-system --reuse-values --set rpoTargetSeconds.audit=7200 \
  --set "sets.audit.store.url=http://10.255.255.1:9000/bkt/pre" > "$S/up.log" 2>&1 || { tail -5 "$S/up.log"; fail "helm upgrade"; }
t0=$(date +%s); run_check; t1=$(date +%s)
check "audit: timeout" "$(line audit '.result + "/" + .reason')" "failed/timeout"
[ $((t1 - t0)) -lt 600 ] && pass "the run ended in $((t1 - t0)) s, not in the minutes ClickHouse would retry for" || fail "the run took $((t1 - t0)) s"
nopods "timeout"
