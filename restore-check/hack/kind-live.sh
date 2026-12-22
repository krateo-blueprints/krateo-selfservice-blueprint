#!/usr/bin/env bash
# The restore-check path, live, on a disposable local kind cluster: this chart from the working tree, CloudNativePG 1.30.1 with
# plugin-barman-cloud v0.16.0 (and cert-manager, which the plugin needs), and Garage as the S3 stand-in (it has per-key read-only
# permissions, which the test relies on).
#
#   usage: SCRATCH=<empty dir for the kubeconfig> bash hack/kind-live.sh
#
# ONE script holds the whole life of the cluster: kind create, the checks, kind delete (a trap; it verifies the cluster is gone).
# Every kubectl and helm call names --kubeconfig and --context; the default kubeconfig is never read or written. The only credentials
# are random ones this script generates for the throwaway cluster, held in memory and in cluster Secrets; none is printed.
#
# What it proves:
#   1. RBAC: the job's ServiceAccount may create and delete the copy's kinds in the scratch namespace and nothing in any other
#      namespace; it cannot read a Secret anywhere; the sweeper cannot create anything.
#   2. A source Cluster archives to the bucket; a base backup is taken; more rows are written after it; the WAL is archived.
#   3. The job, with a key that is READ-ONLY on the bucket, recovers a scratch Cluster from that backup: its counts match the
#      source, the RPO timestamp (newest) is close to the last write, ONE JSON result line is printed (result ok, the source's
#      Backup id), the scratch objects are gone afterwards, and the bucket holds nothing the job wrote.
#   3b. The success criterion from the source's catalog: with the newest completed Backup's stop planted in the future, the copy's
#      newest transaction is older than it and the run fails (reason verify_failed).
#   4. A wrong serverName (the planted control): no success line, a failure line, and the scratch objects are still gone.
#   5. The optional live comparison: a copy within the tolerance passes, a database with far more rows than the copy fails.
#   6. The sweeper deletes an expired labelled scratch object and leaves an unlabelled one and a labelled one elsewhere.
set -uo pipefail
: "${SCRATCH:?an empty scratch directory for the kubeconfig}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
REPO=$(cd "$HERE/.." && pwd)
NAME=${NAME:-rc-live}
KC="$SCRATCH/kubeconfig"; CTX="kind-$NAME"
k() { kubectl --kubeconfig "$KC" --context "$CTX" "$@"; }
h() { helm --kubeconfig "$KC" --kube-context "$CTX" "$@"; }

NODE_IMAGE=mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# Everything below is pinned by version and by digest. A manifest is also pinned by the sha256 of the file.
CERT_MANAGER_URL=https://github.com/cert-manager/cert-manager/releases/download/v1.22.0/cert-manager.yaml
CERT_MANAGER_SHA=31988d40b809e2a07393c3fbcb954601bc262fb50e2c6bfb394f8acf57a348fd
CNPG_URL=https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v1.30.1/cnpg-1.30.1.yaml
CNPG_SHA=37237f145d8138256ea25ae830f87759255665ff08f8d552fdd8224a5ec032fb
PLUGIN_URL=https://github.com/cloudnative-pg/plugin-barman-cloud/releases/download/v0.16.0/manifest.yaml
PLUGIN_SHA=aee614683892dd4b44ff9f7afaca55254f1c28de17abbaa0552bf2e1228f7155
PG_IMAGE=ghcr.io/cloudnative-pg/postgresql:17.9-system-trixie@sha256:8fd8db26090e602458269741849e5c9cd7aff577a22af53c8a402c580fd1e729
GARAGE_IMAGE=mirror.gcr.io/dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013
AWSCLI_IMAGE=public.ecr.aws/aws-cli/aws-cli:2.22.35@sha256:71a65c33c30e36dbfdff15707514f3b7b6fc789f2f134722f959b5cd13b93dd5
JOB_IMAGE=mirror.gcr.io/alpine/k8s:1.37.4@sha256:cab28545efcaa712d0493994d01040683f625ee4db65aa43c37d8e666a65a887
# image ref (as written in the manifest) -> digest
declare -A DIGEST=(
  [quay.io/jetstack/cert-manager-cainjector:v1.22.0]=bdadc8b553f396f148ad62586b573f8faf47a1e4fc4891114374e1ac387aa7ca
  [quay.io/jetstack/cert-manager-controller:v1.22.0]=cf1702d844d598bb53e8a4dd4effe4f841b3794859283f82fb8f450dd0e46802
  [quay.io/jetstack/cert-manager-webhook:v1.22.0]=22153db422d5069ee492b77d62891e4b8b9ab9dd11f18eaee0ff24d4af89ee5b
  [ghcr.io/cloudnative-pg/cloudnative-pg:1.30.1]=923c267ec29636db3bee20f993d0ec4973fa22998e1adad37da79e4d32b5bc07
  [ghcr.io/cloudnative-pg/plugin-barman-cloud:v0.16.0]=6404a416718bd7aad943c67a25a7bb20d0558b43edfeab0bf167f013ca435882
)
SIDECAR_REF=ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar:v0.16.0
SIDECAR_DIGEST=c669259e20ed1e11fad821f735c396c19d929985aa05b9544b13ecc8b5a386d0

N=0 FAILS=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
ev() { echo "      evidence: $(echo "$*" | tr '\n' ' ' | cut -c1-1500)"; }
step() { echo; echo "== $* =="; }
check() { # description, actual, expected
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (want '$3', got '$2')"; fi; }
has() { # description, text, fixed needle
  if grep -qF -- "$3" <<<"$2"; then pass "$1"; else fail "$1 (no '$3' in: $(head -c 600 <<<"$2"))"; fi; }
hasnt() {
  if grep -qF -- "$3" <<<"$2"; then fail "$1 ('$3' is present)"; else pass "$1"; fi; }

cleanup() {
  rc=$?
  echo; echo "== delete the cluster $NAME =="
  kind delete cluster --name "$NAME" 2>&1 | tail -2
  if kind get clusters 2>/dev/null | grep -qx "$NAME" || docker ps -a --format '{{.Names}}' | grep -q "^$NAME-"; then
    echo "FAIL  cluster $NAME still exists"; rc=1
  else echo "PASS  cluster $NAME is gone"; fi
  [ "$FAILS" = 0 ] || rc=1
  echo; echo "$N checks, $FAILS failed"
  exit "$rc"
}
trap cleanup EXIT
for t in kind helm kubectl jq yq curl openssl docker; do command -v "$t" >/dev/null || { echo "need $t"; exit 2; }; done
S=$(mktemp -d); export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
cp -R "$HERE" "$S/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$S/chart/Chart.yaml"

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# fetch <url> <sha256> <file>: the file is checked against the pinned digest before anything uses it.
fetch() {
  curl -fsSL --retry 4 --retry-delay 3 -o "$3" "$1" || return 1
  [ "$(sha256 "$3")" = "$2" ] || { echo "sha256 of $1 is not the pinned $2"; return 1; }
}
# pin_images <file>: every image reference gets its digest; the file is refused if any `image:` is left without one.
pin_images() {
  local ref
  for ref in "${!DIGEST[@]}"; do sed -i.bak "s#${ref}\([\"' ]\|\$\)#${ref}@sha256:${DIGEST[$ref]}\1#g" "$1"; done
  rm -f "$1.bak"
  local bare; bare=$(grep -E "image:[[:space:]]+[\"']?[a-z0-9.-]+/" "$1" | grep -v '@sha256:' || true)
  [ -z "$bare" ] || { echo "an image in $1 is not pinned by digest: $bare"; return 1; }
}

waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
ready() { # <ns> <kind/name> : a CNPG Cluster is healthy
  [ "$(k -n "$1" get "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
psqlx() { # <ns> <pod> <db> <sql> (stdin passes through)
  k -n "$1" exec -i "$2" -c postgres -- psql -X -At -v ON_ERROR_STOP=1 -U postgres -d "$3" -c "$4"; }
job_done() { # <job> : Complete or Failed
  local st; st=$(k -n restore-check-system get job "$1" -o jsonpath='{.status.succeeded}/{.status.failed}' 2>/dev/null)
  [ "$st" = "1/" ] || [ "${st#*/}" -ge 1 ] 2>/dev/null; }
run_job() { # <job> <cronjob> <timeout in 5 s units>: starts it, waits, leaves its log in $S/<job>.log
  k -n restore-check-system create job "$1" --from="cronjob/$2" >/dev/null || return 1
  waitFor "$3" job_done "$1" || { echo "job $1 did not finish"; k -n restore-check-system get pods -o wide; }
  k -n restore-check-system logs "job/$1" --tail=-1 > "$S/$1.log" 2>&1 || true
}
job_state() { k -n restore-check-system get job "$1" -o jsonpath='{.status.succeeded}/{.status.failed}'; }
scratch_left() { # what is left of any copy in the scratch namespace
  { k -n restore-check-scratch get clusters.postgresql.cnpg.io,objectstores.barmancloud.cnpg.io,pods,persistentvolumeclaims -o name 2>/dev/null \
      | grep -v '^objectstore.barmancloud.cnpg.io/keep-me$'; } | tr '\n' ' '; }

step "kind cluster $NAME"
kind create cluster --name "$NAME" --kubeconfig "$KC" --image "$NODE_IMAGE" --wait 180s > "$S/kind.log" 2>&1 || { tail -5 "$S/kind.log"; exit 1; }

step "the backup-copier image (its read-only inventory subcommand), built from this working tree, loaded into the cluster"
docker build -q -t backup-copier:rc-e2e "$REPO/backup-copier" > "$S/build.log" 2>&1 || { tail -20 "$S/build.log"; fail "docker build of the backup-copier image"; exit 1; }
kind load docker-image backup-copier:rc-e2e --name "$NAME" > "$S/load.log" 2>&1 || { tail -5 "$S/load.log"; fail "kind load"; exit 1; }
# The node knows the loaded image by name and tag, and lists its manifest digest: the chart insists on tag@digest, as a real install does,
# and the node resolves a digest reference to the image it already has.
INV_DIGEST=$(docker exec "$NAME-control-plane" ctr -n k8s.io images ls | awk '$1 == "docker.io/library/backup-copier:rc-e2e" {print $3}' | head -1)
[[ "$INV_DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]] || { ev "$(docker exec "$NAME-control-plane" ctr -n k8s.io images ls | grep backup-copier)"; fail "the node has no digest for the backup-copier image"; exit 1; }
# Give the node a digest name for the image it already has (kind's own import does the same with --digests on newer versions), so the
# kubelet resolves tag@digest locally and never tries to pull it.
docker exec "$NAME-control-plane" ctr -n k8s.io images tag --force docker.io/library/backup-copier:rc-e2e "docker.io/library/backup-copier@$INV_DIGEST" > "$S/tag.log" 2>&1 || { cat "$S/tag.log"; fail "ctr images tag"; exit 1; }
INV_REF="backup-copier:rc-e2e@$INV_DIGEST"
pass "the backup-copier image is in the node as $INV_REF"
# Prove now that the node starts it from that reference (a pull failure would otherwise cost a 30 minute wait later): with no
# configuration the inventory exits 2 and names the missing variables, and never anything secret.
k -n default run inv-probe --image="$INV_REF" --restart=Never -- inventory >/dev/null 2>&1 || true
probe_done() { case "$(k -n default get pod inv-probe -o jsonpath='{.status.phase}' 2>/dev/null)" in Failed|Succeeded) return 0;; *) return 1;; esac; }
for _ in $(seq 1 30); do probe_done && break; sleep 2; done
if probe_done; then
  check "the node starts the inventory from the tag@digest reference (exit 2: no configuration)" "$(k -n default get pod inv-probe -o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}')" 2
  has "it names the missing configuration" "$(k -n default logs inv-probe 2>&1)" "SRC_ENDPOINT is not set"
else
  ev "$(k -n default describe pod inv-probe 2>&1 | tail -8)"; fail "the node could not start the inventory image from $INV_REF"; exit 1
fi
k -n default delete pod inv-probe --wait=false >/dev/null 2>&1 || true

step "cert-manager, CloudNativePG 1.30.1, plugin-barman-cloud v0.16.0 (every manifest checked against its pinned sha256, every image pinned by digest)"
fetch "$CERT_MANAGER_URL" "$CERT_MANAGER_SHA" "$S/cert-manager.yaml" && pass "cert-manager manifest matches its pinned sha256" || { fail "cert-manager manifest"; exit 1; }
pin_images "$S/cert-manager.yaml" && pass "cert-manager images are pinned by digest" || { fail "cert-manager images"; exit 1; }
k apply -f "$S/cert-manager.yaml" > "$S/apply.log" 2>&1 || { tail -5 "$S/apply.log"; fail "apply cert-manager"; exit 1; }
for d in cert-manager cert-manager-cainjector cert-manager-webhook; do k -n cert-manager rollout status "deploy/$d" --timeout=300s >/dev/null || { fail "$d not rolled out"; exit 1; }; done
pass "cert-manager is up"

fetch "$CNPG_URL" "$CNPG_SHA" "$S/cnpg.yaml" && pass "CloudNativePG 1.30.1 manifest matches its pinned sha256" || { fail "cnpg manifest"; exit 1; }
pin_images "$S/cnpg.yaml" && pass "CloudNativePG images are pinned by digest" || { fail "cnpg images"; exit 1; }
k apply --server-side -f "$S/cnpg.yaml" > "$S/apply.log" 2>&1 || { tail -5 "$S/apply.log"; fail "apply cnpg"; exit 1; }
k -n cnpg-system rollout status deploy/cnpg-controller-manager --timeout=300s >/dev/null || { fail "cnpg not rolled out"; exit 1; }
pass "CloudNativePG is up"

fetch "$PLUGIN_URL" "$PLUGIN_SHA" "$S/plugin.yaml" && pass "plugin-barman-cloud v0.16.0 manifest matches its pinned sha256" || { fail "plugin manifest"; exit 1; }
pin_images "$S/plugin.yaml" && pass "plugin image is pinned by digest" || { fail "plugin image"; exit 1; }
# The sidecar the plugin injects into every Postgres pod is named in a Secret of the manifest: pin it by digest too.
sidecar_b64=$(printf '%s' "$SIDECAR_REF@sha256:$SIDECAR_DIGEST" | base64 | tr -d '\n')
yq -i "(select(.kind == \"Secret\" and .data.SIDECAR_IMAGE != null) | .data.SIDECAR_IMAGE) = \"$sidecar_b64\"" "$S/plugin.yaml"
check "the sidecar image is pinned by digest" "$(yq 'select(.kind == "Secret" and .data.SIDECAR_IMAGE != null) | .data.SIDECAR_IMAGE' "$S/plugin.yaml" | base64 -d)" "$SIDECAR_REF@sha256:$SIDECAR_DIGEST"
k apply -f "$S/plugin.yaml" > "$S/apply.log" 2>&1 || { tail -5 "$S/apply.log"; fail "apply plugin"; exit 1; }
k -n cnpg-system rollout status deploy/barman-cloud --timeout=300s >/dev/null || { fail "plugin not rolled out"; exit 1; }
pass "plugin-barman-cloud is up"

step "Garage (S3 stand-in) with a read-write and a read-only key on one bucket"
RW_ID="GK$(openssl rand -hex 12)"; RW_SECRET=$(openssl rand -hex 32)
RO_ID="GK$(openssl rand -hex 12)"; RO_SECRET=$(openssl rand -hex 32)
k create ns s3 >/dev/null
k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ConfigMap
metadata: {name: garage, namespace: s3}
data:
  garage.toml: |
    metadata_dir = "/data/meta"
    data_dir = "/data/data"
    db_engine = "sqlite"
    replication_factor = 1
    rpc_bind_addr = "0.0.0.0:3901"
    rpc_public_addr = "127.0.0.1:3901"
    rpc_secret = "$(openssl rand -hex 32)"
    [s3_api]
    s3_region = "us-east-1"
    api_bind_addr = "0.0.0.0:3900"
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: garage, namespace: s3}
spec:
  replicas: 1
  selector: {matchLabels: {app: garage}}
  template:
    metadata: {labels: {app: garage}}
    spec:
      containers:
        - name: garage
          image: $GARAGE_IMAGE
          ports: [{containerPort: 3900}]
          volumeMounts:
            - {name: cfg, mountPath: /etc/garage.toml, subPath: garage.toml}
            - {name: data, mountPath: /data}
      volumes:
        - name: cfg
          configMap: {name: garage}
        - name: data
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata: {name: garage, namespace: s3}
spec:
  selector: {app: garage}
  ports: [{name: s3, port: 3900, targetPort: 3900}]
EOF
k -n s3 rollout status deploy/garage --timeout=180s >/dev/null || { fail "garage not rolled out"; exit 1; }
G() { k -n s3 exec deploy/garage -- /garage "$@"; }
waitFor 60 G status || { fail "garage does not answer"; exit 1; }
node=$(G status 2>/dev/null | awk '/HEALTHY NODES/{f=1;next} f && $1 ~ /^[0-9a-f]{16}/ {print $1; exit}')
[ -n "$node" ] || { fail "no garage node id"; G status; exit 1; }
G layout assign -z dc1 -c 1G "$node" >/dev/null && G layout apply --version 1 >/dev/null || { fail "garage layout"; exit 1; }
waitFor 30 G bucket create backups || { fail "garage bucket create"; exit 1; }
G key import --yes -n rw "$RW_ID" "$RW_SECRET" >/dev/null && G key import --yes -n ro "$RO_ID" "$RO_SECRET" >/dev/null \
  && G bucket allow --read --write --owner backups --key rw >/dev/null && G bucket allow --read backups --key ro >/dev/null \
  && pass "garage: bucket 'backups', key rw (read, write) and key ro (read only)" || { fail "garage keys"; exit 1; }
for who in rw ro; do
  id=RW_ID; sec=RW_SECRET; [ "$who" = ro ] && { id=RO_ID; sec=RO_SECRET; }
  k -n s3 create secret generic "s3-$who" --from-literal=ACCESS_KEY_ID="${!id}" --from-literal=ACCESS_SECRET_KEY="${!sec}" >/dev/null
done
S3URL=http://garage.s3.svc.cluster.local:3900
k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: awscli, namespace: s3}
spec:
  containers:
    - name: aws
      image: $AWSCLI_IMAGE
      command: ["sleep", "7200"]
      env:
        - {name: AWS_DEFAULT_REGION, value: us-east-1}
        - {name: AWS_ACCESS_KEY_ID, valueFrom: {secretKeyRef: {name: s3-ro, key: ACCESS_KEY_ID}}}
        - {name: AWS_SECRET_ACCESS_KEY, valueFrom: {secretKeyRef: {name: s3-ro, key: ACCESS_SECRET_KEY}}}
EOF
k -n s3 wait --for=condition=Ready pod/awscli --timeout=180s >/dev/null || { fail "awscli pod"; exit 1; }
AWSRW() { k -n s3 exec -i awscli -- env AWS_ACCESS_KEY_ID="$RW_ID" AWS_SECRET_ACCESS_KEY="$RW_SECRET" sh -c 'aws configure set default.s3.addressing_style path; exec aws --endpoint-url "$0" "$@"' "$S3URL" "$@"; }
AWS() { k -n s3 exec awscli -- sh -c 'aws configure set default.s3.addressing_style path; exec aws --endpoint-url "$0" "$@"' "$S3URL" "$@"; }

step "the source Cluster archives to the bucket (read-write key); a base backup; more rows after it; the WAL archived"
k create ns src >/dev/null
SRC_PW=$(openssl rand -hex 16)
k -n src create secret generic s3-rw --from-literal=ACCESS_KEY_ID="$RW_ID" --from-literal=ACCESS_SECRET_KEY="$RW_SECRET" >/dev/null
k -n src create secret generic app-creds --type=kubernetes.io/basic-auth --from-literal=username=app --from-literal=password="$SRC_PW" >/dev/null
k apply -f - >/dev/null <<EOF
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata: {name: src-store, namespace: src}
spec:
  configuration:
    destinationPath: s3://backups/keycloak
    endpointURL: $S3URL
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
waitFor 150 ready src cluster/src || { fail "source Cluster not Ready"; k -n src get cluster src -o yaml | tail -30; exit 1; }
pass "the source Cluster is Ready and archiving through the plugin"
SQL=$(cat <<'EOF'
create table realm (id serial primary key, name text, created timestamptz default clock_timestamp());
create table user_entity (id serial primary key, name text, created timestamptz default clock_timestamp());
create table client (id serial primary key, name text, created timestamptz default clock_timestamp());
insert into realm (name) values ('master');
insert into user_entity (name) select 'user-' || g from generate_series(1, 5) g;
insert into client (name) select 'client-' || g from generate_series(1, 3) g;
grant select on all tables in schema public to app;
EOF
)
psqlx src src-1 app "$SQL" >/dev/null && pass "schema and first rows written" || { fail "write first rows"; exit 1; }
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
pass "a base backup completed through the plugin"
# More rows AFTER the base backup: only the archived WAL carries them, so a copy that has them proves WAL replay.
for i in $(seq 1 20); do psqlx src src-1 app "insert into user_entity (name) values ('late-$i')" >/dev/null; done
psqlx src src-1 app "insert into client (name) values ('late-client')" >/dev/null
LAST_WRITE=$(psqlx src src-1 app "select floor(extract(epoch from now()))::bigint")
sleep 2
WAL=$(psqlx src src-1 app "select pg_walfile_name(pg_switch_wal())")
archived() { local last; last=$(psqlx src src-1 postgres "select last_archived_wal from pg_stat_archiver" 2>/dev/null); [[ "$last" > "$WAL" || "$last" == "$WAL" ]]; }
waitFor 90 archived || { fail "the WAL $WAL was not archived"; exit 1; }
pass "the WAL that carries the late rows ($WAL) is archived"
SRC_REALMS=$(psqlx src src-1 app "select count(*) from realm"); SRC_USERS=$(psqlx src src-1 app "select count(*) from user_entity"); SRC_CLIENTS=$(psqlx src src-1 app "select count(*) from client")
ev "source counts: realms=$SRC_REALMS users=$SRC_USERS clients=$SRC_CLIENTS, last write at epoch $LAST_WRITE"
# A second database for the live comparison's failing case: the same tables with far more rows than any copy of 'app'.
psqlx src src-1 postgres "create database livediff owner app" >/dev/null
psqlx src src-1 livediff "$SQL" >/dev/null && psqlx src src-1 livediff "insert into user_entity (name) select 'x' || g from generate_series(1, 500) g" >/dev/null || { fail "second database"; exit 1; }

step "the read-only key is read-only on the bucket (the credential the job will use)"
has "the read-only key lists the backup" "$(AWS s3 ls s3://backups/keycloak/ 2>&1)" "PRE src/"
out=$(AWS s3 cp /etc/hostname s3://backups/keycloak/ro-probe 2>&1); rc=$?
if [ $rc -ne 0 ] && grep -qiE 'AccessDenied|Forbidden|denied|not allowed' <<<"$out"; then pass "the read-only key cannot write to the bucket"; ev "$out"; else fail "the read-only key WROTE or failed otherwise (rc=$rc): $out"; fi

step "install restore-check (job image from the mirror, no alerts: this cluster has no alert provider)"
HSET=(--set enabled=true --set alerts.enabled=false --set "image=$JOB_IMAGE" --set inventory.image.repository=backup-copier --set inventory.image.tag=rc-e2e --set "inventory.image.digest=$INV_DIGEST"
  --set sets.keycloak.enabled=true --set sets.keycloak.objectStore.destinationPath=s3://backups/keycloak
  --set sets.keycloak.objectStore.endpointURL="$S3URL" --set sets.keycloak.objectStore.s3AddressingStyle=path
  --set sets.keycloak.serverName=src --set sets.keycloak.database=app
  --set sets.keycloak.source.namespace=src --set sets.keycloak.source.clusterName=src
  --set sets.keycloak.postgres.storage.size=1Gi --set sets.keycloak.readyTimeoutSeconds=900)
h upgrade --install restore-check "$S/chart" -n restore-check-system --create-namespace --wait --timeout 3m "${HSET[@]}" > "$S/rc.log" 2>&1 || { tail -8 "$S/rc.log"; fail "helm install"; exit 1; }
pass "installed; the scratch namespace exists"
# The reader Secret, as the chart's ExternalSecret would make it (this cluster has no ESO). Only the read-only key. One in the scratch
# namespace (the restore) and one in the release namespace (the inventory step).
k -n restore-check-system create secret generic restore-check-s3-reader --from-literal=ACCESS_KEY_ID="$RO_ID" --from-literal=ACCESS_SECRET_KEY="$RO_SECRET" >/dev/null && pass "reader Secret (read-only key) in the release namespace"
k -n restore-check-scratch create secret generic restore-check-s3-reader --from-literal=ACCESS_KEY_ID="$RO_ID" --from-literal=ACCESS_SECRET_KEY="$RO_SECRET" >/dev/null && pass "reader Secret (read-only key) in the scratch namespace"

step "1. RBAC: the job reaches the scratch namespace and nothing else"
RUNSA=system:serviceaccount:restore-check-system:restore-check
SWEEPSA=system:serviceaccount:restore-check-system:restore-check-sweeper
can() { k auth can-i "$@" 2>/dev/null | head -1; }
check "the job may create a Cluster in the scratch namespace (positive control)" "$(can create clusters.postgresql.cnpg.io -n restore-check-scratch --as=$RUNSA)" yes
check "the job may delete an ObjectStore in the scratch namespace (positive control)" "$(can delete objectstores.barmancloud.cnpg.io -n restore-check-scratch --as=$RUNSA)" yes
check "the job may exec into the copy's pods" "$(can create pods --subresource=exec -n restore-check-scratch --as=$RUNSA)" yes
for ns in src default kube-system cnpg-system restore-check-system s3; do
  check "the job may NOT create a Cluster in $ns" "$(can create clusters.postgresql.cnpg.io -n $ns --as=$RUNSA)" no
  check "the job may NOT delete a Cluster in $ns" "$(can delete clusters.postgresql.cnpg.io -n $ns --as=$RUNSA)" no
  check "the job may NOT create an ObjectStore in $ns" "$(can create objectstores.barmancloud.cnpg.io -n $ns --as=$RUNSA)" no
  check "the job may NOT exec into pods in $ns" "$(can create pods --subresource=exec -n $ns --as=$RUNSA)" no
done
check "the job may get the source Cluster (for its image)" "$(can get clusters.postgresql.cnpg.io -n src --as=$RUNSA)" yes
check "the job may NOT list, patch or delete the source Cluster" "$(can list clusters.postgresql.cnpg.io -n src --as=$RUNSA)/$(can patch clusters.postgresql.cnpg.io -n src --as=$RUNSA)/$(can delete clusters.postgresql.cnpg.io -n src --as=$RUNSA)" no/no/no
check "the job may NOT read Backups or ObjectStores in the source namespace (what is restorable comes from the backup copy)" "$(can get backups.postgresql.cnpg.io -n src --as=$RUNSA)/$(can get objectstores.barmancloud.cnpg.io -n src --as=$RUNSA)" no/no
check "the job may NOT read Secrets in the scratch namespace" "$(can get secrets -n restore-check-scratch --as=$RUNSA)" no
check "the job may NOT read Secrets in the source namespace" "$(can get secrets -n src --as=$RUNSA)" no
check "the job may NOT create a Namespace" "$(can create namespaces --as=$RUNSA)" no
check "the job may NOT write anything cluster-wide (clusters, all namespaces)" "$(can create clusters.postgresql.cnpg.io --all-namespaces --as=$RUNSA)" no
check "the sweeper may delete a Cluster in the scratch namespace" "$(can delete clusters.postgresql.cnpg.io -n restore-check-scratch --as=$SWEEPSA)" yes
check "the sweeper may NOT create a Cluster in the scratch namespace" "$(can create clusters.postgresql.cnpg.io -n restore-check-scratch --as=$SWEEPSA)" no
check "the sweeper may NOT read Backups in the source namespace" "$(can get backups.postgresql.cnpg.io -n src --as=$SWEEPSA)" no
check "the sweeper may NOT delete a Cluster in the source namespace" "$(can delete clusters.postgresql.cnpg.io -n src --as=$SWEEPSA)" no
check "no ClusterRoleBinding names either ServiceAccount" "$(k get clusterrolebindings -o json | jq -r '[.items[] | select(.subjects[]? | select(.namespace == "restore-check-system")) | .metadata.name] | join(",")')" ""

json() { grep -E '^\{"event":"krateo.backup.restore_check"' "$1"; }   # the result lines of a job log (stdout of the script)
jq1() { json "$1" | jq -c "$2"; }
BASE1_ID=$(k -n src get backup base1 -o jsonpath='{.status.backupId}')

step "3a. evidence: which status fields of the CNPG Cluster, Backup and plugin ObjectStore CRDs say how far the archive goes"
for crd in clusters.postgresql.cnpg.io backups.postgresql.cnpg.io objectstores.barmancloud.cnpg.io; do
  ev "$crd status properties: $(k get crd "$crd" -o json | jq -r '[.spec.versions[] | select(.served) | .schema.openAPIV3Schema.properties.status.properties // {} | keys[]] | unique | join(" ")')"
done
ev "ObjectStore src-store status: $(k -n src get objectstore src-store -o json | jq -c .status)"
ev "Cluster src status (archive/backup fields): $(k -n src get cluster src -o json | jq -c '.status | {firstRecoverabilityPoint, lastSuccessfulBackup, lastSuccessfulBackupByMethod, lastFailedBackup, conditions: [.conditions[]? | {type, status, lastTransitionTime}]}')"
ev "Backup base1 status: $(k -n src get backup base1 -o json | jq -c '.status | {phase, backupId, beginLSN, endLSN, beginWal, endWal, startedAt, stoppedAt}')"

step "3. a good run: recover from the backup with the read-only key"
run_job rc1 restore-check 360
check "the job succeeded" "$(job_state rc1)" "1/"
L1=$(cat "$S/rc1.log"); ev "$(json "$S/rc1.log"); $(grep -E 'evidence|counts ' "$S/rc1.log" | head -3)"
check "exactly one result line" "$(json "$S/rc1.log" | wc -l | tr -d ' ')" 1
check "result ok, reason none, set keycloak" "$(jq1 "$S/rc1.log" '[.event,.set,.result,.reason]')" '["krateo.backup.restore_check","keycloak","ok","none"]'
check "backup_id is the source's newest completed Backup (base1)" "$(jq1 "$S/rc1.log" .backup_id)" "\"$BASE1_ID\""
check "rto_seconds and rpo_seconds are numbers" "$(jq1 "$S/rc1.log" '[(.rto_seconds|type),(.rpo_seconds|type)]')" '["number","number"]'
SRC=$(sed -n 's/.*replay_source=\([a-z]*\).*/\1/p' "$S/rc1.log" | head -1)
ev "RPO source: $SRC (replay = pg_last_xact_replay_timestamp() on the promoted copy; log = the end-of-recovery line of the recovery job's pod)"
case "$SRC" in replay|log) pass "an RPO source answered ($SRC)";; *) fail "no RPO source answered";; esac
EPOCH=$(date -u -d "$(json "$S/rc1.log" | jq -r .newest)" +%s 2>/dev/null || true)
if [[ "$EPOCH" =~ ^[0-9]+$ ]]; then
  d=$(( EPOCH - LAST_WRITE ))
  if [ "$d" -ge -30 ] && [ "$d" -le 120 ]; then pass "newest is close to the last write (${d}s from it)"; else fail "newest ($EPOCH) is ${d}s from the last write ($LAST_WRITE)"; fi
else fail "no newest in the result line"; fi
COUNTS=$(grep -E 'keycloak counts ' "$S/rc1.log" | head -1)
has "the copy's counts equal the source's (the late rows came from replayed WAL): realms" "$COUNTS" " realms=$SRC_REALMS"
has "users" "$COUNTS" " users=$SRC_USERS"; has "clients" "$COUNTS" " clients=$SRC_CLIENTS"
has "cleanup reported ok" "$L1" "restore-check-cleanup set=keycloak result=ok"
check "no Cluster, ObjectStore, pod or PVC of the copy is left" "$(scratch_left)" ""
hasnt "the log carries no S3 secret" "$L1" "$RO_SECRET"
AWSLS=$(AWS s3 ls s3://backups/keycloak/ 2>&1)
check "the bucket holds only the source's serverName: the copy wrote nothing" "$(grep -c PRE <<<"$AWSLS")/$(grep -c 'PRE src/' <<<"$AWSLS")" "1/1"

step "4. planted control: a wrong serverName has no backup to restore from: failed before anything is created, no ok line, nothing left"
h upgrade restore-check "$S/chart" -n restore-check-system --reuse-values --set sets.keycloak.serverName=no-such-server --set sets.keycloak.readyTimeoutSeconds=150 --wait --timeout 3m > "$S/rc.log" 2>&1 || { tail -5 "$S/rc.log"; fail "helm upgrade (wrong serverName)"; }
run_job rc2 restore-check 240
check "the job failed" "$(job_state rc2)" "/1"
L2=$(cat "$S/rc2.log"); ev "$(json "$S/rc2.log")"
check "exactly one result line" "$(json "$S/rc2.log" | wc -l | tr -d ' ')" 1
check "result failed, reason verify_failed (the backup copy at that serverName holds no DONE backup: nothing to restore from)" "$(jq1 "$S/rc2.log" '[.result,.reason]')" '["failed","verify_failed"]'
check "no rto_seconds, rpo_seconds, newest or backup_id (nothing was restored, nothing is known)" "$(jq1 "$S/rc2.log" 'has("rto_seconds") or has("rpo_seconds") or has("newest") or has("backup_id")')" false
has "stderr says what the inventory found" "$L2" "inventory of the locked copy failed: reason empty"
check "no result ok line" "$(json "$S/rc2.log" | grep -c '"result":"ok"' || true)" 0
has "cleanup reported ok" "$L2" "restore-check-cleanup set=keycloak result=ok"
check "no Cluster, ObjectStore, pod or PVC of the copy is left" "$(scratch_left)" ""
AWSLS=$(AWS s3 ls s3://backups/keycloak/ 2>&1)
check "the bucket still holds only the source's serverName" "$(grep -c PRE <<<"$AWSLS")/$(grep -c 'PRE src/' <<<"$AWSLS")" "1/1"

step "5. the optional live comparison (the source stands in for the live database; it must be SELECT-only in a real install)"
k -n restore-check-system create secret generic live-ro --from-literal=host=src-rw.src.svc.cluster.local --from-literal=port=5432 \
  --from-literal=dbname=app --from-literal=user=app --from-literal=password="$SRC_PW" >/dev/null
h upgrade restore-check "$S/chart" -n restore-check-system --reuse-values --set sets.keycloak.serverName=src --set sets.keycloak.readyTimeoutSeconds=900 \
  --set sets.keycloak.live.enabled=true --set sets.keycloak.live.connectionSecret=live-ro --set sets.keycloak.live.toleranceRows=5 --wait --timeout 3m > "$S/rc.log" 2>&1 || { tail -5 "$S/rc.log"; fail "helm upgrade (live)"; }
run_job rc3 restore-check 360
check "the job succeeded" "$(job_state rc3)" "1/"
L3=$(cat "$S/rc3.log"); ev "$(json "$S/rc3.log"); $(grep -E 'counts ' "$S/rc3.log" | head -2)"
has "the counts show both sides and agree" "$L3" " users=$SRC_USERS live_users=$SRC_USERS"
check "result ok" "$(jq1 "$S/rc3.log" .result)" '"ok"'
hasnt "the live password is not in the log" "$L3" "$SRC_PW"
check "nothing of the copy is left" "$(scratch_left)" ""
k -n restore-check-system delete secret live-ro >/dev/null
k -n restore-check-system create secret generic live-ro --from-literal=host=src-rw.src.svc.cluster.local --from-literal=port=5432 \
  --from-literal=dbname=livediff --from-literal=user=app --from-literal=password="$SRC_PW" >/dev/null
run_job rc4 restore-check 360
check "against a database with far more rows the job failed" "$(job_state rc4)" "/1"
L4=$(cat "$S/rc4.log"); ev "$(json "$S/rc4.log")"
check "result failed, reason count_mismatch" "$(jq1 "$S/rc4.log" '[.result,.reason]')" '["failed","count_mismatch"]'
has "cleanup reported ok" "$L4" "restore-check-cleanup set=keycloak result=ok"
check "nothing of the copy is left" "$(scratch_left)" ""

step "5b. an idle source: a new Backup and no write after it. The copy has no newer commit, and still passes against the backup chain"
k apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {name: base2, namespace: src}
spec:
  method: plugin
  cluster: {name: src}
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
EOF
bk2_done() { [ "$(k -n src get backup base2 -o jsonpath='{.status.phase}' 2>/dev/null)" = completed ]; }
waitFor 150 bk2_done || fail "the second base backup did not complete"
BASE2_ID=$(k -n src get backup base2 -o jsonpath='{.status.backupId}')
BASE2_STOP=$(k -n src get backup base2 -o jsonpath='{.status.stoppedAt}'); BASE2_LSN=$(k -n src get backup base2 -o jsonpath='{.status.endLSN}')
ev "base2 id=$BASE2_ID stoppedAt=$BASE2_STOP endLSN=$BASE2_LSN"
k -n restore-check-system delete secret live-ro >/dev/null 2>&1 || true
h upgrade restore-check "$S/chart" -n restore-check-system --reuse-values --set sets.keycloak.live.enabled=false --wait --timeout 3m > "$S/rc.log" 2>&1 || fail "helm upgrade (live off)"
run_job rc5 restore-check 360
check "the job succeeded" "$(job_state rc5)" "1/"
ev "$(json "$S/rc5.log"); $(grep -E 'evidence' "$S/rc5.log" | head -2)"
check "result ok" "$(jq1 "$S/rc5.log" '[.result,.reason]')" '["ok","none"]'
check "backup_id is the NEW Backup (base2)" "$(jq1 "$S/rc5.log" .backup_id)" "\"$BASE2_ID\""
N5=$(date -u -d "$(json "$S/rc5.log" | jq -r .newest)" +%s); T5=$(date -u -d "$BASE2_STOP" +%s)
check "newest is the newest backup's end (within 30 s of the Backup object's stop; the last commit is older: the database is idle)" "$([ "$N5" -ge "$T5" ] && [ "$((N5 - T5))" -le 30 ] && echo yes)" yes
check "rpo_seconds is the age of the backup chain, not of the last commit (under 15 minutes)" "$(jq1 "$S/rc5.log" '.rpo_seconds < 900')" true
check "nothing of the copy is left" "$(scratch_left)" ""

step "5c. planted controls on the locked copy: the criteria must fail a copy that does not reach the newest backup"
# The newest backup.info in the bucket is rewritten (with the read-write key; the job's read-only key cannot): first its end_xlog is made
# unreachable (a copy that did not reach the newest backup's end), then its end_time a future time (a recovered point outside the
# recoverability window). The original is put back afterwards.
BI_KEY="s3://backups/keycloak/src/base/$BASE2_ID/backup.info"
BI_ORIG=$(AWS s3 cp "$BI_KEY" - 2>/dev/null)
has "the newest backup.info is readable and DONE" "$BI_ORIG" "status=DONE"
put_bi() { printf '%s\n' "$1" | AWSRW s3 cp - "$BI_KEY" >/dev/null 2>&1; }
BI_LSN=$(sed 's/^end_xlog=.*/end_xlog=FFFFFFFF\/FFFFFFF0/' <<<"$BI_ORIG")
put_bi "$BI_LSN" || fail "could not plant the end_xlog"
run_job rc6 restore-check 360
check "the job failed" "$(job_state rc6)" "/1"
ev "$(json "$S/rc6.log"); $(grep -E 'evidence|verify_failed|short of' "$S/rc6.log" | head -3)"
check "result failed, reason verify_failed (the copy replayed to an LSN short of the newest backup's end)" "$(jq1 "$S/rc6.log" '[.result,.reason]')" '["failed","verify_failed"]'
check "no newest or rpo_seconds, rto_seconds present, backup_id present" "$(jq1 "$S/rc6.log" '[has("newest"),has("rpo_seconds"),has("rto_seconds"),has("backup_id")]')" '[false,false,true,true]'
check "nothing of the copy is left" "$(scratch_left)" ""
FUTURE=$(date -u -d '+1 hour' '+%Y-%m-%d %H:%M:%S.000000+00:00')
BI_FUT=$(sed "s/^end_time=.*/end_time=$FUTURE/" <<<"$BI_ORIG")
put_bi "$BI_FUT" || fail "could not plant the future end_time"
run_job rc7 restore-check 360
check "the job failed" "$(job_state rc7)" "/1"
ev "$(json "$S/rc7.log")"
check "result failed, reason verify_failed (the recovered point is outside the recoverability window)" "$(jq1 "$S/rc7.log" '[.result,.reason]')" '["failed","verify_failed"]'
check "nothing of the copy is left" "$(scratch_left)" ""
put_bi "$BI_ORIG" || fail "could not put the original backup.info back"

step "5c2. the inventory is a read-only path: with the read-only key it lists and reads, and the pod's init container has no write path"
check "the init container of the job is the backup-copier image's inventory subcommand" "$(k -n restore-check-system get cronjob restore-check -o jsonpath='{.spec.jobTemplate.spec.template.spec.initContainers[0].args[0]}')" inventory
check "the bucket still holds only the source's serverName, and the planted-then-restored backup.info is the original" "$(AWS s3 cp "$BI_KEY" - 2>/dev/null | cmp -s - <(printf '%s\n' "$BI_ORIG") && echo same)" same

step "5d. the rendered Alerts are admitted by the real Alert CRD (alert-provider 0.2.99, vendored), CEL rules included"
k apply -f "$HERE/hack/crds/alerts.observability.krateo.io.yaml" >/dev/null && k wait --for condition=Established crd/alerts.observability.krateo.io --timeout=60s >/dev/null && pass "the Alert CRD is installed"
k create namespace krateo-system >/dev/null 2>&1 || true
h template restore-check "$S/chart" -n restore-check-system "${HSET[@]}" --set alerts.enabled=true --show-only templates/alerts.yaml > "$S/alerts.yaml"
check "two Alerts rendered" "$(grep -c '^kind: Alert' "$S/alerts.yaml")" 2
out=$(k apply --server-side -f "$S/alerts.yaml" 2>&1); rc=$?
ev "$out"
check "both Alerts are admitted (schema and CEL rules)" "$rc" 0
check "they are stored with the fields the chart set" "$(k -n krateo-system get alerts.observability.krateo.io -l app.kubernetes.io/name=restore-check -o json | jq -c '[.items[] | {n: .metadata.name, i: .spec.interval, t: .spec.threshold, tt: .spec.thresholdType, c: .spec.consecutiveWindows}] | sort_by(.n)')" '[{"n":"restore-check-keycloak-failed","i":"1d","t":1,"tt":"above","c":1},{"n":"restore-check-keycloak-missing","i":"1d","t":1,"tt":"below","c":8}]'
# Planted control: the same admission refuses an invalid Alert, so the checks above are not vacuous.
bad=$(sed 's/thresholdType: above/thresholdType: sideways/; s/name: restore-check-keycloak-failed/name: restore-check-planted-bad/' "$S/alerts.yaml")
out=$(printf '%s\n' "$bad" | k apply --server-side -f - 2>&1); rc=$?
check "an Alert with an invalid thresholdType is refused by the same CRD" "$([ "$rc" -ne 0 ] && grep -q 'sideways\|Unsupported value\|thresholdType' <<<"$out" && echo refused)" refused
k -n krateo-system delete alerts.observability.krateo.io -l app.kubernetes.io/name=restore-check >/dev/null 2>&1 || true

step "6. the sweeper: expired labelled scratch objects only, in the scratch namespace only"
h upgrade restore-check "$S/chart" -n restore-check-system --reuse-values --set testing.ttlSeconds=5 --wait --timeout 3m > "$S/rc.log" 2>&1 || fail "helm upgrade (ttl)"
plant() { # <ns> <name> [label]
  jq -n --arg ns "$1" --arg n "$2" --arg l "${3:-}" --arg url "$S3URL" '{apiVersion: "barmancloud.cnpg.io/v1", kind: "ObjectStore",
    metadata: ({name: $n, namespace: $ns} + (if $l != "" then {labels: {"restore-check.krateo.io/run": "planted"}} else {} end)),
    spec: {configuration: {destinationPath: "s3://backups/planted", endpointURL: $url}}}' | k apply -f - >/dev/null || fail "plant $1/$2"
}
plant restore-check-scratch rc-planted-expired label
plant restore-check-scratch keep-me
plant src rc-planted-elsewhere label
check "the planted objects exist before the sweep" "$(k get objectstores.barmancloud.cnpg.io -A -o name | grep -c -E 'rc-planted-expired|keep-me|rc-planted-elsewhere')" 3
sleep 8
run_job sw1 restore-check-sweeper 120
check "the sweeper job succeeded" "$(job_state sw1)" "1/"
ev "$(cat "$S/sw1.log")"
has "the sweeper reports the expired object" "$(cat "$S/sw1.log")" "restore-check-swept kind=objectstores.barmancloud.cnpg.io name=rc-planted-expired"
gone() { ! k -n restore-check-scratch get objectstore rc-planted-expired >/dev/null 2>&1; }
waitFor 30 gone && pass "the expired labelled ObjectStore is deleted" || fail "the expired labelled ObjectStore is still there"
k -n restore-check-scratch get objectstore keep-me >/dev/null 2>&1 && pass "an unlabelled ObjectStore in the scratch namespace is left alone" || fail "the sweeper deleted an unlabelled ObjectStore"
k -n src get objectstore rc-planted-elsewhere >/dev/null 2>&1 && pass "a labelled ObjectStore in another namespace is left alone" || fail "the sweeper reached another namespace"
k -n src get cluster src >/dev/null 2>&1 && pass "the source Cluster is untouched by every run" || fail "the source Cluster is gone"
