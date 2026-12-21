#!/usr/bin/env bash
# The locked-versions layout and `backup-copier restore`, live, on a disposable local kind cluster: the copier image built from this working
# tree, this chart, and two RustFS stores (S3 Object Lock, versioning) standing in for the in-cluster store and the off-site store.
#
#   usage: SCRATCH=<empty dir for the kubeconfig> bash backup-copy/hack/kind-e2e-locked.sh      (from the repository root)
#
# Like kind-e2e.sh: one script holds the life of the cluster (create, checks, delete in a trap), every kubectl/helm call names its
# kubeconfig and context, the only credentials are random ones generated here for the throwaway cluster and none is printed.
# It needs no CloudNativePG, cert-manager or External Secrets Operator: the credentials are plain Secrets the chart references.
#
# What it proves:
#   1. Source: a bucket with Object Lock (COMPLIANCE, default retention) and versioning holds three versions of one key, one version of
#      another, and a key that was deleted (a delete marker over one version). The copier's destination credential can write and read but
#      can not list or delete.
#   2. Layout locked-versions copies EVERY version once (a delete marker is not copied): the destination holds objects/<key>/<version> for
#      each, each with its own bytes, each with exactly one version; and ONE manifest listing each with key, source version id, sha256,
#      size, lock mode and retain-until (the sha256 is that of the bytes at the destination).
#   3. A second run writes nothing (no object, no manifest). A new version at the source is copied alone and listed by a second manifest.
#   4. `backup-copier restore` writes every version into a FRESH Object Lock bucket, oldest first, so the newest is the latest, each with
#      COMPLIANCE and the original retain-until (a version of the restored bucket can not be deleted), with the same bytes.
#   5. `restore` refuses a bucket that is not Object Lock enabled, and one that is not empty, and writes nothing there.
set -uo pipefail
: "${SCRATCH:?an empty scratch directory for the kubeconfig}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
REPO=$(cd "$HERE/.." && pwd)
NAME=${NAME:-bc-lock-e2e}
KC="$SCRATCH/kubeconfig"; CTX="kind-$NAME"
k() { kubectl --kubeconfig "$KC" --context "$CTX" "$@"; }
h() { helm --kubeconfig "$KC" --kube-context "$CTX" "$@"; }

NODE_IMAGE=mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# The same RustFS and rc images, by digest, as kind-e2e.sh.
RUSTFS_IMAGE=mirror.gcr.io/rustfs/rustfs:1.1.0@sha256:2b7ab5b97481d4670de29826b09999ec809ad94e1825cec39642023477742620
RC_IMAGE=mirror.gcr.io/rustfs/rc:v0.1.38@sha256:3c080aff53f0d3b06554fd08711d05c80be40bd7e56001874d7df5e18d5ec88a

COPIER_IMAGE=localhost/backup-copier:e2e   # built from this working tree and loaded into kind, never pulled (hence imagePullPolicy Never)
N=0 FAILS=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
ev() { echo "      evidence: $(echo "$*" | tr '\n' ' ' | cut -c1-1500)"; }
step() { echo; echo "== $* =="; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (want '$3', got '$2')"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then pass "$1"; else fail "$1 (no '$3' in: $(head -c 600 <<<"$2"))"; fi; }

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
for t in kind helm kubectl jq openssl docker; do command -v "$t" >/dev/null || { echo "need $t"; exit 2; }; done
S=$(mktemp -d); export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
cp -R "$HERE" "$S/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$S/chart/Chart.yaml"
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }

step "kind cluster $NAME, and the copier image built from this working tree"
kind create cluster --name "$NAME" --kubeconfig "$KC" --image "$NODE_IMAGE" --wait 180s > "$S/kind.log" 2>&1 || { tail -5 "$S/kind.log"; exit 1; }
docker build -q -t "$COPIER_IMAGE" "$REPO/backup-copier" > "$S/build.log" 2>&1 || { tail -20 "$S/build.log"; fail "docker build of the copier image"; exit 1; }
kind load docker-image "$COPIER_IMAGE" --name "$NAME" > "$S/load.log" 2>&1 || { tail -5 "$S/load.log"; fail "kind load"; exit 1; }
pass "the copier image is built and loaded into the cluster"

step "two RustFS stores (source s3-src, destination s3-dst) and an admin pod with the rc CLI"
k create ns s3 >/dev/null
ROOT_SRC_PW=$(openssl rand -hex 16); ROOT_DST_PW=$(openssl rand -hex 16)
k -n s3 create secret generic root-src --from-literal=user=rootsrc --from-literal=password="$ROOT_SRC_PW" >/dev/null
k -n s3 create secret generic root-dst --from-literal=user=rootdst --from-literal=password="$ROOT_DST_PW" >/dev/null
for side in src dst; do
k apply -f - >/dev/null <<YAML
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
YAML
done
k apply -f - >/dev/null <<YAML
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
YAML
for side in src dst; do k -n s3 rollout status "deploy/s3-$side" --timeout=240s >/dev/null || { fail "s3-$side not rolled out"; exit 1; }; done
k -n s3 wait --for=condition=Ready pod/rc-admin --timeout=180s >/dev/null || { fail "rc-admin pod"; exit 1; }
RC() { k -n s3 exec -i rc-admin -- rc "$@"; }
RCN() { k -n s3 exec rc-admin -- rc "$@" </dev/null; }   # no stdin: for use inside `while read` loops, where `exec -i` would eat the loop's input
SH() { k -n s3 exec -i rc-admin -- sh -c "$@"; }
SRCEP=http://s3-src.s3.svc.cluster.local:9000; DSTEP=http://s3-dst.s3.svc.cluster.local:9000
waitFor 60 SH 'rc alias set src http://s3-src:9000 "$SRC_USER" "$SRC_PW" && rc alias set dst http://s3-dst:9000 "$DST_USER" "$DST_PW" && rc bucket list src && rc bucket list dst' \
  || { fail "rc cannot reach the stores"; exit 1; }
pass "both stores answer"

# Buckets: the source `recsrc` and the off-site `offsite`, both Object Lock (COMPLIANCE, one day by default) and versioned; `restored`, a
# fresh locked bucket for the restore; `unlocked`, a bucket without Object Lock. Users:
#   lcsrc      source: read, list, versions and retention (the copier's source credential)
#   lcdst      destination: PutObject and GetObject only (the copier's destination credential: no list, no delete)
#   lrread     destination: read and list (what a restore reads the copy with)
#   lrwrite    the restore target buckets: write with Object Lock headers, read versions
# the policy travels as an argument, not on stdin: `kubectl exec -i` sometimes starts the command before the stream is attached, and the file
# was then empty ("Policy file is not valid JSON"). The JSON has no single quote.
mkpol() { k -n s3 exec rc-admin -- sh -c "printf '%s' '$3' > /tmp/$2.json" </dev/null && RC admin policy create "$1" "$2" "/tmp/$2.json" >/dev/null; }
mkuser() { RC admin user add "$1" "$2" "$3" >/dev/null && RC admin policy attach "$1" "$4" --user "$2" >/dev/null; }
LCS=$(openssl rand -hex 12); LCD=$(openssl rand -hex 12); LRR=$(openssl rand -hex 12); LRW=$(openssl rand -hex 12)
RC bucket create src/recsrc --with-lock >/dev/null && RC bucket create dst/offsite --with-lock >/dev/null \
 && RC bucket create dst/restored --with-lock >/dev/null && RC bucket create dst/restored2 --with-lock >/dev/null && RC bucket create dst/unlocked >/dev/null || { fail "bucket create"; exit 1; }
RC bucket create src/lhsrc --with-lock >/dev/null && RC bucket version enable src/lhsrc >/dev/null || { fail "bucket lhsrc"; exit 1; }  # Object Lock, versioned, NO default retention: a version there can have a legal hold and no retention
RC bucket version enable src/recsrc >/dev/null; RC retention set compliance 1d src/recsrc --default >/dev/null
RC bucket version enable dst/offsite >/dev/null; RC retention set compliance 1d dst/offsite --default >/dev/null
RC bucket version enable dst/restored >/dev/null; RC bucket version enable dst/restored2 >/dev/null
mkpol src lcsrc-pol '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject","s3:GetObjectVersion","s3:GetObjectRetention","s3:GetObjectLegalHold","s3:ListBucket","s3:ListBucketVersions"],"Resource":["arn:aws:s3:::recsrc","arn:aws:s3:::recsrc/*","arn:aws:s3:::lhsrc","arn:aws:s3:::lhsrc/*"]}]}' \
 && mkpol dst lcdst-pol '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:PutObject","s3:GetObject"],"Resource":["arn:aws:s3:::offsite/*"]}]}' \
 && mkpol dst lrread-pol '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject","s3:ListBucket"],"Resource":["arn:aws:s3:::offsite","arn:aws:s3:::offsite/*"]}]}' \
 && mkpol dst lrwrite-pol '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:PutObject","s3:PutObjectRetention","s3:GetObject","s3:GetObjectVersion","s3:GetObjectRetention","s3:PutObjectLegalHold","s3:GetObjectLegalHold","s3:ListBucket","s3:ListBucketVersions","s3:GetBucketObjectLockConfiguration"],"Resource":["arn:aws:s3:::restored","arn:aws:s3:::restored/*","arn:aws:s3:::restored2","arn:aws:s3:::restored2/*","arn:aws:s3:::unlocked","arn:aws:s3:::unlocked/*"]}]}' \
 && mkuser src lcsrc "$LCS" lcsrc-pol && mkuser dst lcdst "$LCD" lcdst-pol && mkuser dst lrread "$LRR" lrread-pol && mkuser dst lrwrite "$LRW" lrwrite-pol \
 || { fail "store policies and users"; exit 1; }
info=$(RC bucket version info src/recsrc 2>&1; RC retention info src/recsrc --default 2>&1; RC bucket version info dst/offsite 2>&1; RC retention info dst/offsite --default 2>&1)
has "the source bucket has Object Lock COMPLIANCE default retention" "$info" "COMPLIANCE"
has "the buckets are versioned" "$info" "Versioning: Enabled"

step "the source: three versions of rec/a.bin, one of rec/dir/b.bin, a deleted key (a delete marker over one version)"
put() { SH "printf '%s' '$2' > /tmp/obj && rc cp /tmp/obj src/recsrc/$1" >/dev/null; }
put rec/a.bin "first version of a"; sleep 1.1; put rec/a.bin "second version of a, longer"; sleep 1.1; put rec/a.bin "third"
put rec/dir/b.bin "bee"; put rec/gone.bin "this key is deleted afterwards"
RC rm src/recsrc/rec/gone.bin >/dev/null 2>&1
BV=$(RC ls -r --versions --json src/recsrc/rec/dir 2>/dev/null | jq -r '.items[] | select(.key=="rec/dir/b.bin") | .version_id')
RC legalhold set --version-id "$BV" src/recsrc/rec/dir/b.bin >/dev/null 2>&1
SRC_VERS=$(RC ls -r --versions --json src/recsrc/rec 2>/dev/null)
ev "$(jq -c '[.items[] | {key, version_id, is_delete_marker, size_bytes}]' <<<"$SRC_VERS")"
check "the source holds 5 versions and 1 delete marker" "$(jq '[.items[] | select(.is_delete_marker // false | not)] | length' <<<"$SRC_VERS")/$(jq '[.items[] | select(.is_delete_marker // false)] | length' <<<"$SRC_VERS")" "5/1"
CPD_CHECK() { k -n s3 exec -i rc-admin -- sh -c 'rc alias set cd http://s3-dst:9000 lcdst "$1" >/dev/null && shift && "$@"' sh "$LCD" "$@"; }
out=$(CPD_CHECK rc ls -r cd/offsite 2>&1); rc=$?
if [ $rc -ne 0 ] && grep -qiE 'denied|forbidden|not allowed' <<<"$out"; then pass "the destination credential CANNOT list the bucket"; ev "$out"; else fail "the destination credential listed the bucket or failed otherwise (rc=$rc): $out"; fi

step "the chart: one job, layout locked-versions"
k create ns backup-copy-system >/dev/null
k -n backup-copy-system create secret generic copier-src --from-literal=ACCESS_KEY_ID=lcsrc --from-literal=ACCESS_SECRET_KEY="$LCS" >/dev/null
k -n backup-copy-system create secret generic copier-dst --from-literal=ACCESS_KEY_ID=lcdst --from-literal=ACCESS_SECRET_KEY="$LCD" >/dev/null
k -n backup-copy-system create secret generic restore-read --from-literal=ACCESS_KEY_ID=lrread --from-literal=ACCESS_SECRET_KEY="$LRR" >/dev/null
k -n backup-copy-system create secret generic restore-write --from-literal=ACCESS_KEY_ID=lrwrite --from-literal=ACCESS_SECRET_KEY="$LRW" >/dev/null
APIIP=$(k -n default get endpoints kubernetes -o jsonpath='{.subsets[0].addresses[0].ip}'); APIPORT=$(k -n default get endpoints kubernetes -o jsonpath='{.subsets[0].ports[0].port}')   # the control plane as the CNI sees it: the lease
cat > "$S/jobs.yaml" <<YAML
image: {repository: localhost/backup-copier, tag: e2e, pullPolicy: Never}
alerts: {enabled: false}
networkPolicy: {apiServer: {cidrs: ["$APIIP/32"], port: $APIPORT}}
# A copy that cannot finish in seconds on any runner: the two-Job step needs the first run to be inside its copy for long enough to be observed.
resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {cpu: 100m, memory: 256Mi}}
jobs:
  - name: rec
    schedule: "0 0 1 1 *"
    layout: locked-versions
    source:
      endpoint: $SRCEP
      bucket: recsrc
      prefix: rec
      pathStyle: true
      credentialsSecretRef: {name: copier-src}
      egress: {to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: s3}}, podSelector: {matchLabels: {app: s3-src}}}]}
    destination:
      endpoint: $DSTEP
      bucket: offsite
      prefix: locked
      pathStyle: true
      forbiddenIsAbsent: true
      conditionalWrite: ifNoneMatch
      credentialsSecretRef: {name: copier-dst}
      egress: {to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: s3}}, podSelector: {matchLabels: {app: s3-dst}}}]}
  - name: lh
    schedule: "0 0 1 1 *"
    layout: locked-versions
    source:
      endpoint: $SRCEP
      bucket: lhsrc
      prefix: lh
      pathStyle: true
      credentialsSecretRef: {name: copier-src}
      egress: {to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: s3}}, podSelector: {matchLabels: {app: s3-src}}}]}
    destination:
      endpoint: $DSTEP
      bucket: offsite
      prefix: lockedlh
      pathStyle: true
      forbiddenIsAbsent: true
      conditionalWrite: ifNoneMatch
      credentialsSecretRef: {name: copier-dst}
      egress: {to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: s3}}, podSelector: {matchLabels: {app: s3-dst}}}]}
YAML
h upgrade --install backup-copy "$S/chart" -n backup-copy-system --wait --timeout 3m -f "$S/jobs.yaml" > "$S/helm.log" 2>&1 || { tail -8 "$S/helm.log"; fail "helm install"; exit 1; }
pass "installed"

runjob() { # <tag> [job, default rec]
  local name="bc-${2:-rec}-$1"
  k -n backup-copy-system create job "$name" --from="cronjob/backup-copy-${2:-rec}" >/dev/null || return 1
  jd() { local st; st=$(k -n backup-copy-system get job "$name" -o jsonpath='{.status.succeeded}/{.status.failed}' 2>/dev/null); [ "$st" = "1/" ] || [ "${st#*/}" -ge 1 ] 2>/dev/null; }
  waitFor 300 jd || { echo "job $name did not finish"; k -n backup-copy-system get pods; }
  k -n backup-copy-system get job "$name" -o jsonpath='{.status.succeeded}/{.status.failed}' > "$S/$1.state" 2>/dev/null
  k -n backup-copy-system logs "job/$name" --tail=-1 > "$S/$1.log" 2>&1 || true
  grep '^{"event":"krateo.backup.copy"' "$S/$1.log" | tail -1 > "$S/$1.line" || true
}
f() { jq -r ".$2" "$S/$1.line"; }
dstkeys() { RC ls -r --versions --json dst/offsite/locked/ | jq -r '.items[] | select((.key|endswith("/"))|not) | select(.is_delete_marker // false | not) | .key' | sort; }

step "2. the first run copies every version, writes one manifest"
runjob r1 || { fail "run job"; exit 1; }
ev "$(cat "$S/r1.line")"
check "the run succeeded" "$(cat "$S/r1.state")" "1/"
check "result ok, reason none, 5 copied, 0 skipped" "$(f r1 result)/$(f r1 reason)/$(f r1 copied)/$(f r1 skipped)" "ok/none/5/0"
KEYS=$(dstkeys); ev "$KEYS"
check "the destination holds 5 version objects, 1 manifest, the versions-seen marker and one index state per key, nothing else" "$(grep -c '^locked/objects/' <<<"$KEYS")/$(grep -c '^locked/_manifests/' <<<"$KEYS")/$(grep -c '^locked/_state/versions-seen$' <<<"$KEYS")/$(grep -c '^locked/_index/[0-9a-f]\{64\}/000001.json$' <<<"$KEYS")/$(wc -l <<<"$KEYS" | tr -d ' ')" "5/1/1/3/10"
check "the three versions of a.bin are three destination objects" "$(grep -c '^locked/objects/a.bin/' <<<"$KEYS" || true)" 3
check "the deleted key's version is copied, its delete marker is not" "$(grep -c '^locked/objects/gone.bin/' <<<"$KEYS" || true)" 1
check "every destination key has exactly ONE version" "$(RC ls -r --versions --json dst/offsite/locked/ | jq -r '.items[] | select(.is_delete_marker // false | not) | .key' | sort | uniq -c | awk '{print $1}' | sort -u | tr '\n' ' ')" "1 "
MKEY=$(grep '^locked/_manifests/' <<<"$KEYS")
RC cat "dst/offsite/$MKEY" > "$S/manifest1.json"
ev "$(jq -c . "$S/manifest1.json" | head -c 1400)"
check "the manifest records the legal hold of b.bin (ON) and none for the others" "$(jq -r '[.versions[] | select(.legal_hold == "ON") | .key] | join(",")' "$S/manifest1.json")" "dir/b.bin"
check "the manifest says its format, job and run" "$(jq -r '.format + " " + .job' "$S/manifest1.json")" "krateo.backup.manifest/v1 rec"
check "the manifest lists the 5 versions, all copied" "$(jq -r '[.versions[] | .status] | unique | join(",")' "$S/manifest1.json")/$(jq '.versions | length' "$S/manifest1.json")" "copied/5"
mism=0; seen=0
while read -r key ver size; do
  seen=$((seen+1))
  e=$(jq -c --arg k "${key#rec/}" --arg v "$ver" '.versions[] | select(.key==$k and .source_version_id==$v)' "$S/manifest1.json")
  [ -n "$e" ] || { echo "no entry for $key $ver"; mism=$((mism+1)); continue; }
  dsha=$(RCN cat "dst/offsite/locked/objects/${key#rec/}/$ver" | sha256sum | cut -d' ' -f1)
  now=$(date -u +%s); until=$(jq -r .retain_until <<<"$e"); untilts=$(date -u -d "$until" +%s 2>/dev/null || date -u -j -f %Y-%m-%dT%H:%M:%SZ "$until" +%s 2>/dev/null || echo 0)
  [ "$(jq -r '.sha256' <<<"$e")" = "$dsha" ] && [ "$(jq -r .size <<<"$e")" = "$size" ] && [ "$(jq -r .lock_mode <<<"$e")" = COMPLIANCE ] \
    && [ "$untilts" -gt "$now" ] && [ "$untilts" -le $((now + 90000)) ] || { echo "entry differs: $e (destination sha $dsha, source size $size)"; mism=$((mism+1)); }
done < <(jq -r '.items[] | select(.is_delete_marker // false | not) | "\(.key) \(.version_id) \(.size_bytes)"' <<<"$SRC_VERS")
check "each of the 5 manifest entries has the source version id, size, COMPLIANCE, a retain-until within the day, and the sha256 of the bytes AT THE DESTINATION" "$seen/$mism" "5/0"
check "the copy of the first version of a.bin has the first version's bytes" "$(RC cat "dst/offsite/locked/objects/a.bin/$(jq -r '[.items[] | select(.key=="rec/a.bin")] | sort_by(.last_modified)[0].version_id' <<<"$SRC_VERS")")" "first version of a"

step "3. a second run writes nothing; a new version is copied alone"
runjob r2 || { fail "run job r2"; exit 1; }
ev "$(cat "$S/r2.line")"
check "result ok, 0 copied, 5 skipped" "$(f r2 result)/$(f r2 copied)/$(f r2 skipped)" "ok/0/5"
check "still 10 objects at the destination" "$(dstkeys | wc -l | tr -d ' ')" 10
put rec/a.bin "fourth version of a"
runjob r3 || { fail "run job r3"; exit 1; }
ev "$(cat "$S/r3.line")"
check "result ok, 1 copied, 5 skipped" "$(f r3 result)/$(f r3 copied)/$(f r3 skipped)" "ok/1/5"
check "two manifests, 4 version objects of a.bin and gone/b" "$(dstkeys | grep -c '^locked/_manifests/')/$(dstkeys | grep -c '^locked/objects/')" "2/6"
M2=$(dstkeys | grep '^locked/_manifests/' | tail -1); RC cat "dst/offsite/$M2" > "$S/manifest2.json"
check "the second manifest lists only the new version" "$(jq -r '[.versions[] | .key + ":" + .status] | join(",")' "$S/manifest2.json")" "a.bin:copied"

step "3b. a retention extended at the source is recorded as the next write-once state, once"
A1=$(jq -r '[.items[] | select(.key=="rec/a.bin")] | sort_by(.last_modified)[0].version_id' <<<"$SRC_VERS")
EXT=$(date -u -v+3d +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+3 days' +%Y-%m-%dT%H:%M:%SZ)
RC retention set compliance "$EXT" --version-id "$A1" src/recsrc/rec/a.bin >/dev/null 2>&1 && pass "extended the retention of the first a.bin version to $EXT at the source" || fail "could not extend the retention at the source"
runjob r4 || { fail "run job r4"; exit 1; }
ev "$(cat "$S/r4.line")"
check "result ok, nothing copied, one lock update" "$(f r4 result)/$(f r4 copied)/$(f r4 lock_updates)" "ok/0/1"
check "the lock state 2 of that version is a write-once object at the destination" "$(dstkeys | grep -c "^locked/_locks/objects/a.bin/$A1/000002$")" 1
runjob r5 || { fail "run job r5"; exit 1; }
check "an unchanged source records no new state" "$(f r5 lock_updates)/$(dstkeys | grep -c '^locked/_locks/')" "null/1"

step "3c. a version with a legal hold and NO retention is recorded with its hold (the store answers 404 to its retention)"
SH "printf 'held' > /tmp/obj && rc cp /tmp/obj src/lhsrc/lh/held.bin" >/dev/null
HV=$(RC ls -r --versions --json src/lhsrc/lh 2>/dev/null | jq -r '.items[] | select(.key=="lh/held.bin") | .version_id')
RC legalhold set --version-id "$HV" src/lhsrc/lh/held.bin >/dev/null 2>&1 && pass "legal hold set on a version that has no retention" || fail "legal hold set"
RRET=$(RCN retention info --json --version-id "$HV" src/lhsrc/lh/held.bin 2>&1); ev "$RRET"
runjob h1 lh || { fail "run job h1"; exit 1; }
ev "$(cat "$S/h1.line")"
check "the run copied the version" "$(f h1 result)/$(f h1 copied)" "ok/1"
HM=$(RC ls -r --json dst/offsite/lockedlh/_manifests/ 2>/dev/null | jq -r '.items[0].key')
RC cat "dst/offsite/lockedlh/_manifests/${HM##*/}" > "$S/manifestlh.json"
ev "$(jq -c . "$S/manifestlh.json" | head -c 800)"
check "the manifest records the legal hold ON and no lock mode" "$(jq -r '.versions[0] | (.lock_mode // "") + "/" + (.legal_hold // "") + "/" + (.retain_until // "")' "$S/manifestlh.json")" "/ON/"

step "4. restore into a fresh Object Lock bucket"
runrestore() { # <tag> <target bucket> [copy prefix, default locked] [uncovered refuse|skip] [resume true|false]: the copier image, subcommand restore, read credential for the copy, write credential for the target
  local name="restore-$1"
  k apply -f - >/dev/null <<YAML
apiVersion: batch/v1
kind: Job
metadata: {name: $name, namespace: backup-copy-system}
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: restore
          image: $COPIER_IMAGE
          imagePullPolicy: Never
          args: ["restore"]
          env:
            - {name: SRC_ENDPOINT, value: "$DSTEP"}
            - {name: SRC_BUCKET, value: offsite}
            - {name: SRC_PREFIX, value: ${3:-locked}}
            - {name: SRC_PATH_STYLE, value: "true"}
            - {name: SRC_ACCESS_KEY_ID, valueFrom: {secretKeyRef: {name: restore-read, key: ACCESS_KEY_ID}}}
            - {name: SRC_SECRET_ACCESS_KEY, valueFrom: {secretKeyRef: {name: restore-read, key: ACCESS_SECRET_KEY}}}
            - {name: DST_ENDPOINT, value: "$DSTEP"}
            - {name: DST_BUCKET, value: $2}
            - {name: DST_PATH_STYLE, value: "true"}
            - {name: DST_ACCESS_KEY_ID, valueFrom: {secretKeyRef: {name: restore-write, key: ACCESS_KEY_ID}}}
            - {name: DST_SECRET_ACCESS_KEY, valueFrom: {secretKeyRef: {name: restore-write, key: ACCESS_SECRET_KEY}}}
            - {name: RESTORE_UNCOVERED, value: "${4:-refuse}"}
            - {name: RESTORE_RESUME, value: "${5:-false}"}
YAML
  rj() { local st; st=$(k -n backup-copy-system get job "$name" -o jsonpath='{.status.succeeded}/{.status.failed}' 2>/dev/null); [ "$st" = "1/" ] || [ "${st#*/}" -ge 1 ] 2>/dev/null; }
  waitFor 150 rj || echo "job $name did not finish"
  k -n backup-copy-system get job "$name" -o jsonpath='{.status.succeeded}/{.status.failed}' > "$S/$1.state" 2>/dev/null
  k -n backup-copy-system logs "job/$name" --tail=-1 > "$S/$1.log" 2>&1 || true
  grep '^{"event":"krateo.backup.restore"' "$S/$1.log" | tail -1 > "$S/$1.line" || true
}
runrestore ok restored
ev "$(cat "$S/ok.line")"
check "the restore job succeeded" "$(cat "$S/ok.state")" "1/"
check "result ok, 6 restored, 3 manifests (none unusable), no expired lock" "$(f ok result)/$(f ok restored)/$(f ok manifests)/$(f ok manifests_invalid)/$(f ok lock_expired)" "ok/6/3/0/0"
RV=$(RC ls -r --versions --json dst/restored 2>/dev/null)
check "the restored bucket holds 4 versions of a.bin and one each of dir/b.bin and gone.bin" "$(jq -r '[.items[] | select(.is_delete_marker // false | not) | .key] | sort | group_by(.) | map("\(.[0]) \(length)") | join(",")' <<<"$RV")" "a.bin 4,dir/b.bin 1,gone.bin 1"
check "the latest a.bin is the newest version's content" "$(RC cat dst/restored/a.bin)" "fourth version of a"
# the store lists newest first; last_modified has a one-second resolution and the restore writes faster than that, so it cannot order them
check "the versions of a.bin have the sources' content, oldest first" "$(jq -r '[.items[] | select(.key=="a.bin" and (.is_delete_marker // false | not))] | reverse | .[].version_id' <<<"$RV" | while read -r v; do RCN object show --version-id "$v" dst/restored/a.bin 2>/dev/null | head -c 14; echo; done | tr '\n' '|')" "first version |second version|third|fourth version|"
# each restored version is locked: the store refuses to delete it
locked=0; total=0
for v in $(jq -r '.items[] | select(.is_delete_marker // false | not) | .version_id' <<<"$RV"); do
  total=$((total+1)); key=$(jq -r --arg v "$v" '.items[] | select(.version_id==$v) | .key' <<<"$RV")
  RC rm --version-id "$v" "dst/restored/$key" >/dev/null 2>&1
  [ "$(RC ls -r --versions --json dst/restored 2>/dev/null | jq --arg v "$v" '[.items[] | select(.version_id==$v)] | length')" = 1 ] && locked=$((locked+1))
done
check "every restored version survived a delete attempt (its COMPLIANCE retention was re-applied)" "$locked/$total" "6/6"
RINFO=$(RC retention info --version-id "$(jq -r '[.items[] | select(.key=="a.bin")][0].version_id' <<<"$RV")" dst/restored/a.bin 2>&1)
ev "$RINFO"
has "the retention of a restored version says COMPLIANCE" "$RINFO" "COMPLIANCE"
# the retain-until of every restored version is the source version's own (the key and date pairs of both buckets are equal)
# the copy records a retain-until in whole seconds, rounded UP (never shorter than the source's): the source's date is rounded the same way here
retdate() { RCN retention info --json --version-id "$2" "$1" 2>/dev/null | jq -r '[.. | strings | select(test("^20[0-9]{2}-[0-9]{2}-[0-9]{2}T"))][0] // empty' | python3 -c '
import re, sys, datetime as d
s = sys.stdin.read().strip()
m = re.match(r"^(.*:\d\d)(?:\.(\d+))?Z$", s)
if m:
    t = d.datetime.strptime(m.group(1), "%Y-%m-%dT%H:%M:%S")
    if m.group(2) and int(m.group(2)) > 0:
        t += d.timedelta(seconds=1)
    s = t.strftime("%Y-%m-%dT%H:%M:%SZ")
print(s)'; }
SRC_NOW=$(RC ls -r --versions --json src/recsrc/rec 2>/dev/null)
SRC_PAIRS=$(jq -r '.items[] | select(.is_delete_marker // false | not) | "\(.key) \(.version_id)"' <<<"$SRC_NOW" | while read -r key v; do echo "${key#rec/} $(retdate "src/recsrc/$key" "$v")"; done | sort)
RST_PAIRS=$(jq -r '.items[] | select(.is_delete_marker // false | not) | "\(.key) \(.version_id)"' <<<"$RV" | while read -r key v; do echo "$key $(retdate "dst/restored/$key" "$v")"; done | sort)
ev "$RST_PAIRS"
check "every one of the 6 restored versions has the source's own retain-until now, the extension included (the pairs of both buckets are equal)" "$(grep -c ' 20' <<<"$RST_PAIRS")/$(comm -12 <(echo "$SRC_PAIRS") <(echo "$RST_PAIRS") | wc -l | tr -d ' ')" "6/6"
check "the extended date is among them" "$(grep -c "$EXT" <<<"$RST_PAIRS")" 1
BR=$(jq -r '.items[] | select(.key=="dir/b.bin") | .version_id' <<<"$RV")
LH=$(RCN legalhold info --json --version-id "$BR" dst/restored/dir/b.bin 2>&1)
check "the legal hold of b.bin is ON in the restored bucket" "$(jq -r '.data.items[0].legal_hold' <<<"$LH" 2>/dev/null)" "true"

step "5. restore refuses a bucket without Object Lock, and one that is not empty"
runrestore nolock unlocked
ev "$(cat "$S/nolock.line")"
check "not Object Lock enabled: the job failed with reason refused" "$(cat "$S/nolock.state")/$(f nolock result)/$(f nolock reason)/$(f nolock restored)" "/1/failed/refused/0"
check "nothing was written to the unlocked bucket" "$(RC ls -r --versions --json dst/unlocked 2>/dev/null | jq '[.items[]] | length')" 0
before=$(RC ls -r --versions --json dst/restored | jq '[.items[]] | length')
runrestore again restored
ev "$(cat "$S/again.line")"
check "not empty: the job failed with reason refused" "$(cat "$S/again.state")/$(f again result)/$(f again reason)/$(f again restored)" "/1/failed/refused/0"
check "nothing was added to the restored bucket" "$(RC ls -r --versions --json dst/restored | jq '[.items[]] | length')" "$before"

step "6. restore of nothing, and of a copy with an object no manifest lists, fails by name and writes nothing"
runrestore noprefix restored2 nothing-here
ev "$(cat "$S/noprefix.line")"
check "a prefix with no manifest: failed, reason manifest, nothing restored" "$(cat "$S/noprefix.state")/$(f noprefix result)/$(f noprefix reason)/$(f noprefix restored)" "/1/failed/manifest/0"
SH "printf late > /tmp/late" && RC cp /tmp/late dst/offsite/locked/objects/late.bin/x1 >/dev/null && pass "planted an object no manifest lists (a run that died before its manifest)" || fail "plant"
runrestore uncovered restored2
ev "$(cat "$S/uncovered.line")"
check "an object in no manifest: failed, reason uncovered, nothing restored" "$(cat "$S/uncovered.state")/$(f uncovered result)/$(f uncovered reason)/$(f uncovered restored)" "/1/failed/uncovered/0"
check "nothing was written to restored2" "$(RC ls -r --versions --json dst/restored2 2>/dev/null | jq '[.items[]] | length')" 0

step "7. uncovered: skip restores everything that is covered and ends partial; a resume into the same target writes nothing twice"
runrestore skipped restored2 locked skip
ev "$(cat "$S/skipped.line")"
check "skip: result partial, 6 restored, 1 skipped, the orphan is named" "$(f skipped result)/$(f skipped restored)/$(f skipped skipped)/$(jq -r '.skipped_keys[0]' <<<"$(cat "$S/skipped.line")" | grep -c 'objects/late.bin/x1')" "partial/6/1/1"
check "the restored2 bucket holds the 6 covered versions and not the orphan" "$(RC ls -r --versions --json dst/restored2 2>/dev/null | jq '[.items[] | select(.is_delete_marker // false | not)] | length')/$(RC ls -r --versions --json dst/restored2 2>/dev/null | jq '[.items[] | select(.key=="late.bin")] | length')" "6/0"
runrestore resumed restored2 locked skip true
ev "$(cat "$S/resumed.line")"
check "resume into the same target: nothing written again, 6 already present and verified" "$(f resumed result)/$(f resumed restored)/$(f resumed already_present)" "partial/0/6"
check "the target still holds exactly 6 versions" "$(RC ls -r --versions --json dst/restored2 2>/dev/null | jq '[.items[] | select(.is_delete_marker // false | not)] | length')" 6

step "8. the lease: a live holder refuses a run, a dead one is taken over after a full duration"
LEASE=backup-copy-rec
lpatch() { k -n backup-copy-system patch lease "$LEASE" --type merge -p "$1" >/dev/null; }
renewnow() { lpatch "{\"spec\":{\"holderIdentity\":\"someone-else\",\"leaseDurationSeconds\":60,\"renewTime\":\"$(date -u +%Y-%m-%dT%H:%M:%S.000000Z)\"}}"; }
renewnow
( while :; do sleep 2; renewnow 2>/dev/null; done ) & RENEWER=$!
before=$(dstkeys | wc -l | tr -d ' ')
runjob h1 || { fail "run job h1"; exit 1; }
ev "$(cat "$S/h1.line")"
check "a live holder: the run ends failed, reason concurrent, 0 copied" "$(f h1 result)/$(f h1 reason)/$(f h1 copied)" "failed/concurrent/0"
check "the refused run wrote nothing" "$(dstkeys | wc -l | tr -d ' ')" "$before"
check "the log names the holder" "$(grep -c 'someone-else' "$S/h1.log")" 1
kill "$RENEWER" 2>/dev/null; wait "$RENEWER" 2>/dev/null
runjob h2 || { fail "run job h2"; exit 1; }
ev "$(cat "$S/h2.line")"
check "the holder stopped renewing: after a full duration the run takes the lease over and is ok" "$(f h2 result)/$(f h2 reason)" "ok/none"
check "the lease is released at the end" "$(k -n backup-copy-system get lease "$LEASE" -o jsonpath='{.spec.holderIdentity}')/" "/"

step "8b. two Jobs: the second starts while the first is held inside its copy (paused by this script), then both go on"
for i in $(seq 1 200); do SH "head -c 4194304 /dev/urandom > /tmp/big && rc cp /tmp/big src/recsrc/rec/big/$i" >/dev/null; done
before=$(dstkeys | grep -c "^locked/\(objects\|_index\)/")
NODE="$NAME-control-plane"
k -n backup-copy-system create job bc-rec-pa --from=cronjob/backup-copy-rec >/dev/null || fail "create the first job"
holds() { [ "$(k -n backup-copy-system get lease backup-copy-rec -o jsonpath='{.spec.holderIdentity}' 2>/dev/null)" = bc-rec-pa ]; }
waitFor 150 holds || fail "the first run never took the lease"
# The real run's renewals: while it copies, the Lease names it and its record moves (acquire, then two renewals at least).
RVS=""; HOLDER_OK=1
for i in $(seq 1 40); do
  rv=$(k -n backup-copy-system get lease backup-copy-rec -o jsonpath='{.metadata.resourceVersion}' 2>/dev/null)
  [ "$(k -n backup-copy-system get lease backup-copy-rec -o jsonpath='{.spec.holderIdentity}' 2>/dev/null)" = bc-rec-pa ] || HOLDER_OK=0
  case " $RVS " in *" $rv "*) ;; *) RVS="$RVS $rv";; esac
  [ "$(echo $RVS | wc -w | tr -d ' ')" -ge 3 ] && break
  sleep 1
done
check "while the real run copies, the Lease names it and renewals change its record at least twice (versions seen: $(echo $RVS | wc -w | tr -d ' '))" "$HOLDER_OK/$([ "$(echo $RVS | wc -w | tr -d ' ')" -ge 3 ] && echo yes || echo no)" "1/yes"
# The first run's process, found by its exact name in /proc of the (docker) node, is stopped for a while: it holds the lease and is inside
# its copy, and it renews nothing meanwhile. The lease is lost when a renewal is overdue by 40 s, so the whole stop window (from the STOP
# to the CONT) has an explicit upper bound, STOP_MAX, well below that: the second pod must be Running within START_MAX seconds, then the
# script holds for HOLD seconds, and if the window is longer than STOP_MAX the script resumes the process FIRST, prints what the cluster
# says (describe, events, logs of both Jobs) and fails: the step proved nothing, and the reason is on the screen, not a puzzling later check.
STOP_MAX=32 START_MAX=15 HOLD=12
PID=$(docker exec "$NODE" sh -c 'for p in /proc/[0-9]*; do [ "$(cat $p/comm 2>/dev/null)" = backup-copier ] && echo ${p#/proc/}; done')
check "exactly one copier process runs on the node" "$(printf '%s\n' "$PID" | grep -c .)" 1
stopdiag() {
  echo "----- diagnostics: $1"
  for x in pa pb; do
    echo "--- kubectl describe job/bc-rec-$x"; k -n backup-copy-system describe "job/bc-rec-$x" 2>&1 | tail -40
    echo "--- kubectl describe pods of bc-rec-$x"; k -n backup-copy-system describe pods -l "job-name=bc-rec-$x" 2>&1 | tail -60
    echo "--- logs of bc-rec-$x"; k -n backup-copy-system logs "job/bc-rec-$x" --tail=40 2>&1 | cut -c1-400
  done
  echo "--- events"; k -n backup-copy-system get events --sort-by=.lastTimestamp 2>&1 | tail -40
  echo "--- the Lease"; k -n backup-copy-system get lease backup-copy-rec -o yaml 2>&1 | head -30
  echo "-----"
}
STOPPED_AT=$SECONDS
docker exec "$NODE" kill -STOP $PID
k -n backup-copy-system create job bc-rec-pb --from=cronjob/backup-copy-rec >/dev/null || { docker exec "$NODE" kill -CONT $PID; fail "create the second job"; exit 1; }
pbrunning() { [ "$(k -n backup-copy-system get pods -l job-name=bc-rec-pb -o jsonpath='{.items[0].status.phase}' 2>/dev/null)" = Running ]; }
until pbrunning; do
  if [ $((SECONDS - STOPPED_AT)) -ge "$START_MAX" ]; then
    docker exec "$NODE" kill -CONT $PID
    stopdiag "the second pod was not Running $START_MAX s after the first run was stopped"
    fail "NOT-EXERCISED: the second run did not start within $START_MAX s of the stop (bound STOP_MAX=$STOP_MAX s, renew deadline 40 s): this step proved nothing"; exit 1
  fi
  sleep 1
done
sleep "$HOLD"   # the second run has read the lease, seen it unchanged, and is waiting
check "the lease still names the first run while it is held" "$(k -n backup-copy-system get lease backup-copy-rec -o jsonpath='{.spec.holderIdentity}')" bc-rec-pa
docker exec "$NODE" kill -CONT $PID
STOP_WINDOW=$((SECONDS - STOPPED_AT))
if [ "$STOP_WINDOW" -gt "$STOP_MAX" ]; then
  stopdiag "the first run was stopped for $STOP_WINDOW s (bound $STOP_MAX s, renew deadline 40 s)"
  fail "NOT-EXERCISED: the stop window was $STOP_WINDOW s, above the bound of $STOP_MAX s: the first run may have lost its lease because of it, not because of the second Job"; exit 1
fi
pass "the first run was stopped for $STOP_WINDOW s (bound $STOP_MAX s, below the 40 s renew deadline)"
jdone() { local st; st=$(k -n backup-copy-system get job "$1" -o jsonpath='{.status.succeeded}/{.status.failed}' 2>/dev/null); [ "$st" = "1/" ] || [ "${st#*/}" -ge 1 ] 2>/dev/null; }
waitFor 300 jdone bc-rec-pa; waitFor 300 jdone bc-rec-pb
for x in pa pb; do
  k -n backup-copy-system logs "job/bc-rec-$x" --tail=-1 > "$S/$x.log" 2>&1 || true
  grep '^{"event":"krateo.backup.copy"' "$S/$x.log" | tail -1 > "$S/$x.line" || true
  ev "$x: $(cat "$S/$x.line")"
done
PAEND=$(k -n backup-copy-system get pods -l job-name=bc-rec-pa -o jsonpath='{.items[0].status.containerStatuses[0].state.terminated.finishedAt}')
PBSTART=$(k -n backup-copy-system get pods -l job-name=bc-rec-pb -o jsonpath='{.items[0].status.containerStatuses[0].state.terminated.startedAt}')
if [ -n "$PAEND" ] && [ -n "$PBSTART" ] && [[ "$PBSTART" < "$PAEND" ]]; then pass "the two runs overlapped: the second started ($PBSTART) before the first finished ($PAEND)"; else fail "NOT-EXERCISED: the two runs did not overlap (second started '$PBSTART', first finished '$PAEND'): this step proved nothing"; fi
check "exactly one run is ok and exactly one is concurrent" "$(printf '%s\n%s\n' "$(f pa result)/$(f pa reason)" "$(f pb result)/$(f pb reason)" | sort | tr '\n' ' ')" "failed/concurrent ok/none "
check "the first run is the ok one: 200 copied" "$(f pa result)/$(f pa copied)" "ok/200"
check "the refused run copied nothing" "$(f pb copied)" 0
check "the destination grew by 200 version objects and 200 index states, once (manifest parts: the run may checkpoint)" "$(( $(dstkeys | grep -c "^locked/\(objects\|_index\)/") - before ))" 400
