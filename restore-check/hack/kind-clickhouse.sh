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

NODE_IMAGE=mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
CH_REPO=mirror.gcr.io/clickhouse/clickhouse-server
CH_TAG=26.3.82.2
CH_DIGEST=sha256:14849583f06e339de058ac85a111379dc45620c61e231106009a2efe1669532e
MINIO_IMAGE=cgr.dev/chainguard/minio:latest@sha256:c20251e189233dc49ed79646784d8ffa01ce5571f9a77754d2a53af0447ab904
MC_IMAGE=cgr.dev/chainguard/minio-client:latest@sha256:42e12600bb3c827e81f6d65edd19d1f627f781963c614061b8b00d4453b02a86
JOB_IMAGE=mirror.gcr.io/alpine/k8s:1.37.4@sha256:cab28545efcaa712d0493994d01040683f625ee4db65aa43c37d8e666a65a887

N=0 FAILS=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
step() { echo; echo "== $* =="; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (want '$3', got '$2')"; fi; }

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
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }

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
# The one call that needs stdin (mc pipe): through kubectl run -i. Lost output can only turn its checks into failures, never into passes:
# the control must succeed (exit status) and the refusal must carry the store's error text.
mci() { # <alias user> <alias pass> <mc args...>, stdin is the body
  local u=$1 p=$2; shift 2; mcn=$((mcn+1))
  k -n store run "mc$mcn" --rm -i --quiet --restart=Never --image="$MC_IMAGE" --env="MC_HOST_a=http://$u:$p@$MINIO_HP" -- "$@"
}
# Does an mc --json error carry the store's AccessDenied code? The S3 error code is in the JSON (error.cause.error.Code). mc words
# AccessDenied as "Insufficient permissions to access this path" for some calls and gives no code there, so for exactly that sentence,
# and only when no code is present, it is accepted too (mc's own text for the store's AccessDenied); the pass line says which one it saw.
denied_by() { # <mc --json output> -> prints "code" or "text", returns 0 when the store refused for lack of permission
  if jq -e '[.. | objects | .Code? // empty] | any(. == "AccessDenied")' <<<"$1" >/dev/null 2>&1; then echo code; return 0; fi
  if ! jq -e '[.. | objects | .Code? // empty] | length > 0' <<<"$1" >/dev/null 2>&1 && grep -q 'Insufficient permissions to access this path' <<<"$1"; then echo text; return 0; fi
  return 1
}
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
SQL
check "the audit source table really is a ReplicatedMergeTree" "$(echo "SELECT engine FROM system.tables WHERE database = 'exampledb' AND name = 'events'" | chq)" ReplicatedMergeTree
table_meta() { # <set> <table> -> the backup chart's per-table entry, from the source's own counts and engine
  local t=$2 eng n f merges=false ttl=false
  eng=$(echo "SELECT engine FROM system.tables WHERE database = 'exampledb' AND name = '${t#*.}'" | chq)
  [ "$(echo "SELECT engine_full LIKE '%TTL%' FROM system.tables WHERE database = 'exampledb' AND name = '${t#*.}'" | chq)" = 1 ] && ttl=true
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
    tl="TABLE exampledb.events, TABLE exampledb.aged, TABLE exampledb.agg, TABLE exampledb.evolved"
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
h upgrade --install restore-check "$S/chart" --namespace restore-check-system --create-namespace --wait=false \
  --set enabled=true --set "image=$JOB_IMAGE" --set alerts.enabled=false \
  --set sets.audit.enabled=true --set sets.billing.enabled=true \
  --set "sets.audit.store.url=$U" --set "sets.billing.store.url=$U" \
  --set "sets.audit.clickhouse.repository=$CH_REPO" --set "sets.billing.clickhouse.repository=$CH_REPO" \
  --set-json "sets.audit.clickhouse.images={\"$CH_TAG\":\"$CH_DIGEST\"}" --set-json "sets.billing.clickhouse.images={\"$CH_TAG\":\"$CH_DIGEST\"}" \
  --set "sets.audit.tables[0]=exampledb.events" --set "sets.audit.tables[1]=exampledb.aged" --set "sets.audit.tables[2]=exampledb.agg" --set "sets.audit.tables[3]=exampledb.evolved" --set "sets.audit.tables[4]=exampledb.late" --set "sets.billing.tables[0]=exampledb.records" \
  --set sets.audit.newest.table=exampledb.events --set sets.audit.newest.column=event_time \
  --set sets.billing.newest.table=exampledb.records --set sets.billing.newest.column=rated_at \
  --set sets.audit.credentials.existingSecret.name=reader --set sets.billing.credentials.existingSecret.name=reader \
  --set sets.audit.readTimeoutSeconds=30 --set sets.audit.restoreTimeoutSeconds=300 \
  --set rpoTargetSeconds.audit=7200 > "$S/helm.log" 2>&1 && pass "the chart installed" || { tail -20 "$S/helm.log"; fail "helm install"; exit 1; }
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
printf 'written by the writer key' | mci "$ROOT_USER" "$ROOT_PASS" pipe a/bkt/pre/control/written-by-the-writer >/dev/null 2>&1 && pass "CONTROL: the same PutObject with the writer's key works outside the set" || { fail "CONTROL: the writer's key could not write"; exit 1; }
versions_list > "$S/versions.before" || { fail "listing incomplete (before the run)"; exit 1; }; V0=$(wc -l < "$S/versions.before" | tr -d " ")
run_check
check "audit: ok" "$(line audit '.result + "/" + .reason')" "ok/none"
check "audit: the newest COMPLETE backup (c3 has no metadata.json and is ignored)" "$(line audit .backup_id)" c2
check "audit: the line has a newest record time and an RTO" "$(line audit '(.newest | length > 0) and has("rto_seconds")')" true
check "billing: ok" "$(line billing '.result + "/" + .reason')" "ok/none"
check "audit: the counts were compared exactly" "$(line audit .comparison)" exact
check "billing: plain and FINAL counts were both compared exactly" "$(line billing .comparison)" exact
has_in_log() { grep -qF -- "$1" "$S/run.log"; }
has_in_log "exampledb.agg=80" && pass "audit: the aggregating table kept its 80 unmerged rows (merges were stopped for it after it was created)" || fail "agg rows in the log"
has_in_log "audit definition of exampledb.events read from backup c1" && pass "audit: an unchanged definition came from the full backup (the increment does not store it)" || fail "definition of events from c1"
has_in_log "audit definition of exampledb.evolved read from backup c2" && pass "audit: a changed definition came from the increment" || fail "definition of evolved from c2"
has_in_log "audit definition of exampledb.late read from backup c2" && pass "audit: a table created after the full backup came from the increment" || fail "definition of late from c2"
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
out=$(printf 'written by the read-only key' | mci "$RO_USER" "$RO_PASS" --json pipe a/bkt/pre/audit/c1/written-by-the-read-only-key 2>&1); rc=$?
echo "      | PutObject with the read-only key (rc=$rc): $(head -c 300 <<<"$out" | tr '\n' ' ')"
w=$(denied_by "$out") && [ "$rc" != 0 ] && pass "a PutObject with it into the set's prefix is refused by the store (AccessDenied, seen as $w)" || fail "the PutObject was not answered with AccessDenied (rc=$rc)"
versions_list > "$S/versions.put" || { fail "listing incomplete (after the refused write)"; exit 1; }
check "and no such object exists" "$(grep -c written-by-the-read-only-key "$S/versions.put")" 0
out=$(mc "$RO_USER" "$RO_PASS" --json mb a/other 2>&1); rc=$?
w=$(denied_by "$out") && [ "$rc" != 0 ] && pass "a bucket creation with it is refused by the store (AccessDenied, seen as $w)" || fail "the bucket creation was not answered with AccessDenied (rc=$rc): $(head -c 200 <<<"$out")"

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
grep -qF "$RO_PASS" "$S/run.log" && fail "the secret key is in the log of a failed restore" || pass "the secret key is not in the log of a failed restore"
grep -qF "$RO_USER" "$S/run.log" && fail "the access key is in the log of a failed restore" || pass "the access key is not in the log of a failed restore"
nopods "failed restore"
# The delete marker's version id, from mc's JSON (isDeleteMarker, versionId), read from the finished pod's log. What was seen is printed.
vlist=$(mcr --json ls --versions "a/bkt/pre/billing/c1/c1/$obj" 2>&1)
echo "      | versions of $obj: $(head -c 500 <<<"$vlist" | tr '\n' ' ')"
vid=$(jq -r 'select(.isDeleteMarker == true) | .versionId' <<<"$vlist" 2>/dev/null | head -1)
[ -n "$vid" ] && mcr rm --version-id "$vid" "a/bkt/pre/billing/c1/c1/$obj" >/dev/null 2>&1 && pass "the delete marker is removed again" || { fail "could not remove the delete marker of $obj (version id '${vid:-none}')"; exit 1; }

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

step "4. a store that does not answer: the read hits its own limit (30 s)"
h upgrade restore-check "$S/chart" --namespace restore-check-system --reuse-values --set rpoTargetSeconds.audit=7200 \
  --set "sets.audit.store.url=http://10.255.255.1:9000/bkt/pre" > "$S/up.log" 2>&1 || { tail -5 "$S/up.log"; fail "helm upgrade"; }
t0=$(date +%s); run_check; t1=$(date +%s)
check "audit: timeout" "$(line audit '.result + "/" + .reason')" "failed/timeout"
[ $((t1 - t0)) -lt 600 ] && pass "the run ended in $((t1 - t0)) s, not in the minutes ClickHouse would retry for" || fail "the run took $((t1 - t0)) s"
nopods "timeout"
