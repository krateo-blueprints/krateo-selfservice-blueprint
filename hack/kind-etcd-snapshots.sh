#!/usr/bin/env bash
# Live proof of the etcd snapshot job (chart/files/etcd-snapshot.sh, unchanged) against a REAL CSI snapshot driver (csi-driver-host-path)
# on a throw-away kind cluster this script creates and deletes. Run on a machine, not on a laptop (images from registry.k8s.io).
#
# What is real: the CSI volume snapshot controller, the host-path CSI driver (a snapshot is a real copy of the volume), a VolumeSnapshotClass
# with deletionPolicy Delete, a StatefulSet `<child>-etcd` with its PVC `data-<child>-etcd-0`, the Role the chart renders for the job, the
# job's own script and image, the real clock. What is a stand-in: the etcd StatefulSet's pod (a sleeping container writing a file) and the
# job's trigger (a Pod made here, not the CronJob: the unit tests cover the CronJob's rendering; this covers what its script does).
#
# Phases (every check prints PASS or FAIL on its own; the exit code is 1 when any failed):
#   1 take: with the skip threshold at 0 hours nine runs take nine snapshots, KEEP=7 leaves 7 ready ones and, with deletionPolicy Delete,
#     7 VolumeSnapshotContents (the other two went from the storage too)
#   2 the setting at 6: a run right after a snapshot skips, prints the success line, changes nothing
#   3 keep 7 -> 28: three more runs keep all of them (10), nothing deleted
#   4 keep 28 -> 7 (the way back): a SKIPPED run prunes nothing (still 10); the next run that takes a snapshot cuts to 7
#   5 a failing run (a VolumeSnapshotClass that does not exist): no success line, no snapshot is removed
#   6 the real clock (REALTIME=1, about 65 minutes): with the threshold at its smallest real value, 1 hour, runs every 15 s around the
#     hour after a snapshot: skip below 3600 s of age, take at or after it. That is the rule that makes the job's gap 6 or 7 hours at 6.
# Needs kind, kubectl, jq, git, docker. Env: KIND_NODE_IMAGE, REALTIME=0 to leave phase 6 out.
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
tools="docker.io/alpine/k8s:1.37.4@sha256:cab28545efcaa712d0493994d01040683f625ee4db65aa43c37d8e666a65a887"
snapshotter=v8.7.1; hostpath=v1.19.0
cluster="etcdsnap-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"; ns=tenant-snap; name=kid; N=0; BAD=0
trap 'kind delete cluster --name "$cluster" >/dev/null 2>&1; rm -rf "$work"' EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
pass() { N=$((N+1)); echo "PASS: $1"; }; fail() { N=$((N+1)); BAD=$((BAD+1)); echo "FAIL: $1"; }
chk() { if [ "$2" = "$3" ]; then pass "$1 ($2)"; else fail "$1: got '$2', want '$3'"; fi; }
ready() { K -n "$ns" get volumesnapshots -l "krateo.io/etcd-snapshot=$name" -o json | jq '[.items[]|select(.status.readyToUse==true)]|length'; }
total() { K -n "$ns" get volumesnapshots -l "krateo.io/etcd-snapshot=$name" -o name | wc -l | tr -d ' '; }
contents() { K get volumesnapshotcontents -o json | jq --arg ns "$ns" '[.items[]|select(.spec.volumeSnapshotRef.namespace==$ns)]|length'; }
settle_contents() { local want=$1 i; for i in $(seq 1 60); do [ "$(contents)" = "$want" ] && return 0; sleep 3; done; return 1; }

echo "== cluster, snapshot controller $snapshotter, csi-driver-host-path $hostpath"
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 180s >/dev/null 2>&1 || { echo "FAIL: kind create"; exit 1; }
K apply -k "github.com/kubernetes-csi/external-snapshotter/client/config/crd?ref=$snapshotter" >/dev/null 2>&1 || { echo "FAIL: snapshot CRDs"; exit 1; }
K apply -k "github.com/kubernetes-csi/external-snapshotter/deploy/kubernetes/snapshot-controller?ref=$snapshotter" >/dev/null 2>&1 || { echo "FAIL: snapshot controller"; exit 1; }
git clone -q --depth 1 -b "$hostpath" https://github.com/kubernetes-csi/csi-driver-host-path "$work/hp" || { echo "FAIL: clone driver"; exit 1; }
# Pull every image the driver's manifests name on the host first, with retries and the registry's own message, and load them
# into the node when kind accepts it: a pull that fails then fails HERE with its original text, not as a pod "trying and failing to pull image".
for img in $(grep -rhoE 'image: [^ ]+' "$work/hp/deploy/kubernetes-latest" | awk '{print $2}' | sort -u); do
  ok=0; for try in 1 2 3 4 5; do
    if out=$(docker pull "$img" 2>&1); then ok=1; break; fi; echo "pull of $img failed (try $try): $out" | tail -3; sleep 10
  done
  [ "$ok" = 1 ] || { echo "FAIL: could not pull $img"; exit 1; }
  # best effort: kind load can refuse a multi-platform image; the node then pulls it itself, and a failure shows in the events below
  lo=$(kind load docker-image "$img" --name "$cluster" 2>&1) || echo "note: kind load of $img refused, the node will pull it: $(echo "$lo" | tail -2)"
done
( cd "$work/hp" && KUBECONFIG="$kc" kubectl config use-context "kind-$cluster" >/dev/null && KUBECONFIG="$kc" bash deploy/kubernetes-latest/deploy.sh ) >"$work/deploy.log" 2>&1 || { tail -60 "$work/deploy.log"; K get events -A --sort-by=.lastTimestamp 2>&1 | tail -25; K -n default describe pod csi-hostpath-socat-0 2>&1 | tail -25; echo "FAIL: deploy driver"; exit 1; }
K -n kube-system rollout status deploy/snapshot-controller --timeout=180s >/dev/null 2>&1; K wait --for=condition=Ready pod -l app.kubernetes.io/name=csi-hostpathplugin --timeout=240s >/dev/null 2>&1 || K get pods -A | tail -15
# the driver's deploy script installs no StorageClass (it is only an example file); without it the PVC stays Pending
K apply -f - >/dev/null <<YAML
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: {name: csi-hostpath-sc}
provisioner: hostpath.csi.k8s.io
reclaimPolicy: Delete
volumeBindingMode: Immediate
YAML
K apply -f - >/dev/null <<YAML
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshotClass
metadata: {name: etcd-delete}
driver: hostpath.csi.k8s.io
deletionPolicy: Delete
YAML
K create ns "$ns" >/dev/null
K -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: $name-etcd}
spec:
  serviceName: $name-etcd
  replicas: 1
  selector: {matchLabels: {app: etcd-stand-in}}
  template:
    metadata: {labels: {app: etcd-stand-in}}
    spec:
      containers:
        - name: etcd
          image: mirror.gcr.io/library/busybox:1.38.0@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5
          command: ["sh", "-c", "echo made-up > /data/marker; sleep 100000"]
          volumeMounts: [{name: data, mountPath: /data}]
  volumeClaimTemplates:
    - metadata: {name: data}
      spec: {accessModes: [ReadWriteOnce], storageClassName: csi-hostpath-sc, resources: {requests: {storage: 1Gi}}}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: snap}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: snap}
rules:
  - apiGroups: ["apps"]
    resources: ["statefulsets"]
    resourceNames: ["$name-etcd"]
    verbs: ["get"]
  - apiGroups: ["snapshot.storage.k8s.io"]
    resources: ["volumesnapshots"]
    verbs: ["get", "list", "watch", "create", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: snap}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: snap}
subjects: [{kind: ServiceAccount, name: snap, namespace: $ns}]
YAML
K -n "$ns" create configmap snap-script --from-file=snap.sh="$here/chart/files/etcd-snapshot.sh" >/dev/null
K -n "$ns" rollout status "sts/$name-etcd" --timeout=240s >/dev/null 2>&1
chk "the etcd disk is Bound on the CSI class" "$(K -n "$ns" get pvc "data-$name-etcd-0" -o jsonpath='{.status.phase}')" Bound

RUN=0
run() { # run <KEEP> <MAX_AGE_HOURS> [CLASS]: one run of the chart's script as a Pod; prints its log; sets RC and GOODLINE
  RUN=$((RUN+1)); local p="run$RUN" ph="" i
  K -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $p}
spec:
  serviceAccountName: snap
  restartPolicy: Never
  containers:
    - name: snapshot
      image: $tools
      command: ["/bin/bash", "/s/snap.sh"]
      env:
        - {name: NAMESPACE, value: "$ns"}
        - {name: CLUSTER, value: "$name"}
        - {name: STATEFULSET, value: "$name-etcd"}
        - {name: CLASS, value: "${3:-etcd-delete}"}
        - {name: KEEP, value: "$1"}
        - {name: MAX_AGE_HOURS, value: "$2"}
        - {name: HOME, value: /tmp}
      volumeMounts: [{name: s, mountPath: /s}, {name: tmp, mountPath: /tmp}]
  volumes:
    - name: s
      configMap: {name: snap-script}
    - name: tmp
      emptyDir: {}
YAML
  for i in $(seq 1 520); do ph="$(K -n "$ns" get pod "$p" -o jsonpath='{.status.phase}' 2>/dev/null)"; case "$ph" in Succeeded|Failed) break;; esac; sleep 3; done
  K -n "$ns" logs "$p" > "$work/$p.log" 2>&1; sed "s/^/  $p: /" "$work/$p.log" | tail -4
  RC=1; [ "$ph" = Succeeded ] && RC=0
  GOODLINE=no; grep -q "^etcd-snapshot-good namespace=$ns cluster=$name$" "$work/$p.log" && GOODLINE=yes
}

echo "== 1 take: nine runs at threshold 0, KEEP=7"
for _ in $(seq 1 9); do run 7 0; [ "$RC" = 0 ] && [ "$GOODLINE" = yes ] || fail "run $RUN did not succeed with the success line"; done
chk "ready snapshots after nine takes at KEEP=7" "$(ready)" 7
chk "all snapshots of the child are ready ones (none left over)" "$(total)" 7
settle_contents 7 && pass "the storage holds 7 contents: the two pruned went from the driver too (deletionPolicy Delete)" || fail "contents are $(contents), want 7"
echo "== 2 the setting at 6: a run right after a snapshot"
B="$(total)"; run 7 6
chk "the run succeeds" "$RC" 0; chk "it prints the success line" "$GOODLINE" yes
grep -q "last good snapshot .* old, skipping" "$work/run$RUN.log" && pass "it says it skipped" || fail "no skip line"
chk "nothing taken, nothing removed" "$(total)" "$B"
echo "== 3 keep 7 -> 28"
for _ in 1 2 3; do run 28 0; [ "$RC" = 0 ] || fail "run $RUN failed"; done
chk "10 ready snapshots kept at KEEP=28" "$(ready)" 10
settle_contents 10 && pass "10 contents in the storage" || fail "contents are $(contents), want 10"
echo "== 4 keep 28 -> 7, the way back"
run 7 6; chk "a skipped run succeeds" "$RC" 0
chk "a skipped run prunes nothing: still 10" "$(ready)" 10
run 7 0; chk "the next run that takes a snapshot succeeds" "$RC" 0
chk "and cuts to 7" "$(ready)" 7
settle_contents 7 && pass "7 contents in the storage after the cut" || fail "contents are $(contents), want 7"
echo "== 5 a run that fails removes nothing"
B="$(ready)"; run 7 0 no-such-class
chk "the run fails" "$RC" 1; chk "and prints no success line" "$GOODLINE" no
chk "no good snapshot was removed" "$(ready)" "$B"
chk "the failed attempt left no snapshot behind" "$(total)" "$B"
run 7 0; chk "the next healthy run succeeds" "$RC" 0

if [ "${REALTIME:-1}" = 1 ]; then
  echo "== 6 the real clock, threshold 1 hour (about 65 minutes)"
  run 7 0; T0="$(K -n "$ns" get volumesnapshots -l "krateo.io/etcd-snapshot=$name" -o json | jq -r '[.items[].metadata.creationTimestamp]|max')"
  e0="$(date -u -d "$T0" +%s)"; echo "newest snapshot created $T0"
  first_take=""; last_skip=""
  while [ -z "$first_take" ] && [ "$(( $(date +%s) - e0 ))" -lt 4000 ]; do
    a=$(( $(date +%s) - e0 ))
    if [ "$a" -lt 3540 ]; then sleep 30; continue; fi
    # the script run locally (same file, same kubectl and jq), as the Pod does
    out="$(NAMESPACE=$ns CLUSTER=$name STATEFULSET=$name-etcd CLASS=etcd-delete KEEP=7 MAX_AGE_HOURS=1 HOME=/tmp KUBECONFIG="$kc" bash -c "kubectl config use-context kind-$cluster >/dev/null; bash $here/chart/files/etcd-snapshot.sh" 2>&1)"; rc=$?
    a2=$(( $(date +%s) - e0 ))
    if echo "$out" | grep -q "skipping"; then last_skip=$a2; echo "  at $a2 s after the snapshot: skipped"; else first_take=$a2; echo "  at $a2 s after the snapshot: took one (exit $rc)"; fi
    [ -z "$first_take" ] && sleep 15
  done
  [ -n "$last_skip" ] && [ "$last_skip" -lt 3600 ] && pass "the last skip was at $last_skip s, under 3600 s" || fail "no skip under 3600 s was seen (last skip: ${last_skip:-none})"
  [ -n "$first_take" ] && [ "$first_take" -ge 3600 ] && pass "the first take was at $first_take s, at or after 3600 s" || fail "no take at or after 3600 s (first take: ${first_take:-none})"
fi
echo "== $N checks, $BAD failed"; [ "$BAD" = 0 ]
