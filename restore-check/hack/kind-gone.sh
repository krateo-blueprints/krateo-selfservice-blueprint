#!/usr/bin/env bash
# The whole cluster is gone: restore the data from the store that lives OUTSIDE it, into a new empty cluster, with a key issued anew.
# Two disposable kind clusters, A and B, and ONE S3 store (MinIO, a plain docker container on the kind network) that belongs to neither.
#
#   usage: SCRATCH=<empty dir for the kubeconfigs> bash hack/kind-gone.sh
#
# What happens, in this order (the runbook it proves is restore-without-old-cluster):
#   A  makes the backup into the outside store: a PostgreSQL database through CloudNativePG + plugin-barman-cloud (a base backup,
#      then more rows that only the archived WAL carries). The expected state (counts, a hash of every row) is recorded from A itself.
#   A  is deleted completely (kind delete, and the test proves that nothing of it answers any more). The store keeps its data.
#   B  starts EMPTY (the test proves that: no namespaces beyond the defaults, no operators). The operators are installed at the
#      pinned versions. The store's owner issues a NEW read-only key, and it is piped into B (as the in-cluster secret store does:
#      namespace platform-secrets), never printed. Nothing in B writes to the bucket (no archiving, no backup job).
#   B  restores the PostgreSQL database by a recovery Cluster from the store (the image's major version is read from backup.info).
#      Counts and a hash of every row must equal A's.
#   The old key is shown to work, is then deleted by the owner and is refused; the new one still works; the bucket is exactly what
#   it was when A was deleted (the restore wrote nothing).
#
# Not covered yet: the ClickHouse sets (audit, billing). The platform restores them with Keeper, table by table, before the writers
# start; that part waits for a tested recipe. Also not proven: the store is MinIO, not the provider's own; the bucket is not
# object-locked; the in-cluster store is a plain Secret in platform-secrets, and the copy into the consuming namespace stands in
# for the ExternalSecret (External Secrets is not installed).
#
# Every kubectl call names --kubeconfig and --context; the default kubeconfig is never read or written. Every credential is a random
# one made for these throwaway clusters, held in memory, in environment variables and in cluster Secrets; none is printed.
set -uo pipefail
: "${SCRATCH:?an empty scratch directory for the kubeconfigs}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
HACK=$HERE/hack
. "$HACK/lib.sh"
. "$HACK/denied-by.sh"
NAME_A=${NAME_A:-rc-gone-a}; NAME_B=${NAME_B:-rc-gone-b}; MINIO=${MINIO:-rc-gone-minio}; NET=kind
use() { KC="$SCRATCH/kubeconfig-$1"; CTX="kind-$([ "$1" = a ] && echo "$NAME_A" || echo "$NAME_B")"; }
k() { kubectl --kubeconfig "$KC" --context "$CTX" "$@"; }
use a

cleanup() {
  rc=$?
  echo; echo "== delete everything this script made =="
  kind delete cluster --name "$NAME_A" 2>&1 | tail -1
  kind delete cluster --name "$NAME_B" 2>&1 | tail -1
  docker rm -f "$MINIO" >/dev/null 2>&1
  if kind get clusters 2>/dev/null | grep -qxE "$NAME_A|$NAME_B" || docker ps -a --format '{{.Names}}' | grep -qE "^($NAME_A|$NAME_B|$MINIO)(-|$)"; then
    echo "FAIL  something of this run still exists"; rc=1
  else echo "PASS  both clusters and the store are gone"; fi
  [ "$FAILS" = 0 ] || rc=1
  echo; echo "$N checks, $FAILS failed"
  exit "$rc"
}
trap cleanup EXIT
for t in kind kubectl jq yq curl openssl docker; do command -v "$t" >/dev/null || { echo "need $t"; exit 2; }; done
S=$(mktemp -d); chmod 755 "$S"   # the mc containers run as another user and read the policy file from it
rand() { openssl rand -hex 12; }
# the writer (the store's root: it writes the backups), and two read-only users: the old key, and the one issued anew
ROOT_USER=root$(rand); ROOT_PASS=$(rand)
AK1=old$(rand); SK1=$(rand)
AK2=new$(rand); SK2=$(rand)
export ROOT_USER ROOT_PASS

step "cluster A"
kind create cluster --name "$NAME_A" --kubeconfig "$SCRATCH/kubeconfig-a" --image "$NODE_IMAGE" --wait 180s > "$S/kind-a.log" 2>&1 || { tail -5 "$S/kind-a.log"; exit 1; }
pass "cluster A is up"

step "the store: MinIO as a docker container on the kind network, outside both clusters"
MINIO_ROOT_USER=$ROOT_USER MINIO_ROOT_PASSWORD=$ROOT_PASS docker run -d --name "$MINIO" --network "$NET" --tmpfs /data:rw,mode=1777 -e MINIO_ROOT_USER -e MINIO_ROOT_PASSWORD "$MINIO_IMAGE" server /data --address :9000 >/dev/null || { fail "MinIO container"; exit 1; }
MIP=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$NET\").IPAddress}}" "$MINIO")
[ -n "$MIP" ] || { fail "MinIO has no address on the $NET network"; exit 1; }
EP=http://$MIP:9000
cat > "$S/policy.json" <<'JSON'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:ListBucket","s3:GetBucketLocation"],"Resource":["arn:aws:s3:::bkt"]},{"Effect":"Allow","Action":["s3:GetObject"],"Resource":["arn:aws:s3:::bkt/*"]}]}
JSON
mcx() { # <user> <password> <mc args...>: mc in a plain container on the same network; the key goes by environment, never by argument
  local u=$1 p=$2; shift 2
  MC_HOST_a="http://$u:$p@$MIP:9000" docker run --rm --network "$NET" -e MC_HOST_a -v "$S:/pol:ro" "$MC_IMAGE" "$@"
}
mcr() { mcx "$ROOT_USER" "$ROOT_PASS" "$@"; }
waitFor 60 mcr ls a || { fail "mc cannot reach the store"; docker logs --tail 15 "$MINIO" 2>&1 | sed 's/^/      | /'; mcr ls a 2>&1 | head -5 | sed 's/^/      | /'; exit 1; }
mcr mb a/bkt >/dev/null && pass "bucket created" || fail "mb"
mcr admin policy create a listread /pol/policy.json >/dev/null && pass "the list-and-read policy exists" || { fail "policy create"; exit 1; }
mcr admin user add a "$AK1" "$SK1" >/dev/null && mcr admin policy attach a listread --user "$AK1" >/dev/null && pass "the old read-only user exists (it is the one A knew)" || { fail "old reader"; exit 1; }
listing() { mcr ls --recursive --json a/bkt | jq -r '[.key, (.size|tostring)] | join(" ")' | sort; }

step "cluster A: the operators"
install_operators

step "cluster A: PostgreSQL archives to the store; a base backup; more rows after it; the WAL archived"
k create ns src >/dev/null
k -n src create secret generic s3-rw --from-literal=ACCESS_KEY_ID="$ROOT_USER" --from-literal=ACCESS_SECRET_KEY="$ROOT_PASS" >/dev/null
k -n src create secret generic app-creds --type=kubernetes.io/basic-auth --from-literal=username=app --from-literal=password="$(openssl rand -hex 16)" >/dev/null
k apply -f - >/dev/null <<EOF
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata: {name: src-store, namespace: src}
spec:
  configuration:
    destinationPath: s3://bkt/keycloak
    endpointURL: $EP
    s3AddressingStyle: path
    s3Credentials:
      accessKeyId: {name: s3-rw, key: ACCESS_KEY_ID}
      secretAccessKey: {name: s3-rw, key: ACCESS_SECRET_KEY}
---
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: src, namespace: src}
spec:
  instances: 1
  imageName: $PG_IMAGE
  storage: {size: 1Gi}
  bootstrap:
    initdb: {database: app, owner: app, secret: {name: app-creds}}
  plugins:
    - name: barman-cloud.cloudnative-pg.io
      isWALArchiver: true
      parameters: {barmanObjectName: src-store}
EOF
ready() { # <ns> <kind/name> : a CNPG Cluster is healthy
  [ "$(k -n "$1" get "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
psqlx() { # <ns> <pod> <db> <sql>
  k -n "$1" exec -i "$2" -c postgres -- psql -X -At -v ON_ERROR_STOP=1 -U postgres -d "$3" -c "$4"; }
waitFor 150 ready src cluster/src || { fail "source Cluster not Ready"; k -n src get cluster src -o yaml | tail -30; exit 1; }
pass "the source Cluster is Ready and archiving to the outside store"
psqlx src src-1 app "
create table realm (id serial primary key, name text, created timestamptz default clock_timestamp());
create table user_entity (id serial primary key, name text, created timestamptz default clock_timestamp());
create table client (id serial primary key, name text, created timestamptz default clock_timestamp());
insert into realm (name) values ('master');
insert into user_entity (name) select 'user-' || g from generate_series(1, 5) g;
insert into client (name) select 'client-' || g from generate_series(1, 3) g;" >/dev/null && pass "schema and first rows written" || { fail "first rows"; exit 1; }
k apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {name: base1, namespace: src}
spec:
  method: plugin
  cluster: {name: src}
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
EOF
bk_done() { [ "$(k -n src get backup base1 -o jsonpath='{.status.phase}' 2>/dev/null)" = completed ]; }
waitFor 150 bk_done || { fail "base backup did not complete"; k -n src get backup base1 -o yaml | tail -20; exit 1; }
pass "a base backup completed"
# rows AFTER the base backup: only the archived WAL carries them, so a restore that has them proves WAL replay
for i in $(seq 1 20); do psqlx src src-1 app "insert into user_entity (name) values ('late-$i')" >/dev/null; done
psqlx src src-1 app "insert into client (name) values ('late-client')" >/dev/null
sleep 2
WAL=$(psqlx src src-1 app "select pg_walfile_name(pg_switch_wal())")
archived() { local last; last=$(psqlx src src-1 postgres "select last_archived_wal from pg_stat_archiver" 2>/dev/null); [[ "$last" > "$WAL" || "$last" == "$WAL" ]]; }
waitFor 90 archived || { fail "the WAL $WAL was not archived"; exit 1; }
pass "the WAL that carries the late rows ($WAL) is archived"
pgstate() { # <ns> <pod>: one line per table: name|count|md5 of every row (id, name, created)
  local t; for t in realm user_entity client; do
    psqlx "$1" "$2" app "select '$t', count(*), md5(coalesce(string_agg(id::text || '|' || name || '|' || created::text, ',' order by id), '')) from $t"; done; }
pgstate src src-1 > "$S/pg-expected.txt"
check "A's database holds the expected row counts (the control: a restore of nothing would not match)" "$(cut -d'|' -f1,2 "$S/pg-expected.txt" | tr '\n' ' ')" "realm|1 user_entity|25 client|4 "

[ -n "$(mcr ls a/bkt/keycloak/ 2>/dev/null)" ] && pass "the store holds the database's backup" || fail "the store holds nothing for the database"

step "cluster A is deleted completely"
kind delete cluster --name "$NAME_A" > "$S/kind-del-a.log" 2>&1 && pass "kind delete cluster A" || fail "kind delete A"
check "A is not in the list of clusters" "$(kind get clusters 2>/dev/null | grep -cx "$NAME_A")" "0"
check "no container of A is left" "$(docker ps -a --format '{{.Names}}' | grep -c "^$NAME_A-")" "0"
kubectl --kubeconfig "$SCRATCH/kubeconfig-a" --context "kind-$NAME_A" get ns >/dev/null 2>&1 && fail "something still answers as A" || pass "nothing answers as A any more"
rm -f "$SCRATCH/kubeconfig-a"
listing > "$S/bucket-after-gone.txt"
[ "$(wc -l < "$S/bucket-after-gone.txt" | tr -d ' ')" -gt 3 ] && pass "the store still holds its data ($(wc -l < "$S/bucket-after-gone.txt" | tr -d ' ') objects)" || fail "the store lost its data"

step "cluster B starts empty"
use b
kind create cluster --name "$NAME_B" --kubeconfig "$KC" --image "$NODE_IMAGE" --wait 180s > "$S/kind-b.log" 2>&1 || { tail -5 "$S/kind-b.log"; exit 1; }
check "B's namespaces are the defaults and nothing else" "$(k get ns -o name | sed 's#namespace/##' | sort | tr '\n' ' ')" "default kube-node-lease kube-public kube-system local-path-storage "
check "B has no CloudNativePG kinds" "$(k get crd -o name | grep -c cnpg.io)" "0"
install_operators

step "the store's owner issues a NEW read-only key; it is piped into B and never shown"
mcr admin user add a "$AK2" "$SK2" >/dev/null && mcr admin policy attach a listread --user "$AK2" >/dev/null && pass "the new read-only user exists" || { fail "new reader"; exit 1; }
k create ns platform-secrets >/dev/null
AK=$AK2 SK=$SK2 jq -n '{apiVersion:"v1",kind:"Secret",metadata:{name:"krateo-restore-reader-s3",namespace:"platform-secrets"},type:"Opaque",stringData:{"access-key-id":env.AK,"secret-access-key":env.SK}}' \
  | k apply -f - >/dev/null && pass "the key is in platform-secrets, piped from the issuing side" || fail "pipe the key"
# stands in for the ExternalSecret: the consuming namespace gets the two values under the names its consumer reads
reader_into() { # <namespace> <secret name> <access key name> <secret key name>
  k -n platform-secrets get secret krateo-restore-reader-s3 -o json \
    | jq --arg ns "$1" --arg n "$2" --arg a "$3" --arg s "$4" '{apiVersion:"v1",kind:"Secret",metadata:{name:$n,namespace:$ns},stringData:{($a):(.data["access-key-id"]|@base64d),($s):(.data["secret-access-key"]|@base64d)}}' \
    | k apply -f - >/dev/null; }
k create ns kc >/dev/null; k create ns ch >/dev/null
reader_into kc reader ACCESS_KEY_ID ACCESS_SECRET_KEY && reader_into ch reader ak sk && pass "the consuming namespaces have it" || fail "reader_into"
# the key is what the owner issued, and it is only a reader
check "the new key lists the store" "$(mcx "$AK2" "$SK2" ls a/bkt/ >/dev/null 2>&1; echo $?)" "0"
out=$(mcx "$AK2" "$SK2" --json cp /etc/hosts a/bkt/rd-probe 2>&1); rc=$?
w=$(denied_by "$out") && [ "$rc" != 0 ] && pass "a write with the new key is refused (seen as $w)" || fail "the new key could write or failed otherwise (rc=$rc)"

step "B restores the sign-in database from the store (recovery Cluster, nothing archives)"
BI=$(mcr find a/bkt/keycloak/src/base --name backup.info 2>/dev/null | head -1 | tr -d '\r')
[ -n "$BI" ] && pass "the old database's backup.info is in the store" || { fail "no backup.info under keycloak/src/base"; exit 1; }
ver=$(mcr cat "$BI" 2>/dev/null | grep -E '^version=' | head -1 | tr -d '\r')
ev "backup.info $ver; the recovery image is $PG_IMAGE"
case "$ver" in version=17*) pass "backup.info names PostgreSQL 17, the major of the recovery image" ;; *) fail "backup.info version line is '$ver'" ;; esac
k apply -f - >/dev/null <<EOF
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata: {name: origin-store, namespace: kc}
spec:
  configuration:
    destinationPath: s3://bkt/keycloak
    endpointURL: $EP
    s3AddressingStyle: path
    s3Credentials:
      accessKeyId: {name: reader, key: ACCESS_KEY_ID}
      secretAccessKey: {name: reader, key: ACCESS_SECRET_KEY}
---
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: restored, namespace: kc}
spec:
  instances: 1
  imageName: $PG_IMAGE
  storage: {size: 1Gi}
  bootstrap:
    recovery:
      source: origin
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters: {barmanObjectName: origin-store, serverName: src}
EOF
waitFor 200 ready kc cluster/restored || { fail "the restored Cluster is not Ready"; k -n kc get cluster restored -o yaml | tail -30; exit 1; }
pass "the restored Cluster is Ready"
pgstate kc restored-1 > "$S/pg-restored.txt"
check "the restored database equals A's: every table, count and hash of every row (the late rows came from the WAL)" "$(cat "$S/pg-restored.txt")" "$(cat "$S/pg-expected.txt")"

step "afterwards: the old key is deleted by the owner and refused; the new one works; the restore wrote nothing"
check "the old key works right before the owner deletes it (the control for the refusal below)" "$(mcx "$AK1" "$SK1" ls a/bkt/ >/dev/null 2>&1; echo $?)" "0"
mcr admin user remove a "$AK1" >/dev/null && pass "the owner deleted the old key" || fail "remove old user"
for _ in 1 2 3 4 5; do out=$(mcx "$AK1" "$SK1" --json ls a/bkt/ 2>&1); rc=$?; [ "$rc" != 0 ] && break; sleep 3; done
[ "$rc" != 0 ] && ! grep -q '"key"' <<<"$out" && pass "the old key is refused" || fail "the old key still works (rc=$rc)"
check "the new key still lists the store (the control for the refusal above)" "$(mcx "$AK2" "$SK2" ls a/bkt/ >/dev/null 2>&1; echo $?)" "0"
listing > "$S/bucket-end.txt"
if diff -q "$S/bucket-after-gone.txt" "$S/bucket-end.txt" >/dev/null; then pass "the store holds exactly what it held when A was deleted (names and sizes)"; else fail "the store changed during the restore"; diff "$S/bucket-after-gone.txt" "$S/bucket-end.txt" | head -10; fi
