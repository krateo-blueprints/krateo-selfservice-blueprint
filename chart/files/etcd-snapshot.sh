#!/bin/bash
# Take one VolumeSnapshot of the child's etcd disk, wait until it is ready, then prune.
# Env: NAMESPACE, CLUSTER (the child), STATEFULSET (<child>-etcd), CLASS, KEEP.
set -euo pipefail
pvc="data-${STATEFULSET}-0"
label="krateo.io/etcd-snapshot=${CLUSTER}"
uid="$(kubectl get statefulset "$STATEFULSET" -n "$NAMESPACE" -o jsonpath='{.metadata.uid}')"
[ -n "$uid" ] || { echo "no StatefulSet ${STATEFULSET}"; exit 1; }
name="${STATEFULSET}-$(date -u +%Y%m%d-%H%M%S)"
# Owned by the etcd StatefulSet, which its disk belongs to: deleting the child deletes its snapshots.
jq -n --arg name "$name" --arg ns "$NAMESPACE" --arg cluster "$CLUSTER" --arg sts "$STATEFULSET" \
  --arg uid "$uid" --arg class "$CLASS" --arg pvc "$pvc" '{
    apiVersion: "snapshot.storage.k8s.io/v1", kind: "VolumeSnapshot",
    metadata: {name: $name, namespace: $ns, labels: {"krateo.io/etcd-snapshot": $cluster},
      ownerReferences: [{apiVersion: "apps/v1", kind: "StatefulSet", name: $sts, uid: $uid}]},
    spec: {volumeSnapshotClassName: $class, source: {persistentVolumeClaimName: $pvc}}}' \
  | kubectl create -f -
# A snapshot that fails, or is not ready in 20 minutes, fails the Job, and nothing is pruned.
for _ in $(seq 1 120); do
  status="$(kubectl get volumesnapshot "$name" -n "$NAMESPACE" -o json | jq -c '.status // {}')"
  [ "$(jq -r '.readyToUse // false' <<< "$status")" = true ] && break
  err="$(jq -r '.error.message // empty' <<< "$status")"
  if [ -n "$err" ]; then echo "the snapshot failed: ${err}"; exit 1; fi
  sleep 10
done
[ "$(jq -r '.readyToUse // false' <<< "$status")" = true ] || { echo "not ready after 20 minutes: ${name}"; exit 1; }
# Keep the newest KEEP ready ones. One that never became ready is dropped once a newer one is ready.
kubectl get volumesnapshots -n "$NAMESPACE" -l "$label" -o json \
  | jq -r --argjson keep "$KEEP" '
      (.items | sort_by(.metadata.creationTimestamp)) as $all
      | [$all[] | select(.status.readyToUse == true)] as $ready
      | ($ready[:-$keep][], ($all[] | select(.status.readyToUse != true))) | .metadata.name' \
  | while read -r old; do kubectl delete volumesnapshot "$old" -n "$NAMESPACE"; done
echo "ready: ${name}; kept: $(kubectl get volumesnapshots -n "$NAMESPACE" -l "$label" -o name | wc -l)"
