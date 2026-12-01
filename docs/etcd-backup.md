---
type: Runbook
title: Backup and restore of an etcd child
description: Nightly snapshots of the disk an etcd child's control plane keeps its data on, and how to restore one.
tags: [etcd, backup, restore, snapshot]
timestamp: 2026-11-24T00:00:00Z
---

# Backup and restore of an etcd child

A child whose `datastore` is `etcd` keeps its whole control plane (every Kubernetes object in it) on one
disk, `data-<child>-etcd-0`. When the platform asks for it, a job takes a snapshot of that disk every night.
The disks of the child's own apps (its databases, for example) are not part of it.

## Turning it on

It is off until the platform names a snapshot class. Add one key to the admin-owned ConfigMap
`krateo-system/selfservice-platform`:

```yaml
data:
  etcd-snapshot-class: etcd-delete
```

and the class, once per cluster:

```yaml
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshotClass
metadata:
  name: etcd-delete
driver: pd.csi.storage.gke.io
deletionPolicy: Delete
```

`deletionPolicy` must be `Delete`. With `Retain`, deleting a snapshot in the cluster leaves the snapshot in
the cloud account, so old ones would pile up and a deleted child's data would stay. The chart refuses to render
with a class that keeps its snapshots, and with one that doesn't exist.

The etcd disk must come from a storage class of the same CSI driver (on GKE, `standard-rwo`; the older
`standard` class is not one). On any other disk every job fails with "cannot find CSI PersistentVolumeSource".

A child on SQLite gets no job.

## What it does

- Between 01:00 and 04:59 UTC, at a minute derived from the namespace, so a platform's children don't all
  snapshot at once.
- The newest 7 ready snapshots are kept (`etcdSnapshots.keep`). A night that fails removes nothing.
- Each snapshot is owned by the child's etcd StatefulSet: **deleting the child deletes its snapshots**. Turning
  the setting off removes only the job.

## Seeing them

```sh
kubectl get volumesnapshots -n <tenant namespace> -l krateo.io/etcd-snapshot=<child>
```

A failed job stays in `kubectl get jobs -n <tenant namespace>` (the last three).

## Restoring

The child is down while it is restored. Everything written after the snapshot is lost, and its controllers then
bring the child's workloads back in line with the restored objects. Choose `<snapshot>`, then:

```sh
NS=<tenant namespace>; CHILD=<child>
kubectl patch cronjob $CHILD-etcd-snapshots -n $NS -p '{"spec":{"suspend":true}}'
kubectl scale deploy/$CHILD sts/$CHILD-etcd -n $NS --replicas=0
kubectl wait --for=delete pod/$CHILD-etcd-0 -n $NS --timeout=2m
kubectl delete pvc data-$CHILD-etcd-0 -n $NS
kubectl apply -n $NS -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: data-$CHILD-etcd-0
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: <the storage class the disk had>
  dataSource: {apiGroup: snapshot.storage.k8s.io, kind: VolumeSnapshot, name: <snapshot>}
  resources: {requests: {storage: 8Gi}}
EOF
kubectl scale deploy/$CHILD sts/$CHILD-etcd -n $NS --replicas=1
kubectl patch cronjob $CHILD-etcd-snapshots -n $NS -p '{"spec":{"suspend":false}}'
```

Deleting the disk is the point of no return: the snapshot is then the only copy, so check that it is ready first.
The `Vcluster` composition's controller may put the replica counts back while the child is stopped, which
would start etcd on an empty disk. Pause it for the restore: annotate the `Vcluster` with
`krateo.io/paused: "true"`, and remove the annotation at the end.

## Tested

On a disposable GKE cluster (2026-11-24), a child of 72 pods: a ConfigMap changed after the snapshot had its old
value back after the restore, the child answered 74 s after it was started, and five minutes later all its
definitions were at their versions and its compositions Ready as before. Pruning with `keep` 2 left two snapshots
and removed the older ones from the cloud account too. Deleting the child left no disk, no snapshot and no snapshot
in the cloud account. **Not tested:** the restore while the `Vcluster` composition's controller is running.
