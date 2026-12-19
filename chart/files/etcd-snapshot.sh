#!/bin/bash
# Take one VolumeSnapshot of the child's etcd disk, wait until it is ready, then prune. Runs hourly: when the
# newest ready snapshot is younger than MAX_AGE_HOURS it does nothing, so the first run after the cluster was
# down (it scales to zero nodes at night) takes the backup, and the other runs of the day end at once.
# Env: NAMESPACE, CLUSTER (the child), STATEFULSET (<child>-etcd), CLASS, KEEP, MAX_AGE_HOURS.
# Every run that leaves a good snapshot younger than MAX_AGE_HOURS prints the line "etcd-snapshot-good
# namespace=<ns> cluster=<child>"; the platform's Alert reads it (templates/etcd-snapshots.yaml).
set -euo pipefail
pvc="data-${STATEFULSET}-0"
label="krateo.io/etcd-snapshot=${CLUSTER}"
good() { echo "etcd-snapshot-good namespace=${NAMESPACE} cluster=${CLUSTER}"; }
# The age in seconds of the newest READY snapshot of this child (selected by the label every snapshot of this
# job carries), worked out by jq (the image's date cannot parse a timestamp); empty when there is none.
age="$(kubectl get volumesnapshots -n "$NAMESPACE" -l "$label" -o json \
  | jq -r '[.items[] | select(.status.readyToUse == true) | .metadata.creationTimestamp] | max // empty
           | if . == "" then empty else now - fromdateiso8601 | floor end')"
if [ -n "$age" ]; then
  if [ "$age" -lt $(( MAX_AGE_HOURS * 3600 )) ]; then
    echo "last good snapshot $(( age / 3600 ))h$(( age % 3600 / 60 ))m old, skipping"
    good
    exit 0
  fi
fi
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
# A snapshot that fails, or is not ready in 20 minutes, fails the Job, and nothing is pruned. The failed one
# is deleted: the Job retries every hour, and each failed attempt would otherwise stay until a success.
drop() { kubectl delete volumesnapshot "$name" -n "$NAMESPACE" --wait=false || true; }
for _ in $(seq 1 120); do
  status="$(kubectl get volumesnapshot "$name" -n "$NAMESPACE" -o json | jq -c '.status // {}')"
  [ "$(jq -r '.readyToUse // false' <<< "$status")" = true ] && break
  err="$(jq -r '.error.message // empty' <<< "$status")"
  if [ -n "$err" ]; then echo "the snapshot failed: ${err}"; drop; exit 1; fi
  sleep 10
done
[ "$(jq -r '.readyToUse // false' <<< "$status")" = true ] || { echo "not ready after 20 minutes: ${name}"; drop; exit 1; }
# Keep the newest KEEP ready ones. One that never became ready is dropped once a newer one is ready.
kubectl get volumesnapshots -n "$NAMESPACE" -l "$label" -o json \
  | jq -r --argjson keep "$KEEP" '
      (.items | sort_by(.metadata.creationTimestamp)) as $all
      | [$all[] | select(.status.readyToUse == true)] as $ready
      | ($ready[:-$keep][], ($all[] | select(.status.readyToUse != true))) | .metadata.name' \
  | while read -r old; do kubectl delete volumesnapshot "$old" -n "$NAMESPACE"; done
echo "ready: ${name}; kept: $(kubectl get volumesnapshots -n "$NAMESPACE" -l "$label" -o name | wc -l)"
good
