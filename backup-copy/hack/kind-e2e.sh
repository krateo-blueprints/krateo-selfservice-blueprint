#!/usr/bin/env bash
# The backup-copy path, live, on a disposable local kind cluster: the copier image built from this working tree, this chart, two S3 stores
# (RustFS), CloudNativePG 1.30.1 with plugin-barman-cloud v0.16.0 (and cert-manager, which the plugin needs).
#
#   usage: SCRATCH=<empty dir for the kubeconfig> bash backup-copy/hack/kind-e2e.sh      (from the repository root)
#
# ONE script holds the whole life of the cluster: kind create, the checks, kind delete (a trap; it verifies the cluster is gone).
# Every kubectl and helm call names --kubeconfig and --context; the default kubeconfig is never read or written. The only credentials are
# random ones this script generates for the throwaway cluster, held in memory and in cluster Secrets; none is printed.
#
# What it proves:
#   1. The two stores behave as the copier assumes: the SOURCE has no retention; the DESTINATION has versioning and Object Lock in
#      COMPLIANCE mode (a version cannot be deleted), and the destination credential can write and read but can neither list nor delete.
#   2. A real CloudNativePG Cluster archives to the source through plugin-barman-cloud; two base backups and WAL between and after them.
#      A STARTED and a FAILED backup are planted at the source.
#   3. The copier (layout barman) leaves at the destination EXACTLY the source's DONE backups and all of its WAL: the key sets are
#      equal once the planted backups are removed; backup.info is present for the two complete backups only.
#   4. A second run skips every object and writes none: every destination key still has exactly ONE version.
#   5. Layout plain, with an object of 20 MiB (multipart) and one planted at the destination with the same size and other content:
#      the run fails with reason mismatch, the planted object is untouched (one version, same bytes), every other object is copied
#      and byte-identical; a re-run fails the same way and copies nothing.
#   5d. The copier's credentials are not created by this script but declared by the chart (externalSecret) and synced by the External
#      Secrets Operator 2.14.0 from a `fake` provider store: the six declarations of three jobs make exactly two ExternalSecrets, the
#      Secrets are owned by them, and every run above reads them.
#   6. The Alerts the chart renders are admitted by the real Alert CRD (vendored, hack/crds), and an invalid one is refused.
#   5b. A destination that already holds WAL written straight there (no base backup): an identical segment is skipped, one with other
#      content is a mismatch and is left alone, the rest is copied, and no backup.info is written while a WAL is in doubt.
#   5c. A `.partial` WAL file at the source is not copied; `newest` of a barman run is the newest WAL SEGMENT, not the newest object.
#   7. Point-in-time recovery from the DESTINATION, with an identity that can only read (the recovery writes nothing: the destination
#      has the same versions after it as before): a CNPG Cluster whose ObjectStore names only the destination bucket and a credential
#      that can read it recovers to a time between two batches of rows: the rows written before are there, the ones after are not.
#   7b. Control: a copy that LACKS the WAL segment the recovery needs does not recover: the Cluster never becomes Ready.
set -uo pipefail
: "${SCRATCH:?an empty scratch directory for the kubeconfig}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
REPO=$(cd "$HERE/.." && pwd)
NAME=${NAME:-bc-e2e}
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
# RustFS 1.1.0 (S3, Object Lock, versioning, IAM users and policies) and its CLI rc v0.1.38. Both are the same bytes on Docker Hub and on
# the mirror (the digest is the proof); CI pulls the mirror.
RUSTFS_IMAGE=mirror.gcr.io/rustfs/rustfs:1.1.0@sha256:2b7ab5b97481d4670de29826b09999ec809ad94e1825cec39642023477742620
RC_IMAGE=mirror.gcr.io/rustfs/rc:v0.1.38@sha256:3c080aff53f0d3b06554fd08711d05c80be40bd7e56001874d7df5e18d5ec88a
CURL_IMAGE=mirror.gcr.io/curlimages/curl:8.24.0@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c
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
fetch() { # <url> <sha256> <file>: checked against the pinned digest before anything uses it
  curl -fsSL --retry 4 --retry-delay 3 -o "$3" "$1" || return 1
  [ "$(sha256 "$3")" = "$2" ] || { echo "sha256 of $1 is not the pinned $2"; return 1; }
}
pin_images() { # <file>: every image reference gets its digest; the file is refused if any `image:` is left without one
  local ref
  for ref in "${!DIGEST[@]}"; do REF="$ref" NEW="$ref@sha256:${DIGEST[$ref]}" perl -pi -e 's#\Q$ENV{REF}\E(?=["\x27\s]|$)#$ENV{NEW}#g' "$1"; done
  rm -f "$1.bak"
  local bare; bare=$(grep -E "image:[[:space:]]+[\"']?[a-z0-9.-]+/" "$1" | grep -v '@sha256:' || true)
  [ -z "$bare" ] || { echo "an image in $1 is not pinned by digest: $bare"; return 1; }
}
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
ready() { [ "$(k -n "$1" get "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
psqlx() { # <ns> <pod> <db> <sql>
  k -n "$1" exec -i "$2" -c postgres -- psql -X -At -v ON_ERROR_STOP=1 -U postgres -d "$3" -c "$4"; }

step "kind cluster $NAME, and the copier image built from this working tree"
kind create cluster --name "$NAME" --kubeconfig "$KC" --image "$NODE_IMAGE" --wait 180s > "$S/kind.log" 2>&1 || { tail -5 "$S/kind.log"; exit 1; }
docker build -q -t localhost/backup-copier:e2e "$REPO/backup-copier" > "$S/build.log" 2>&1 || { tail -20 "$S/build.log"; fail "docker build of the copier image"; exit 1; }
kind load docker-image localhost/backup-copier:e2e --name "$NAME" > "$S/load.log" 2>&1 || { tail -5 "$S/load.log"; fail "kind load"; exit 1; }
pass "the copier image is built and loaded into the cluster"

step "cert-manager, CloudNativePG 1.30.1, plugin-barman-cloud v0.16.0 (every manifest checked against its pinned sha256, every image pinned by digest)"
fetch "$CERT_MANAGER_URL" "$CERT_MANAGER_SHA" "$S/cert-manager.yaml" && pass "cert-manager manifest matches its pinned sha256" || { fail "cert-manager manifest"; exit 1; }
pin_images "$S/cert-manager.yaml" || { fail "cert-manager images"; exit 1; }
k apply -f "$S/cert-manager.yaml" > "$S/apply.log" 2>&1 || { tail -5 "$S/apply.log"; fail "apply cert-manager"; exit 1; }
for d in cert-manager cert-manager-cainjector cert-manager-webhook; do k -n cert-manager rollout status "deploy/$d" --timeout=300s >/dev/null || { fail "$d not rolled out"; exit 1; }; done
pass "cert-manager is up"
fetch "$CNPG_URL" "$CNPG_SHA" "$S/cnpg.yaml" && pass "CloudNativePG manifest matches its pinned sha256" || { fail "cnpg manifest"; exit 1; }
pin_images "$S/cnpg.yaml" || { fail "cnpg images"; exit 1; }
k apply --server-side -f "$S/cnpg.yaml" > "$S/apply.log" 2>&1 || { tail -5 "$S/apply.log"; fail "apply cnpg"; exit 1; }
k -n cnpg-system rollout status deploy/cnpg-controller-manager --timeout=300s >/dev/null || { fail "cnpg not rolled out"; exit 1; }
pass "CloudNativePG is up"
fetch "$PLUGIN_URL" "$PLUGIN_SHA" "$S/plugin.yaml" && pass "plugin-barman-cloud manifest matches its pinned sha256" || { fail "plugin manifest"; exit 1; }
pin_images "$S/plugin.yaml" || { fail "plugin image"; exit 1; }
sidecar_b64=$(printf '%s' "$SIDECAR_REF@sha256:$SIDECAR_DIGEST" | base64 | tr -d '\n')
yq -i "(select(.kind == \"Secret\" and .data.SIDECAR_IMAGE != null) | .data.SIDECAR_IMAGE) = \"$sidecar_b64\"" "$S/plugin.yaml"
k apply -f "$S/plugin.yaml" > "$S/apply.log" 2>&1 || { tail -5 "$S/apply.log"; fail "apply plugin"; exit 1; }
k -n cnpg-system rollout status deploy/barman-cloud --timeout=300s >/dev/null || { fail "plugin not rolled out"; exit 1; }
pass "plugin-barman-cloud is up"

step "External Secrets Operator 2.14.0, as the platform pins it (the chart from the same registry the other kind scripts use)"
ESO_VERSION=2.14.0
h upgrade --install external-secrets oci://ghcr.io/external-secrets/charts/external-secrets --version "$ESO_VERSION" -n external-secrets --create-namespace --wait --timeout 8m > "$S/eso.log" 2>&1 \
  && pass "ESO $ESO_VERSION is up" || { tail -5 "$S/eso.log"; fail "ESO install"; exit 1; }

step "two RustFS stores (source s3-src, destination s3-dst) and an admin pod with the rc CLI"
k create ns s3 >/dev/null
ROOT_SRC_PW=$(openssl rand -hex 16); ROOT_DST_PW=$(openssl rand -hex 16)
k -n s3 create secret generic root-src --from-literal=user=rootsrc --from-literal=password="$ROOT_SRC_PW" >/dev/null
k -n s3 create secret generic root-dst --from-literal=user=rootdst --from-literal=password="$ROOT_DST_PW" >/dev/null
for side in src dst; do
k apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: s3-$side, namespace: s3}
spec:
  replicas: 1
  selector: {matchLabels: {app: s3-$side}}
  template:
    metadata: {labels: {app: s3-$side}}
    spec:
      containers:
        - name: rustfs
          image: $RUSTFS_IMAGE
          ports: [{containerPort: 9000}]
          env:
            - {name: RUSTFS_ACCESS_KEY, valueFrom: {secretKeyRef: {name: root-$side, key: user}}}
            - {name: RUSTFS_SECRET_KEY, valueFrom: {secretKeyRef: {name: root-$side, key: password}}}
          readinessProbe: {tcpSocket: {port: 9000}, periodSeconds: 3}
          volumeMounts: [{name: data, mountPath: /data}]
      volumes: [{name: data, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: s3-$side, namespace: s3}
spec:
  selector: {app: s3-$side}
  ports: [{name: s3, port: 9000, targetPort: 9000}]
EOF
done
k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: rc-admin, namespace: s3}
spec:
  containers:
    - name: rc
      image: $RC_IMAGE
      command: ["sh", "-c", "sleep 7200"]
      env:
        - {name: HOME, value: /tmp}
        - {name: SRC_USER, valueFrom: {secretKeyRef: {name: root-src, key: user}}}
        - {name: SRC_PW, valueFrom: {secretKeyRef: {name: root-src, key: password}}}
        - {name: DST_USER, valueFrom: {secretKeyRef: {name: root-dst, key: user}}}
        - {name: DST_PW, valueFrom: {secretKeyRef: {name: root-dst, key: password}}}
EOF
for side in src dst; do k -n s3 rollout status "deploy/s3-$side" --timeout=240s >/dev/null || { fail "s3-$side not rolled out"; exit 1; }; done
k -n s3 wait --for=condition=Ready pod/rc-admin --timeout=180s >/dev/null || { fail "rc-admin pod"; exit 1; }
RC() { k -n s3 exec -i rc-admin -- rc "$@"; }                 # root of either store, through the aliases src/ and dst/
SH() { k -n s3 exec -i rc-admin -- sh -c "$@"; }
SRCEP=http://s3-src.s3.svc.cluster.local:9000; DSTEP=http://s3-dst.s3.svc.cluster.local:9000
waitFor 60 SH 'rc alias set src http://s3-src:9000 "$SRC_USER" "$SRC_PW" && rc alias set dst http://s3-dst:9000 "$DST_USER" "$DST_PW" && rc bucket list src && rc bucket list dst' \
  || { fail "rc cannot reach the stores"; exit 1; }
pass "both stores answer"

# Buckets and credentials. The destination: Object Lock (COMPLIANCE, one day by default) and versioning. Four users:
#   pgwriter   source, read and write (what the CNPG plugin archives with)
#   copiersrc  source, read and list (the copier's source credential)
#   copierdst  destination, PutObject and GetObject only: it can NOT list the bucket and can NOT delete (the copier's destination credential)
#   restorero  destination, GetObject and ListBucket (what a recovery needs: barman-cloud lists base/ to find a backup)
mkpol() { # <alias> <name> <json>
  k -n s3 exec rc-admin -- sh -c "printf '%s' '$3' > /tmp/$2.json" </dev/null && RC admin policy create "$1" "$2" "/tmp/$2.json" >/dev/null; }
mkuser() { # <alias> <user> <secret> <policy>
  RC admin user add "$1" "$2" "$3" >/dev/null && RC admin policy attach "$1" "$4" --user "$2" >/dev/null; }
PGW=$(openssl rand -hex 12); CPS=$(openssl rand -hex 12); CPD=$(openssl rand -hex 12); RRO=$(openssl rand -hex 12)
RC bucket create src/backups >/dev/null && RC bucket create dst/offsite --with-lock >/dev/null || { fail "bucket create"; exit 1; }
RC bucket version enable dst/offsite >/dev/null; RC retention set compliance 1d dst/offsite --default >/dev/null
mkpol src pgwriter-pol '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:*"],"Resource":["arn:aws:s3:::backups","arn:aws:s3:::backups/*"]}]}' \
 && mkpol src copiersrc-pol '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject","s3:ListBucket"],"Resource":["arn:aws:s3:::backups","arn:aws:s3:::backups/*"]}]}' \
 && mkpol dst copierdst-pol '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:PutObject","s3:GetObject"],"Resource":["arn:aws:s3:::offsite/*"]}]}' \
 && mkpol dst restorero-pol '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject","s3:ListBucket"],"Resource":["arn:aws:s3:::offsite","arn:aws:s3:::offsite/*"]}]}' \
 && mkuser src pgwriter "$PGW" pgwriter-pol && mkuser src copiersrc "$CPS" copiersrc-pol \
 && mkuser dst copierdst "$CPD" copierdst-pol && mkuser dst restorero "$RRO" restorero-pol || { fail "store policies and users"; exit 1; }
info=$(RC bucket version info dst/offsite 2>&1; RC retention info dst/offsite --default 2>&1)
has "the destination bucket has versioning enabled" "$info" "Versioning: Enabled"
has "the destination bucket has COMPLIANCE default retention" "$info" "COMPLIANCE"
# The destination credential, as the copier will use it: through a pod of rc with its own alias.
CPD_CHECK() { k -n s3 exec -i rc-admin -- sh -c 'rc alias set cd http://s3-dst:9000 copierdst "$1" >/dev/null && shift && "$@"' sh "$CPD" "$@"; }
SH 'echo probe > /tmp/probe.txt'
out=$(CPD_CHECK rc cp /tmp/probe.txt cd/offsite/probe/p.txt 2>&1); rc=$?
[ $rc -eq 0 ] && pass "the destination credential can write" || fail "the destination credential cannot write: $out"
out=$(CPD_CHECK rc ls -r cd/offsite 2>&1); rc=$?
if [ $rc -ne 0 ] && grep -qiE 'denied|forbidden|not allowed' <<<"$out"; then pass "the destination credential CANNOT list the bucket"; ev "$out"; else fail "the destination credential listed the bucket or failed otherwise (rc=$rc): $out"; fi
out=$(CPD_CHECK rc rm cd/offsite/probe/p.txt 2>&1); rc=$?
if [ $rc -ne 0 ]; then pass "the destination credential cannot delete"; ev "$out"; else fail "the destination credential deleted an object"; fi
vid=$(RC ls --versions --json dst/offsite/probe/ 2>/dev/null | jq -r '[.items[] | select(.key=="probe/p.txt")][0].version_id // empty')
if [ -n "$vid" ]; then
  out=$(RC rm --version-id "$vid" dst/offsite/probe/p.txt 2>&1); rc=$?
  left=$(RC ls --versions --json dst/offsite/probe/ 2>/dev/null | jq -r --arg v "$vid" '[.items[] | select(.version_id==$v)] | length')
  if [ $rc -ne 0 ] && [ "$left" = 1 ]; then pass "even the destination's root cannot delete a version: the retention refuses it and the version is still there"; ev "$out"; else fail "a locked version was deleted by the destination's root (rc=$rc, versions left $left): $out"; fi
else fail "no version id for the probe object: $(RC ls --versions --json dst/offsite/probe/ 2>&1 | head -c 400)"; fi

step "the source Cluster archives to the source store through the plugin; two base backups, WAL between and after, a target time between"
k create ns db >/dev/null
k -n db create secret generic s3-pgw --from-literal=ACCESS_KEY_ID=pgwriter --from-literal=ACCESS_SECRET_KEY="$PGW" >/dev/null
APP_PW=$(openssl rand -hex 16)
k -n db create secret generic app-creds --type=kubernetes.io/basic-auth --from-literal=username=app --from-literal=password="$APP_PW" >/dev/null
k apply -f - >/dev/null <<EOF
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata: {name: src-store, namespace: db}
spec:
  configuration:
    destinationPath: s3://backups/pg
    endpointURL: $SRCEP
    s3AddressingStyle: path
    s3Credentials:
      accessKeyId: {name: s3-pgw, key: ACCESS_KEY_ID}
      secretAccessKey: {name: s3-pgw, key: ACCESS_SECRET_KEY}
---
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: src, namespace: db}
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
waitFor 150 ready db cluster/src || { fail "source Cluster not Ready"; k -n db get cluster src -o yaml | tail -30; exit 1; }
pass "the source Cluster is Ready and archiving through the plugin"
psqlx db src-1 app "create table t (id serial primary key, phase text, at timestamptz default clock_timestamp()); insert into t (phase) select 'first' from generate_series(1,5)" >/dev/null || { fail "first rows"; exit 1; }
backup() { # <name>
  k apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {name: $1, namespace: db}
spec: {method: plugin, cluster: {name: src}, pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}}
EOF
  bdone() { [ "$(k -n db get backup "$1" -o jsonpath='{.status.phase}' 2>/dev/null)" = completed ]; }
  waitFor 150 bdone "$1"
}
backup base1 && pass "base backup 1 completed" || { fail "base backup 1"; k -n db get backup base1 -o yaml | tail -15; exit 1; }
psqlx db src-1 app "insert into t (phase) select 'second' from generate_series(1,10)" >/dev/null
backup base2 && pass "base backup 2 completed" || { fail "base backup 2"; k -n db get backup base2 -o yaml | tail -15; exit 1; }
psqlx db src-1 app "insert into t (phase) select 'before' from generate_series(1,10)" >/dev/null
TWAL=$(psqlx db src-1 app "select pg_walfile_name(pg_current_wal_lsn())")
sleep 2
TARGET=$(psqlx db src-1 app "select to_char(clock_timestamp() at time zone 'UTC','YYYY-MM-DD HH24:MI:SS.US') || '+00'")
sleep 2
psqlx db src-1 app "insert into t (phase) select 'after' from generate_series(1,7)" >/dev/null
sleep 1
WAL=$(psqlx db src-1 app "select pg_walfile_name(pg_switch_wal())")
archived() { local last; last=$(psqlx db src-1 postgres "select last_archived_wal from pg_stat_archiver" 2>/dev/null); [[ "$last" > "$WAL" || "$last" == "$WAL" ]]; }
waitFor 90 archived || { fail "the WAL $WAL was not archived"; exit 1; }
pass "the WAL that carries the rows written after the target time ($WAL) is archived"
ev "target time $TARGET"
BASE_IDS=$(k -n db get backups -o json | jq -r '[.items[] | select(.status.phase=="completed") | .status.backupId] | sort | join(" ")')
check "CNPG reports two completed backups" "$(wc -w <<<"$BASE_IDS" | tr -d ' ')" 2
SRC_KEYS() { RC ls -r --json "src/backups/$1" | jq -r '.items[] | select((.key|endswith("/"))|not) | .key' | sort; }

step "plant at the source: a STARTED and a FAILED backup (barman layout), and the objects of layout plain"
SH 'head -c 1024 /dev/urandom > /tmp/d.tar; printf "status=STARTED\nbackup_label=planted\n" > /tmp/started.info; printf "status=FAILED\nerror=planted\n" > /tmp/failed.info'
RC cp /tmp/d.tar src/backups/pg/src/base/20990101T000000/data.tar >/dev/null && RC cp /tmp/started.info src/backups/pg/src/base/20990101T000000/backup.info >/dev/null \
  && RC cp /tmp/d.tar src/backups/pg/src/base/20990102T000000/data.tar >/dev/null && RC cp /tmp/failed.info src/backups/pg/src/base/20990102T000000/backup.info >/dev/null \
  && pass "a STARTED (20990101T000000) and a FAILED (20990102T000000) backup are at the source" || { fail "plant backups"; exit 1; }
RC cp /tmp/d.tar src/backups/pg/src/wals/0000000100000000/000000010000000000000099.partial >/dev/null && pass "a .partial WAL file is at the source" || fail "plant .partial"
SH 'head -c 1000 /dev/urandom > /tmp/a.bin; head -c 21000000 /dev/urandom > /tmp/big.bin; head -c 777 /dev/urandom > /tmp/b.bin; head -c 777 /dev/urandom > /tmp/b-other.bin'
for f in a.bin big.bin; do RC cp "/tmp/$f" "src/backups/rec/$f" >/dev/null || { fail "plant rec/$f"; exit 1; }; done
RC cp /tmp/b.bin src/backups/rec/dir/b.bin >/dev/null || { fail "plant rec/dir/b.bin"; exit 1; }
# At the destination, before the first run: an object of the same size and other content where rec/dir/b.bin will go.
RC cp /tmp/b-other.bin dst/offsite/rec/dir/b.bin >/dev/null || { fail "plant at the destination"; exit 1; }
PLANTED_SHA=$(SH 'sha256sum /tmp/b-other.bin | cut -d" " -f1')
pass "rec/ is at the source (one 21 MB object, multipart); a different-content object is planted at the destination at rec/dir/b.bin"

step "install backup-copy (the real chart, the real Alert CRD)"
k create ns krateo-system >/dev/null 2>&1 || true
k apply -f "$HERE/hack/crds/alerts.observability.krateo.io.yaml" >/dev/null && k wait --for=condition=Established crd/alerts.observability.krateo.io --timeout=60s >/dev/null && pass "the Alert CRD (alert-provider 0.2.99) is established" || { fail "Alert CRD"; exit 1; }
k create ns backup-copy-system >/dev/null
# The credentials come from a store, as on a real cluster: ESO's `fake` provider holds them (a throwaway cluster object). The chart declares
# the ExternalSecrets; this script creates no Secret for the copier.
STORE_YAML() { cat <<EOF
apiVersion: external-secrets.io/v1
kind: ClusterSecretStore
metadata: {name: fake-store}
spec:
  provider:
    fake:
      data:
        - {key: bc-src-id, value: copiersrc}
        - {key: bc-src-secret, value: "$CPS"}
        - {key: bc-dst-id, value: copierdst}
        - {key: bc-dst-secret, value: "$CPD"}
EOF
}
applystore() { STORE_YAML | k apply -f - >/dev/null; }
waitFor 30 applystore && pass "the fake-provider ClusterSecretStore is applied" || { fail "ClusterSecretStore"; exit 1; }
ES_SRC='externalSecret: {enabled: true, storeRef: {name: fake-store}, accessKeyIdRemoteKey: bc-src-id, secretAccessKeyRemoteKey: bc-src-secret, refreshInterval: 5m}'
ES_DST='externalSecret: {enabled: true, storeRef: {name: fake-store}, accessKeyIdRemoteKey: bc-dst-id, secretAccessKeyRemoteKey: bc-dst-secret, refreshInterval: 5m}'
cat > "$S/jobs.yaml" <<EOF
image: {repository: localhost/backup-copier, tag: e2e, pullPolicy: Never}
networkPolicy: {dnsCIDRs: []}
jobs:
  - name: pg
    schedule: "0 0 1 1 *"
    layout: barman
    source:
      endpoint: $SRCEP
      bucket: backups
      prefix: pg/src
      pathStyle: true
      credentialsSecretRef: {name: copier-src}
      $ES_SRC
      egress: {to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: s3}}, podSelector: {matchLabels: {app: s3-src}}}]}
    destination:
      endpoint: $DSTEP
      bucket: offsite
      prefix: pg/src
      pathStyle: true
      forbiddenIsAbsent: true
      credentialsSecretRef: {name: copier-dst}
      $ES_DST
      egress: {to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: s3}}, podSelector: {matchLabels: {app: s3-dst}}}]}
  - name: pgseed
    schedule: "0 0 1 1 *"
    layout: barman
    source:
      endpoint: $SRCEP
      bucket: backups
      prefix: pg/src
      pathStyle: true
      credentialsSecretRef: {name: copier-src}
      $ES_SRC
      egress: {to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: s3}}, podSelector: {matchLabels: {app: s3-src}}}]}
    destination:
      endpoint: $DSTEP
      bucket: offsite
      prefix: seed/src
      pathStyle: true
      forbiddenIsAbsent: true
      credentialsSecretRef: {name: copier-dst}
      $ES_DST
      egress: {to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: s3}}, podSelector: {matchLabels: {app: s3-dst}}}]}
  - name: rec
    schedule: "0 0 1 1 *"
    layout: plain
    source:
      endpoint: $SRCEP
      bucket: backups
      prefix: rec
      pathStyle: true
      credentialsSecretRef: {name: copier-src}
      $ES_SRC
      egress: {to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: s3}}, podSelector: {matchLabels: {app: s3-src}}}]}
    destination:
      endpoint: $DSTEP
      bucket: offsite
      prefix: rec
      pathStyle: true
      forbiddenIsAbsent: true
      credentialsSecretRef: {name: copier-dst}
      $ES_DST
      egress: {to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: s3}}, podSelector: {matchLabels: {app: s3-dst}}}]}
EOF
h upgrade --install backup-copy "$S/chart" -n backup-copy-system --wait --timeout 3m -f "$S/jobs.yaml" > "$S/helm.log" 2>&1 || { tail -8 "$S/helm.log"; fail "helm install"; exit 1; }
pass "installed"
check "the six declarations of three jobs made exactly two ExternalSecrets" "$(k -n backup-copy-system get externalsecrets.external-secrets.io -o name | sort | tr '\n' ' ')" "externalsecret.external-secrets.io/copier-dst externalsecret.external-secrets.io/copier-src "
synced() { [ "$(k -n backup-copy-system get externalsecret "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
waitFor 60 synced copier-src && waitFor 60 synced copier-dst && pass "both ExternalSecrets are Ready (synced from the store)" || { fail "ExternalSecrets not Ready"; k -n backup-copy-system get externalsecrets -o yaml | tail -30; exit 1; }
for sec in copier-src copier-dst; do
  check "Secret $sec has exactly the two default keys and is owned by its ExternalSecret" "$(k -n backup-copy-system get secret $sec -o json | jq -r '(.data|keys|join(",")) + "/" + (.metadata.ownerReferences[0].kind)')" "ACCESS_KEY_ID,ACCESS_SECRET_KEY/ExternalSecret"
done
check "three CronJobs, three NetworkPolicies, six Alerts" "$(k -n backup-copy-system get cronjob,networkpolicy -o name | wc -l | tr -d ' ')/$(k -n krateo-system get alerts.observability.krateo.io -o name | wc -l | tr -d ' ')" "6/6"
check "the dedicated ServiceAccount has no RBAC bound" "$(k get rolebinding,clusterrolebinding -A -o json | jq '[.items[] | select(.subjects[]? | select(.kind=="ServiceAccount" and .name=="backup-copy" and .namespace=="backup-copy-system"))] | length')" 0
check "the ServiceAccount cannot even read a Secret" "$(k auth can-i get secrets -n backup-copy-system --as=system:serviceaccount:backup-copy-system:backup-copy)" no
one_alert() { helm template x "$S/chart" -f "$S/jobs.yaml" -s templates/alerts.yaml | yq 'select(document_index == 0) | .metadata.name = "planted-control" | .metadata.namespace = "krateo-system"'; }
good=$(one_alert | k create --dry-run=server -f - 2>&1); rc=$?
[ $rc -eq 0 ] && pass "the real Alert CRD admits the chart's Alert (positive control, server-side dry run)" || fail "the chart's Alert is refused by the CRD: $good"
bad=$(one_alert | yq '.spec.thresholdType = "sideways"' | k create --dry-run=server -f - 2>&1); rc=$?
if [ $rc -ne 0 ] && grep -qi 'thresholdType' <<<"$bad"; then pass "the real Alert CRD refuses an Alert with an invalid thresholdType (planted control)"; ev "$bad"; else fail "an invalid Alert was admitted or refused for another reason (rc=$rc): $bad"; fi

runjob() { # <job> <tag>: runs the CronJob once, leaves the result line in $S/<job>-<tag>.line and the log in .log, the job state in .state
  local j=$1 t=$2 name="bc-$1-$2"
  k -n backup-copy-system create job "$name" --from="cronjob/backup-copy-$j" >/dev/null || return 1
  jd() { local st; st=$(k -n backup-copy-system get job "$name" -o jsonpath='{.status.succeeded}/{.status.failed}' 2>/dev/null); [ "$st" = "1/" ] || [ "${st#*/}" -ge 1 ] 2>/dev/null; }
  waitFor 300 jd || { echo "job $name did not finish"; k -n backup-copy-system get pods; }
  k -n backup-copy-system get job "$name" -o jsonpath='{.status.succeeded}/{.status.failed}' > "$S/$j-$t.state" 2>/dev/null
  k -n backup-copy-system logs "job/$name" --tail=-1 > "$S/$j-$t.log" 2>&1 || true
  grep '^{"event":"krateo.backup.copy"' "$S/$j-$t.log" | tail -1 > "$S/$j-$t.line" || true
}
f() { jq -r ".$2" "$S/$1.line"; }   # a field of a run's result line

step "3. layout barman: the first run"
runjob pg r1 || { fail "run job pg"; exit 1; }
ev "$(cat "$S/pg-r1.line")"
check "the run succeeded (job Complete, exit 0)" "$(cat "$S/pg-r1.state")" "1/"
check "result ok, reason none" "$(f pg-r1 result)/$(f pg-r1 reason)" "ok/none"
check "event and job are as specified" "$(f pg-r1 event)/$(f pg-r1 job)" "krateo.backup.copy/pg"
[ "$(f pg-r1 copied)" -gt 0 ] && pass "objects were copied: $(f pg-r1 copied), $(f pg-r1 bytes) bytes" || fail "nothing was copied"
check "nothing was skipped on the first run" "$(f pg-r1 skipped)" 0
[[ "$(f pg-r1 newest)" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]] && pass "newest is RFC3339: $(f pg-r1 newest)" || fail "newest is '$(f pg-r1 newest)'"
[ -n "$(f pg-r1 run_id)" ] && pass "run_id is set: $(f pg-r1 run_id)" || fail "run_id empty"
first_line=$(head -c 120 "$S/pg-r1.log"); has "stdout carries the JSON line and stderr the free text (both in the pod log)" "$(cat "$S/pg-r1.log")" 'level=INFO'
SRC_ALL=$(SRC_KEYS pg/src); DST_ALL=$(RC ls -r --json dst/offsite/pg/src | jq -r '.items[] | select((.key|endswith("/"))|not) | .key' | sort)
SRC_DONE=$(grep -v -e '/base/20990101T000000/' -e '/base/20990102T000000/' -e '\.partial$' <<<"$SRC_ALL")
echo "      source keys $(wc -l <<<"$SRC_ALL" | tr -d ' ') (of which the planted ones $(( $(wc -l <<<"$SRC_ALL") - $(wc -l <<<"$SRC_DONE") ))), destination keys $(wc -l <<<"$DST_ALL" | tr -d ' ')"
check "the destination holds EXACTLY the source's keys minus the STARTED and FAILED backups" "$DST_ALL" "$SRC_DONE"
check "the source has all of its WAL at the destination" "$(diff <(grep '/wals/' <<<"$SRC_ALL" | grep -v '\.partial$') <(grep '/wals/' <<<"$DST_ALL") >/dev/null && echo equal)" equal
check "backup.info is at the destination for the two DONE backups only" "$(grep '/backup.info$' <<<"$DST_ALL" | sed 's#.*/base/\([^/]*\)/backup.info#\1#' | tr '\n' ' ')" "$BASE_IDS "
check "the .partial WAL file was not copied" "$(grep -c '\.partial$' <<<"$DST_ALL" || true)" 0
newest_wal=$(RC ls -r --json src/backups/pg/src/wals | jq -r '[.items[] | select(.key | test("/[0-9A-F]{24}$")) | .last_modified | sub("\\.[0-9]+";"")] | max')
check "newest is the newest WAL segment at the source (not a later base-backup file)" "$(f pg-r1 newest)" "$newest_wal"
check "nothing of the STARTED or FAILED backup is at the destination" "$(grep -c -e 20990101T000000 -e 20990102T000000 <<<"$DST_ALL" || true)" 0
has "the log says why the planted backups were left" "$(cat "$S/pg-r1.log")" "status=STARTED"
# byte-for-byte: every copied object has the source's content
mism=0; for key in $(head -40 <<<"$SRC_DONE"); do
  a=$(RC cat "src/backups/$key" | sha256sum | cut -d' ' -f1); b=$(RC cat "dst/offsite/$key" | sha256sum | cut -d' ' -f1)
  [ "$a" = "$b" ] || { mism=$((mism+1)); echo "differs: $key"; }
done
check "the first 40 destination objects are byte-identical to the source's" "$mism" 0

step "4. layout barman: the second run skips everything and writes nothing"
runjob pg r2 || { fail "run job pg r2"; exit 1; }
ev "$(cat "$S/pg-r2.line")"
check "result ok" "$(f pg-r2 result)/$(f pg-r2 reason)" "ok/none"
# The source keeps archiving, so a WAL may have arrived between the runs: copied can be above 0 only for objects the first run did not see.
total=$(wc -l <<<"$SRC_DONE" | tr -d ' ')
[ "$(f pg-r2 skipped)" -ge "$total" ] && pass "every object of the first run was skipped ($(f pg-r2 skipped) skipped, $total in the first run)" || fail "skipped $(f pg-r2 skipped), expected at least $total"
VERS=$(RC ls -r --versions --json dst/offsite/pg/src | jq -r '.items[] | select((.is_delete_marker // false)|not) | .key' | sort | uniq -c | awk '{print $1}' | sort -u | tr '\n' ' ')
check "every key at the destination has exactly ONE version (nothing was ever rewritten)" "$VERS" "1 "
check "no delete marker at the destination" "$(RC ls -r --versions --json dst/offsite/pg/src | jq '[.items[] | select(.is_delete_marker // false)] | length')" 0

step "5. layout plain: a different-content object at the destination fails the run, and is left alone"
runjob rec r1 || { fail "run job rec"; exit 1; }
ev "$(cat "$S/rec-r1.line")"
check "the job failed (exit non-zero)" "$(cat "$S/rec-r1.state")" "/1"
check "result failed, reason mismatch" "$(f rec-r1 result)/$(f rec-r1 reason)" "failed/mismatch"
check "the two other objects were copied" "$(f rec-r1 copied)" 2
check "the planted object is untouched (same bytes)" "$(RC cat dst/offsite/rec/dir/b.bin | sha256sum | cut -d' ' -f1)" "$PLANTED_SHA"
check "the planted object has one version" "$(RC ls --versions --json dst/offsite/rec/dir/ | jq '[.items[] | select(.key=="rec/dir/b.bin")] | length')" 1
check "the multipart object is byte-identical" "$(RC cat dst/offsite/rec/big.bin | sha256sum | cut -d' ' -f1)" "$(RC cat src/backups/rec/big.bin | sha256sum | cut -d' ' -f1)"
runjob rec r2 || { fail "run job rec r2"; exit 1; }
ev "$(cat "$S/rec-r2.line")"
check "a re-run fails the same way and copies nothing" "$(f rec-r2 result)/$(f rec-r2 reason)/$(f rec-r2 copied)/$(f rec-r2 skipped)" "failed/mismatch/0/2"

step "5b. a destination pre-populated with WAL (no base backup): identical is skipped, different is a mismatch and is left alone, the rest is copied"
WALS=$(grep -E '/wals/.*/[0-9A-F]{24}$' <<<"$SRC_DONE" | sort)
WA=$(sed -n 1p <<<"$WALS"); WB=$(sed -n 2p <<<"$WALS")
SIZE_B=$(RC ls -r --json "src/backups/$WB" | jq -r '.items[0].size_bytes')
SH "head -c $SIZE_B /dev/urandom > /tmp/seed-b.bin"
RC cp "src/backups/$WA" "dst/offsite/seed/src/${WA#pg/src/}" >/dev/null && RC cp /tmp/seed-b.bin "dst/offsite/seed/src/${WB#pg/src/}" >/dev/null && pass "seeded the destination with ${WA#pg/src/wals/} (identical) and ${WB#pg/src/wals/} (same size, other content)" || fail "seed"
SEED_B_SHA=$(SH 'sha256sum /tmp/seed-b.bin | cut -d" " -f1')
runjob pgseed r1 || { fail "run job pgseed"; exit 1; }
ev "$(cat "$S/pgseed-r1.line")"
check "result failed, reason mismatch" "$(f pgseed-r1 result)/$(f pgseed-r1 reason)" "failed/mismatch"
check "the identical segment was skipped" "$(f pgseed-r1 skipped)" 1
nk=$(wc -l <<<"$SRC_DONE" | tr -d ' ')
check "every other object but the two backup.info files was copied" "$(f pgseed-r1 copied)" "$((nk - 4))"
check "the different segment is untouched and has one version" "$(RC cat "dst/offsite/seed/src/${WB#pg/src/}" | sha256sum | cut -d' ' -f1)/$(RC ls --versions --json "dst/offsite/seed/src/" -r | jq --arg k "seed/src/${WB#pg/src/}" '[.items[]|select(.key==$k)]|length')" "$SEED_B_SHA/1"
check "no backup.info while a WAL segment is in doubt" "$(RC ls -r --json dst/offsite/seed/src | jq '[.items[]|select(.key|endswith("backup.info"))]|length')" 0

step "the NetworkPolicy, where the CNI enforces it"
k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: netprobe, namespace: backup-copy-system, labels: {krateo.io/backup-copy-job: pg}}
spec:
  restartPolicy: Never
  containers:
    - name: c
      image: $CURL_IMAGE
      command: ["sh", "-c", "sleep 600"]
EOF
k -n backup-copy-system wait --for=condition=Ready pod/netprobe --timeout=120s >/dev/null
probe() { k -n backup-copy-system exec netprobe -- curl -s -o /dev/null -m 6 -w '%{http_code}' "$1" 2>/dev/null; }
allowed=$(probe "$SRCEP/"); blocked=$(probe "https://kubernetes.default.svc.cluster.local/")
if [ "$blocked" = 000 ] || [ -z "$blocked" ]; then
  pass "enforced here: a pod of the job reaches the source store ($allowed) and cannot reach the API server ($blocked)"
  [ "$allowed" != 000 ] || fail "enforced, but the pod could not reach the source store either"
else
  echo "NOTE  this CNI does not enforce NetworkPolicy (the API server answered $blocked): the policy's shape is asserted by the render tests only"
fi

step "7. point-in-time recovery from the DESTINATION, with a read-only identity"
VERS_BEFORE=$(RC ls -r --versions --json dst/offsite | jq -r '.items[] | [.key,.version_id] | @tsv' | sort | sha256sum)
RESTORER_PUT() { k -n s3 exec -i rc-admin -- sh -c 'rc alias set rr http://s3-dst:9000 restorero "$1" >/dev/null && echo x > /tmp/rr.txt && rc cp /tmp/rr.txt rr/offsite/pg/src/wals/should-not-exist 2>&1' sh "$RRO"; }
out=$(RESTORER_PUT); rc=$?
if [ $rc -ne 0 ] && grep -qiE 'denied|forbidden' <<<"$out"; then pass "the recovery identity (restorero) can only read: a write is denied"; else fail "restorero could write (rc=$rc): $out"; fi
k create ns restore >/dev/null
k -n restore create secret generic s3-ro --from-literal=ACCESS_KEY_ID=restorero --from-literal=ACCESS_SECRET_KEY="$RRO" >/dev/null
k apply -f - >/dev/null <<EOF
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata: {name: offsite, namespace: restore}
spec:
  configuration:
    destinationPath: s3://offsite/pg
    endpointURL: $DSTEP
    s3AddressingStyle: path
    s3Credentials:
      accessKeyId: {name: s3-ro, key: ACCESS_KEY_ID}
      secretAccessKey: {name: s3-ro, key: ACCESS_SECRET_KEY}
---
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: restored, namespace: restore}
spec:
  instances: 1
  imageName: $PG_IMAGE
  storage: {size: 1Gi}
  bootstrap:
    recovery:
      source: origin
      database: app
      owner: app
      recoveryTarget: {targetTime: "$TARGET"}
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters: {barmanObjectName: offsite, serverName: src}
EOF
if waitFor 240 ready restore cluster/restored; then
  pass "the Cluster recovered from the destination bucket alone (its ObjectStore names $DSTEP and a credential that can read it)"
  rows=$(psqlx restore restored-1 app "select phase || '=' || count(*) from t group by phase order by phase" | tr '\n' ' ')
  check "restored rows: the ones written before the target time are there, the ones after are not" "$rows" "before=10 first=5 second=10 "
else
  fail "the recovery did not become Ready"; k -n restore get cluster restored -o yaml | tail -25; k -n restore get pods
  for p in $(k -n restore get pods -o name); do k -n restore logs "$p" --all-containers --tail=15 2>&1 | head -30; done
fi
VERS_AFTER=$(RC ls -r --versions --json dst/offsite | jq -r '.items[] | [.key,.version_id] | @tsv' | sort | sha256sum)
check "the recovery wrote nothing: the destination's keys and versions are exactly what they were" "$VERS_AFTER" "$VERS_BEFORE"
# And the recovery used the destination and nothing else: its ObjectStore is the only one in the namespace and it points at s3-dst.
check "the recovery's ObjectStore points at the destination store" "$(k -n restore get objectstore offsite -o jsonpath='{.spec.configuration.endpointURL}')" "$DSTEP"

step "7b. control: a copy that lacks the WAL segment the recovery needs does not recover"
ALLKEYS=$(RC ls -r --json dst/offsite/pg/src | jq -r '.items[] | select((.key|endswith("/"))|not) | .key' | sort)
GAPKEYS=$(grep -v "/$TWAL\$" <<<"$ALLKEYS")
check "the segment the target time falls in ($TWAL) is at the destination, so removing it is the only difference" "$(grep -c "/$TWAL\$" <<<"$ALLKEYS" || true)" 1
okc=0; for key in $GAPKEYS; do RC cp "dst/offsite/$key" "dst/offsite/gap/${key#pg/}" >/dev/null && okc=$((okc+1)); done
check "a gapped copy was built: every object of the real copy but $TWAL" "$okc" "$(wc -l <<<"$GAPKEYS" | tr -d ' ')"
k apply -f - >/dev/null <<EOF
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata: {name: gapped, namespace: restore}
spec:
  configuration:
    destinationPath: s3://offsite/gap
    endpointURL: $DSTEP
    s3AddressingStyle: path
    s3Credentials:
      accessKeyId: {name: s3-ro, key: ACCESS_KEY_ID}
      secretAccessKey: {name: s3-ro, key: ACCESS_SECRET_KEY}
---
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: gapped, namespace: restore}
spec:
  instances: 1
  imageName: $PG_IMAGE
  storage: {size: 1Gi}
  bootstrap:
    recovery:
      source: origin
      database: app
      owner: app
      recoveryTarget: {targetTime: "$TARGET"}
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters: {barmanObjectName: gapped, serverName: src}
EOF
if waitFor 90 ready restore cluster/gapped; then
  fail "the recovery from a copy with a missing WAL segment became Ready: it succeeded silently"
else
  pass "the recovery from a copy lacking $TWAL never became Ready (phase: $(k -n restore get cluster gapped -o jsonpath='{.status.phase}' 2>/dev/null))"
  logs=""; for p in $(k -n restore get pods -l cnpg.io/cluster=gapped -o name 2>/dev/null); do logs="$logs$(k -n restore logs "$p" --all-containers --tail=60 2>&1 | grep -iE 'error|fatal|not found|ended before|missing' | head -4)"; done
  ev "$logs"
fi
