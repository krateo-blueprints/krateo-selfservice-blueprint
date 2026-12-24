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
#   3i-3k. Integrity of the copy: data_checksums in the result line; a flipped byte in the base backup (structure damage with checksums
#      off, a changed row value with checksums on) is data_corrupt although the recovery succeeded; a changed row value with checksums
#      off is NOT found, and the run says so.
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

HACK=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HACK/lib.sh"
CILIUM_VERSION=1.20.6
GARAGE_IMAGE=mirror.gcr.io/dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013
AWSCLI_IMAGE=public.ecr.aws/aws-cli/aws-cli:2.22.35@sha256:71a65c33c30e36dbfdff15707514f3b7b6fc789f2f134722f959b5cd13b93dd5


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


ready() { # <ns> <kind/name> : a CNPG Cluster is healthy
  [ "$(k -n "$1" get "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
psqlx() { # <ns> <pod> <db> <sql> (stdin passes through)
  k -n "$1" exec -i "$2" -c postgres -- psql -X -At -v ON_ERROR_STOP=1 -U postgres -d "$3" -c "$4"; }
job_done() { # <job> : Complete or Failed
  local st; st=$(k -n restore-check-system get job "$1" -o jsonpath='{.status.succeeded}/{.status.failed}' 2>/dev/null)
  [ "$st" = "1/" ] || [ "${st#*/}" -ge 1 ] 2>/dev/null; }
run_job() { # <job> <cronjob> <timeout in 5 s units>: starts it, waits, leaves its log in $S/<job>.log
  k -n restore-check-system create job "$1" --from="cronjob/$2" >/dev/null || { fail "the job $1 could not be created"; exit 1; }
  waitFor "$3" job_done "$1" || { echo "job $1 did not finish"; k -n restore-check-system get pods -o wide; }
  k -n restore-check-system logs "job/$1" -c "${4:-restore-check}" --tail=-1 > "$S/$1.log" 2>"$S/$1.err" || true
  [ -s "$S/$1.log" ] || { echo "the log of job $1 is empty; kubectl said: $(head -c 300 "$S/$1.err")"; }
}
job_state() { k -n restore-check-system get job "$1" -o jsonpath='{.status.succeeded}/{.status.failed}'; }
scratch_left() { # what is left of any copy in the scratch namespace
  { k -n restore-check-scratch get clusters.postgresql.cnpg.io,objectstores.barmancloud.cnpg.io,pods,persistentvolumeclaims -o name 2>/dev/null \
      | grep -v '^objectstore.barmancloud.cnpg.io/keep-me$'; } | tr '\n' ' '; }

step "kind cluster $NAME"
# The network layer is Cilium (the platform's own, and one that ENFORCES NetworkPolicy: the keycloak copy's rule is proven below). Kind's
# default CNI is switched off; the chart's own images are pinned by digest by Cilium's chart (image.useDigest).
printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnetworking:\n  disableDefaultCNI: true\n' > "$S/kind-config.yaml"
kind create cluster --name "$NAME" --kubeconfig "$KC" --image "$NODE_IMAGE" --config "$S/kind-config.yaml" --wait 0s > "$S/kind.log" 2>&1 || { tail -25 "$S/kind.log"; exit 1; }
h upgrade --install cilium cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" -n kube-system --set operator.replicas=1 --set ipam.mode=kubernetes \
  --wait --timeout 8m > "$S/cilium.log" 2>&1 || { tail -8 "$S/cilium.log"; fail "install Cilium"; exit 1; }
k wait node --all --for=condition=Ready --timeout=300s > /dev/null || { fail "the node is not Ready with Cilium"; exit 1; }
pass "kind cluster with Cilium $CILIUM_VERSION as the network layer"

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

install_operators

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
create table keycloak_group (id serial primary key, name text);
create table credential (id serial primary key, user_id int, type text);
insert into realm (name) values ('master');
insert into user_entity (name) select 'user-' || g from generate_series(1, 5) g;
insert into client (name) select 'client-' || g from generate_series(1, 3) g;
-- made-up rows: 2 groups; 4 of the 5 people have a password (one has two rows, so the count is of PEOPLE); 2 have a code app
insert into keycloak_group (name) values ('group-a'), ('group-b');
insert into credential (user_id, type) values (1, 'password'), (1, 'password'), (2, 'password'), (3, 'password'), (4, 'password'), (1, 'otp'), (2, 'otp');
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
# The two read-only commands installer runs to find the API server (see the chart's values.yaml):
API_SVC=$(k get svc kubernetes -n default -o jsonpath='{.spec.clusterIP}')
API_EP=$(k get endpointslices -n default -l kubernetes.io/service-name=kubernetes -o jsonpath='{range .items[*].endpoints[*]}{.addresses[*]}{"\n"}{end}' | head -1)
API_EP_PORT=$(k get endpointslices -n default -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].ports[0].port}')
[[ "$API_SVC" =~ ^[0-9.]+$ && "$API_EP" =~ ^[0-9.]+$ && "$API_EP_PORT" =~ ^[0-9]+$ ]] || { fail "could not read the API server addresses (svc '$API_SVC', endpoint '$API_EP', port '$API_EP_PORT')"; exit 1; }
ev "API server: Service $API_SVC:443, endpoint $API_EP:$API_EP_PORT"
HSET=(--set enabled=true --set alerts.enabled=false --set "image=$JOB_IMAGE" --set inventory.image.repository=backup-copier --set inventory.image.tag=rc-e2e --set "inventory.image.digest=$INV_DIGEST"
  --set sets.keycloak.enabled=true --set sets.keycloak.objectStore.destinationPath=s3://backups/keycloak
  --set sets.keycloak.objectStore.endpointURL="$S3URL" --set sets.keycloak.objectStore.s3AddressingStyle=path
  --set sets.keycloak.serverName=src --set sets.keycloak.database=app
  --set sets.keycloak.source.namespace=src --set sets.keycloak.source.clusterName=src
  --set sets.keycloak.postgres.storage.size=1Gi --set sets.keycloak.readyTimeoutSeconds=900
  # The keycloak copy's network rule is ON for every run in this script. The API server is named by its port alone (the default form, read from
  # the cluster as installer would). The store (Garage) is inside the cluster, so it is given as peers: a CNI matches pods by identity, never by an ipBlock.
  --set-json "networkPolicy.keycloak.apiServerPorts=[$API_EP_PORT]"
  --set-json 'networkPolicy.storePorts=[3900]'
  --set-json 'networkPolicy.keycloak.storePeers=[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"s3"}}}]')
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

step "3-pre. evidence: the integrity tools run on the (intact) source, whole output, so a surprise in the copy can be told from the tools"
ev "pg_dump of every database: $(k -n src exec src-1 -c postgres -- sh -c 'for d in $(psql -U postgres -At -c "select datname from pg_database where datallowconn and datname <> '"'"'template0'"'"'"); do pg_dump -U postgres -d $d >/dev/null 2>/run/e; echo "$d rc=$? $(head -c 200 /run/e)"; done' 2>&1)"
ev "pg_amcheck --all --heapallindexed --install-missing: $(k -n src exec src-1 -c postgres -- sh -c 'pg_amcheck -U postgres --all --heapallindexed --install-missing >/run/o 2>&1; rc=$?; head -c 1500 /run/o; echo "rc=$rc"' 2>&1)"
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
has "groups (made-up: 2)" "$COUNTS" " groups=2"
has "people with a password, counted by person and not by row (made-up: 4 people, 5 rows)" "$COUNTS" " withpw=4"
has "people with a code app (made-up: 2)" "$COUNTS" " otp=2"
hasnt "the log line carries no name or value of the made-up rows" "$(cat "$S/rc1.log")" "group-a"
has "cleanup reported ok" "$L1" "restore-check-cleanup set=keycloak result=ok"
check "no Cluster, ObjectStore, pod or PVC of the copy is left" "$(scratch_left)" ""
hasnt "the log carries no S3 secret" "$L1" "$RO_SECRET"
AWSLS=$(AWS s3 ls s3://backups/keycloak/ 2>&1)
check "the bucket holds only the source's serverName: the copy wrote nothing" "$(grep -c PRE <<<"$AWSLS")/$(grep -c 'PRE src/' <<<"$AWSLS")" "1/1"

step "3i. integrity: data_checksums is read from the copy, and a flipped byte in a base backup is found (checksums off, then on)"
# The result line says which case it is: it must agree with the source (PostgreSQL 17 here: off unless the cluster asked for them).
SRC_DCS=$(psqlx src src-1 postgres "show data_checksums")
check "the result line's data_checksums is what the source has ($SRC_DCS)" "$(jq1 "$S/rc1.log" .data_checksums)" "\"$SRC_DCS\""
has "stderr states the integrity result" "$L1" "integrity ok"
PY_IMAGE=mirror.gcr.io/library/python:3.13-slim@sha256:608ead88b4be5e5f73e861b3fc7cc07076c9565a907051140a252e4d7be36534
k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: flip, namespace: s3}
spec:
  containers:
    - name: py
      image: $PY_IMAGE
      command: ["sleep", "7200"]
      env:
        - {name: AK, valueFrom: {secretKeyRef: {name: s3-rw, key: ACCESS_KEY_ID}}}
        - {name: SK, valueFrom: {secretKeyRef: {name: s3-rw, key: ACCESS_SECRET_KEY}}}
EOF
k -n s3 wait --for=condition=Ready pod/flip --timeout=180s >/dev/null && k -n s3 exec flip -- pip install -q boto3 >/dev/null 2>&1 && pass "a pod to damage a backup object (boto3, the writer's key; the set's own key stays read-only)" || { fail "the flip pod"; exit 1; }
# flip <server> <relpath-suffix in the data tar> <tuple|lp>: XOR one byte of the page-0 of that relation inside the base backup's data.tar.
#   tuple: the first character of the first row's text column (page structure stays valid; only a page checksum can notice it)
#   lp:    a byte of the first line pointer (structure damage; pg_amcheck notices it with or without checksums)
# The same call undoes itself (XOR). Prints the object key and sha256 before and after.
flip() { k -n s3 exec -i flip -- python3 - "$1" "$2" "$3" "$S3URL" <<'PY'
import sys, io, os, struct, tarfile, hashlib, boto3
from botocore.config import Config
server, rel, mode, url = sys.argv[1:5]
s3 = boto3.client('s3', endpoint_url=url, region_name='us-east-1', aws_access_key_id=os.environ['AK'], aws_secret_access_key=os.environ['SK'], config=Config(s3={'addressing_style': 'path'}))
objs = s3.list_objects_v2(Bucket='backups', Prefix='keycloak/%s/base/' % server).get('Contents', [])
keys = sorted(o['Key'] for o in objs if o['Key'].rsplit('/', 1)[-1].startswith('data.tar'))
if not keys: sys.exit('no data.tar under the server')
key = keys[-1]
if key.endswith(('.gz', '.bz2', '.xz', '.snappy', '.lz4', '.zst')): sys.exit('data.tar is compressed: a flip would not be silent')
buf = bytearray(s3.get_object(Bucket='backups', Key=key)['Body'].read())
before = hashlib.sha256(buf).hexdigest()
off = None
for m in tarfile.open(fileobj=io.BytesIO(bytes(buf))):
    if m.isfile() and m.name.endswith(rel): off = m.offset_data; size = m.size; break
if off is None or size < 8192: sys.exit('relation file %s not in the tar' % rel)
if mode == 'tuple':
    upper = struct.unpack_from('<H', buf, off + 14)[0]
    hoff = buf[off + upper + 22]
    pos = off + upper + hoff + 5
    buf[pos] ^= 1
elif mode == 'lp':
    pos = off + 24 + 3
    buf[pos] ^= 0xFF
else: sys.exit('mode')
after = hashlib.sha256(buf).hexdigest()
s3.put_object(Bucket='backups', Key=key, Body=bytes(buf))
print(key, before[:12], after[:12], 'byte at', pos - off)
PY
}
REALM_PATH=$(psqlx src src-1 app "select pg_relation_filepath('realm')")
ev "realm lives in $REALM_PATH of the source's data directory"

step "3j. checksums OFF: structural damage is found (pg_amcheck), a changed row value is not (said plainly)"
# The page of 'realm' is never touched after the base backup (only user_entity and client get rows after it), so no full-page image in
# the replayed WAL repairs the flipped byte.
out=$(flip src "$REALM_PATH" lp) && pass "a byte of the first line pointer of realm is flipped in the base backup ($out)" || { fail "flip lp: $out"; exit 1; }
run_job rca restore-check 360
check "the recovery itself succeeded (the copy was created and came up): the reason is not restore/timeout" "$(jq1 "$S/rca.log" '.reason | IN("restore","timeout","verify_failed") | not')" true
check "the run is red with data_corrupt, data_checksums off" "$(jq1 "$S/rca.log" '[.result,.reason,.data_checksums]')" '["failed","data_corrupt","off"]'
has "the log names the database, schema and relation (pg_amcheck's own words, no values)" "$(cat "$S/rca.log")" 'heap table app.public.realm'
hasnt "the log holds no row text" "$(cat "$S/rca.log")" "master"
check "nothing of the copy is left" "$(scratch_left)" ""
out=$(flip src "$REALM_PATH" lp) && pass "the byte is put back ($out)" || fail "flip back: $out"
out=$(flip src "$REALM_PATH" tuple) && pass "now one character of the first realm's name is changed in the base backup ($out)" || { fail "flip tuple: $out"; exit 1; }
run_job rcb restore-check 360
check "checksums off: a changed value inside a row is NOT found: the run passes, and says data_checksums off" "$(jq1 "$S/rcb.log" '[.result,.reason,.data_checksums]')" '["ok","none","off"]'
has "and it says what is not covered" "$(cat "$S/rcb.log")" "NOT noticed by this check"
out=$(flip src "$REALM_PATH" tuple) && pass "the byte is put back ($out)" || fail "flip back: $out"
run_job rcc restore-check 360
check "with the bytes back the run is green again" "$(jq1 "$S/rcc.log" '[.result,.reason]')" '["ok","none"]'

step "3k. checksums ON (a second source cluster made with data checksums): a changed row value is found by the complete read"
k apply -f - >/dev/null <<EOF
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata: {name: src2-store, namespace: src}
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
metadata: {name: src2, namespace: src}
spec:
  instances: 1
  imageName: $PG_IMAGE
  storage: {size: 1Gi}
  bootstrap:
    initdb: {database: app, owner: app, secret: {name: app-creds}, dataChecksums: true}
  plugins:
    - name: barman-cloud.cloudnative-pg.io
      isWALArchiver: true
      parameters: {barmanObjectName: src2-store}
EOF
waitFor 150 ready src cluster/src2 || { fail "second source Cluster not Ready"; exit 1; }
check "the second source has data checksums on" "$(psqlx src src2-1 postgres "show data_checksums")" on
psqlx src src2-1 app "$SQL" >/dev/null && pass "schema and rows written to the second source" || { fail "second source rows"; exit 1; }
k apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {name: base-src2, namespace: src}
spec:
  method: plugin
  cluster: {name: src2}
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
EOF
bk3_done() { [ "$(k -n src get backup base-src2 -o jsonpath='{.status.phase}' 2>/dev/null)" = completed ]; }
waitFor 150 bk3_done || { fail "base backup of the second source did not complete"; exit 1; }
WAL2=$(psqlx src src2-1 app "select pg_walfile_name(pg_switch_wal())")
archived2() { local last; last=$(psqlx src src2-1 postgres "select last_archived_wal from pg_stat_archiver" 2>/dev/null); [[ "$last" > "$WAL2" || "$last" == "$WAL2" ]]; }
waitFor 90 archived2 || { fail "WAL of the second source was not archived"; exit 1; }
pass "a base backup of the second source completed and its WAL is archived"
REALM2_PATH=$(psqlx src src2-1 app "select pg_relation_filepath('realm')")
h upgrade restore-check "$S/chart" -n restore-check-system --reuse-values --set sets.keycloak.serverName=src2 --set sets.keycloak.source.clusterName=src2 --wait --timeout 3m > "$S/rc.log" 2>&1 || { tail -5 "$S/rc.log"; fail "helm upgrade to the second source"; exit 1; }
run_job rcd restore-check 360
check "the second source restores and passes, data_checksums on" "$(jq1 "$S/rcd.log" '[.result,.reason,.data_checksums]')" '["ok","none","on"]'
out=$(flip src2 "$REALM2_PATH" tuple) && pass "one character of the first realm's name is changed in the base backup ($out)" || { fail "flip tuple on: $out"; exit 1; }
run_job rce restore-check 360
check "the recovery succeeded, and the run is red with data_corrupt (the complete read finds the bad page checksum)" "$(jq1 "$S/rce.log" '[.result,.reason,.data_checksums]')" '["failed","data_corrupt","on"]'
has "the log names the database" "$(cat "$S/rce.log")" "database app"
hasnt "the log holds no row text" "$(cat "$S/rce.log")" "master"
check "nothing of the copy is left" "$(scratch_left)" ""
out=$(flip src2 "$REALM2_PATH" tuple) && pass "the byte is put back ($out)" || fail "flip back: $out"
run_job rcf restore-check 360
check "with the byte back the run is green again (nothing of the damaged copy is left over)" "$(jq1 "$S/rcf.log" '[.result,.reason]')" '["ok","none"]'
h upgrade restore-check "$S/chart" -n restore-check-system --reuse-values --set sets.keycloak.serverName=src --set sets.keycloak.source.clusterName=src --wait --timeout 3m > "$S/rc.log" 2>&1 || { tail -5 "$S/rc.log"; fail "helm upgrade back to the first source"; exit 1; }

step "3l. what a Cluster made like the production one reports: PostgreSQL 18.6, bootstrap.initdb WITHOUT dataChecksums"
# Measured, not asserted: PostgreSQL 18's own initdb turns data checksums on by default; whether CloudNativePG passes that on, or switches
# it off when the field is missing, decides whether damage in a database made this way is found. The value is printed and recorded.
k apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: src3, namespace: src}
spec:
  instances: 1
  imageName: ghcr.io/cloudnative-pg/postgresql:18.6-system-trixie
  storage: {size: 1Gi}
  bootstrap:
    initdb: {database: app, owner: app, secret: {name: app-creds}}
EOF
waitFor 180 ready src cluster/src3 && D18=$(psqlx src src3-1 postgres "show data_checksums; select version()" | tr '\n' ' ') || { fail "the 18.6 Cluster did not become Ready"; k -n src get cluster src3 -o yaml | tail -20; exit 1; }
pass "a PostgreSQL 18.6 Cluster made WITHOUT initdb.dataChecksums reports: $D18"
echo "MEASURED data_checksums on PostgreSQL 18.6 without the field: ${D18%% *}"
k -n src delete cluster src3 --wait=false >/dev/null 2>&1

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
check "the bucket still holds only the two sources' serverNames (src, src2): nothing was written by the runs" "$(grep -c PRE <<<"$AWSLS")/$(grep -c 'PRE src/' <<<"$AWSLS")" "2/1"

step "5. the optional live comparison (the source stands in for the live database; it must be SELECT-only in a real install)"
k -n restore-check-system create secret generic live-ro --from-literal=host=src-rw.src.svc.cluster.local --from-literal=port=5432 \
  --from-literal=dbname=app --from-literal=user=app --from-literal=password="$SRC_PW" >/dev/null
h upgrade restore-check "$S/chart" -n restore-check-system --reuse-values --set sets.keycloak.serverName=src --set sets.keycloak.readyTimeoutSeconds=900 \
  --set sets.keycloak.live.enabled=true --set sets.keycloak.live.connectionSecret=live-ro --set sets.keycloak.live.toleranceRows=5 --set-json 'networkPolicy.keycloak.livePeers=[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"src"}}}]' --wait --timeout 3m > "$S/rc.log" 2>&1 || { tail -5 "$S/rc.log"; fail "helm upgrade (live)"; }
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
k -n restore-check-system delete secret live-ro >/dev/null
k -n restore-check-system create secret generic live-ro --from-literal=host=no-such-db.src.svc.cluster.local --from-literal=port=5432 \
  --from-literal=dbname=app --from-literal=user=app --from-literal=password="$SRC_PW" >/dev/null
run_job rc4b restore-check 360
check "a live database that cannot be reached: the job failed" "$(job_state rc4b)" "/1"
L4B=$(cat "$S/rc4b.log"); ev "$(json "$S/rc4b.log")"
check "result failed, reason live_unreachable (not verify_failed, not ok)" "$(jq1 "$S/rc4b.log" '[.result,.reason]')" '["failed","live_unreachable"]'
check "the failed line still carries the restore's evidence (backup_id and rto_seconds)" "$(jq1 "$S/rc4b.log" '[has("backup_id"), has("rto_seconds")]')" '[true,true]'
has "stderr says the copy passed its own checks" "$L4B" "the copy restored and passed its own checks"
hasnt "the live password is not in the log" "$L4B" "$SRC_PW"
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

step "7. the keycloak copy's network rule, enforced by Cilium: a foreign pod cannot reach the database port, the operator still manages the copy"
# Every restore above ran with this rule ON (the install passes it), so a copy that restores is already proof that the rule leaves the
# restore alone. Here a stand-in copy (made-up data, no archiving) stays up long enough to be probed. It is a CloudNativePG Cluster in
# the scratch namespace, so the rule selects its pods by the cnpg.io/cluster label exactly as it selects a real copy's.
NP=restore-check-scratch
check "the rule is in the scratch namespace BEFORE any copy (nothing of a copy exists yet)" "$(k -n $NP get networkpolicy restore-check-keycloak -o name 2>&1)/$(scratch_left)" "networkpolicy.networking.k8s.io/restore-check-keycloak/"
k apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: netproof, namespace: $NP}
spec:
  instances: 1
  imageName: $PG_IMAGE
  storage: {size: 1Gi}
  bootstrap:
    initdb: {database: app, owner: app}
EOF
waitFor 150 ready $NP cluster/netproof && pass "the operator brought the stand-in copy up with the rule on (it reaches the instance manager, and the instance manager reaches the API server)" || { fail "the stand-in copy is not Ready with the rule on"; k -n $NP get pods -o wide; k -n $NP get cluster netproof -o jsonpath='{.status.phase}'; }
check "the rule is older than the copy" "$([ "$(k -n $NP get networkpolicy restore-check-keycloak -o jsonpath='{.metadata.creationTimestamp}')" \< "$(k -n $NP get cluster netproof -o jsonpath='{.metadata.creationTimestamp}')" ] && echo older)" older
k -n $NP patch cluster netproof --type merge -p '{"spec":{"instances":2}}' >/dev/null
two() { [ "$(k -n $NP get cluster netproof -o jsonpath='{.status.readyInstances}')" = 2 ]; }
waitFor 150 two && pass "the operator scaled the copy to two instances: the replica streams from the primary through the rule (the copy's own pods reach each other)" || fail "the second instance did not become ready with the rule on"
PRIM=$(k -n $NP get cluster netproof -o jsonpath='{.status.currentPrimary}')
PIP=$(k -n $NP get pod "$PRIM" -o jsonpath='{.status.podIP}')
REPLICA=$(k -n $NP get pods -l cnpg.io/cluster=netproof -o name | sed 's#pod/##' | grep -v "^$PRIM$" | head -1)
ev "primary $PRIM $PIP, replica $REPLICA"
# the probes: a plain TCP connect to the port, six seconds at most; the answer is whether it connected
k create ns foreign >/dev/null
for ns in foreign $NP; do
  k -n $ns run fp --image="$PG_IMAGE" --restart=Never --command -- sleep 3600 >/dev/null
done
k -n foreign wait --for=condition=Ready pod/fp --timeout=240s >/dev/null && k -n $NP wait --for=condition=Ready pod/fp --timeout=240s >/dev/null || fail "the probe pods did not start"
conn() { # <ns> <pod> <ip> <port> -> prints connected|blocked
  if k -n "$1" exec "$2" -- timeout 6 bash -c "exec 3<>/dev/tcp/$3/$4" >/dev/null 2>&1; then echo connected; else echo blocked; fi; }
check "positive control for the probe itself: the copy's OWN replica reaches the primary's database port" "$(conn $NP "$REPLICA" "$PIP" 5432)" connected
check "a pod in another namespace cannot reach the copy's database port" "$(conn foreign fp "$PIP" 5432)" blocked
check "a pod in the SCRATCH namespace that is not part of a copy cannot either" "$(conn $NP fp "$PIP" 5432)" blocked
check "...nor the instance manager's status port" "$(conn foreign fp "$PIP" 8000)" blocked
# the positive control the proof needs: WITHOUT the rule the same pod gets in, so the refusal above is the rule's doing and nothing else
h upgrade restore-check "$S/chart" -n restore-check-system --reuse-values --set networkPolicy.enabled=false --wait --timeout 3m > "$S/rc.log" 2>&1 || fail "helm upgrade (rule off)"
check "switching the policy off removes the rule with it (it goes away with the chart's objects)" "$(k -n $NP get networkpolicy restore-check-keycloak -o name 2>&1 | grep -c 'NotFound')" 1
open_now() { [ "$(conn foreign fp "$PIP" 5432)" = connected ]; }
waitFor 30 open_now && pass "positive control: with no rule the same foreign pod DOES connect to the database port" || fail "positive control failed: the foreign pod cannot connect even without the rule, so 'blocked' above proves nothing"
h upgrade restore-check "$S/chart" -n restore-check-system --reuse-values --set networkPolicy.enabled=true --wait --timeout 3m > "$S/rc.log" 2>&1 || fail "helm upgrade (rule back on)"
shut_now() { [ "$(conn foreign fp "$PIP" 5432)" = blocked ]; }
waitFor 30 shut_now && pass "with the rule back, the same foreign pod is refused again" || fail "the rule did not close the port again"
# what the copy's own pods may open: the API server, by its port alone. Measured on this CNI: the pod reaches it by the Service address and by the
# node's address, and the one port is open to every other host too, and nothing else.
check "the copy reaches the API server by its Service address ($API_SVC:443)" "$(conn $NP "$PRIM" "$API_SVC" 443)" connected
check "the copy reaches the API server by the control plane's own address ($API_EP:$API_EP_PORT)" "$(conn $NP "$PRIM" "$API_EP" "$API_EP_PORT")" connected
check "the copy cannot reach the node's kubelet port ($API_EP:10250): only the one port is open" "$(conn $NP "$PRIM" "$API_EP" 10250)" blocked
ev "what the one port also opens: $API_EP_PORT on any other host (by design of the port form, see values.yaml)"
# the cilium form: a CiliumNetworkPolicy by entity, in place of the port peer. Measured here only (kind: the API server is a node).
h upgrade restore-check "$S/chart" -n restore-check-system --reuse-values --set networkPolicy.keycloak.apiServerEgress=cilium --wait --timeout 3m > "$S/rc.log" 2>&1 || fail "helm upgrade (cilium form)"
check "the cilium form renders a CiliumNetworkPolicy next to the standard rule" "$(k -n $NP get ciliumnetworkpolicy restore-check-keycloak-api-server -o name 2>&1 | grep -c ciliumnetworkpolicy)" 1
sleep 15
check "cilium form: the copy reaches the API server by its Service address ($API_SVC:443)" "$(conn $NP "$PRIM" "$API_SVC" 443)" connected
check "cilium form: the copy reaches the API server by the control plane's own address ($API_EP:$API_EP_PORT)" "$(conn $NP "$PRIM" "$API_EP" "$API_EP_PORT")" connected
check "cilium form: the copy cannot reach the node's kubelet port ($API_EP:10250)" "$(conn $NP "$PRIM" "$API_EP" 10250)" blocked
h upgrade restore-check "$S/chart" -n restore-check-system --reuse-values --set networkPolicy.keycloak.apiServerEgress=port --wait --timeout 3m > "$S/rc.log" 2>&1 || fail "helm upgrade (back to port form)"
k -n $NP delete cluster netproof --wait=true --timeout=180s >/dev/null 2>&1; k -n $NP delete pod fp --wait=false >/dev/null 2>&1; k delete ns foreign --wait=false >/dev/null 2>&1
gone_np() { [ -z "$(scratch_left | tr -d ' ' | sed 's#pod/fp##')" ]; }
waitFor 60 gone_np && pass "the stand-in copy is gone" || fail "the stand-in copy left: $(scratch_left)"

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
run_job sw1 restore-check-sweeper 120 sweeper
check "the sweeper job succeeded" "$(job_state sw1)" "1/"
ev "$(cat "$S/sw1.log")"
has "the sweeper reports the expired object" "$(cat "$S/sw1.log")" "restore-check-swept kind=objectstores.barmancloud.cnpg.io name=rc-planted-expired"
gone() { ! k -n restore-check-scratch get objectstore rc-planted-expired >/dev/null 2>&1; }
waitFor 30 gone && pass "the expired labelled ObjectStore is deleted" || fail "the expired labelled ObjectStore is still there"
k -n restore-check-scratch get objectstore keep-me >/dev/null 2>&1 && pass "an unlabelled ObjectStore in the scratch namespace is left alone" || fail "the sweeper deleted an unlabelled ObjectStore"
k -n src get objectstore rc-planted-elsewhere >/dev/null 2>&1 && pass "a labelled ObjectStore in another namespace is left alone" || fail "the sweeper reached another namespace"
k -n src get cluster src >/dev/null 2>&1 && pass "the source Cluster is untouched by every run" || fail "the source Cluster is gone"
