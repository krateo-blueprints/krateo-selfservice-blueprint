---
type: Runbook
title: Backup and restore of an etcd child
description: Daily CSI volume snapshots of the disk an etcd child's control plane keeps its data on (any cluster with snapshot-capable CSI storage), and how to restore one.
tags: [etcd, backup, restore, snapshot]
timestamp: 2026-11-24T00:00:00Z
---

# Backup and restore of an etcd child

A child whose `datastore` is `etcd` keeps its whole control plane (every Kubernetes object in it) on one
disk, `data-<child>-etcd-0`. When the platform asks for it, a job takes a Kubernetes `VolumeSnapshot` of that disk
once a day. The disks of the child's own apps (its databases, for example) are not part of it.

This works on any cluster whose storage can do CSI volume snapshots; nothing in it is specific to one cloud.
The only provider-specific parts are the CSI driver's name and the storage class names, shown once below as an
example.

## What the cluster needs

- The snapshot CRDs (`snapshot.storage.k8s.io/v1`) and a snapshot controller (the Kubernetes
  external-snapshotter). Many distributions ship them; if `kubectl get crd volumesnapshotclasses.snapshot.storage.k8s.io`
  finds nothing, install them first.
- A CSI driver that supports snapshots, and a default `StorageClass` that uses it. The etcd disk is created from
  the cluster's **default** StorageClass, and that class's provisioner must be the same driver as the snapshot
  class's. The chart refuses to render when they differ, or when the cluster has no default class (an in-tree
  volume class cannot be snapshotted by a CSI driver).
- A `VolumeSnapshotClass` with `deletionPolicy: Delete` (next section).

## Turning it on

It is off until the platform names a snapshot class. Add one key to the admin-owned ConfigMap
`krateo-system/selfservice-platform`:

```yaml
data:
  etcd-snapshot-class: etcd-delete
```

and the class, once per cluster. `<driver>` is the CSI driver of your default StorageClass
(`kubectl get storageclass`, the one marked `(default)`, column PROVISIONER):

```yaml
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshotClass
metadata:
  name: etcd-delete
driver: <driver>
deletionPolicy: Delete
```

`deletionPolicy` must be `Delete`. With `Retain`, deleting a snapshot in the cluster leaves the snapshot in the
storage backend, so old ones would pile up and a deleted child's data would stay. The chart refuses to render
with a class that keeps its snapshots, with one that doesn't exist, and with one whose driver is not the
default StorageClass's provisioner.

*Example, one provider only (Google Kubernetes Engine):* `<driver>` is `pd.csi.storage.gke.io`, and the default
class must be one of that driver (for example `standard-rwo`; the older in-tree `standard` class is not one).
On another provider use its own driver and default class; the rest of this page is the same.

A child on SQLite gets no job.

## What it does

- Runs **every hour**, at a minute derived from the namespace (so a platform's children don't all snapshot at
  once), or on `etcdSnapshots.schedule` (cron, UTC). (The `etcdSnapshots.*` keys are settings of the platform
  profile, the `ChildPlatformProfile` named `default`, not of a tenant's CR.) It takes a snapshot only when the
  newest *ready* one of the child is older than `etcdSnapshots.maxAgeHours` (24); otherwise it logs `last good snapshot <age> old,
  skipping` and ends. So on a cluster that has no nodes at night, the first hour it is up after a gap takes the
  backup, and the other hours of the day cost one short job.
- The newest 7 ready snapshots are kept (`etcdSnapshots.keep`). A run that fails removes no good snapshot, and a
  skipped run removes nothing. A snapshot that failed, or was not ready after 20 minutes, is deleted by the run
  that took it (the next hour tries again), so a long failure doesn't pile them up.
- A Job created while the cluster has no nodes stays Pending. The CronJob uses `concurrencyPolicy: Replace` and
  `activeDeadlineSeconds: 7200` (longer than the hour between runs): the next hour deletes the stuck Job and starts
  a new one, so no Failed Job (`DeadlineExceeded`) is left for each hour without nodes. A run that works ends in
  minutes (20 at most waiting for the snapshot). `startingDeadlineSeconds: 1800` drops a run that could not
  start within half an hour; the next hour takes over.
- **Alert.** Every run that leaves a good snapshot younger than `maxAgeHours` (taken or skipped) prints
  `etcd-snapshot-good namespace=<ns> cluster=<child>`. The Alert `<child>-etcd-snapshot`, in `krateo-system`
  (the namespace alert-provider reads), fires, severity High, when an hour passes this line absent for
  `etcdSnapshots.alertAfterHours` (26, at most 60) hours in a row. It relies on the platform's log shipper
  carrying the job's log to `otel_logs`, and it also fires when the cluster is down for longer than that (a long
  weekend): raise `alertAfterHours` if the platform is meant to be off that long.
- Each snapshot is owned by the child's etcd StatefulSet: **deleting the child deletes its snapshots** (and,
  with `deletionPolicy: Delete`, the snapshot in the storage backend). Turning the setting off removes only the job.

## Seeing them

```sh
kubectl get volumesnapshots -n <tenant namespace> -l krateo.io/etcd-snapshot=<child>
```

A failed job stays in `kubectl get jobs -n <tenant namespace>` (the last three).

## Restoring

The child is down while it is restored. Everything written after the snapshot is lost, and its controllers then
bring the child's workloads back in line with the restored objects. Choose `<snapshot>` and check that it is
ready (`kubectl get volumesnapshot <snapshot> -n <tenant namespace> -o jsonpath='{.status.readyToUse}'` prints
`true`). Read the two values the new disk must match before the old one goes: its storage class and at least the
snapshot's restore size. Then:

```sh
NS=<tenant namespace>; CHILD=<child>
kubectl get pvc data-$CHILD-etcd-0 -n $NS -o jsonpath='{.spec.storageClassName}'; echo   # the storage class the disk had
kubectl get volumesnapshot <snapshot> -n $NS -o jsonpath='{.status.restoreSize}'; echo   # the size to ask for, at least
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
  storageClassName: <the storage class printed above>
  dataSource: {apiGroup: snapshot.storage.k8s.io, kind: VolumeSnapshot, name: <snapshot>}
  resources: {requests: {storage: <the restore size printed above, or more>}}
EOF
kubectl scale deploy/$CHILD sts/$CHILD-etcd -n $NS --replicas=1
kubectl patch cronjob $CHILD-etcd-snapshots -n $NS -p '{"spec":{"suspend":false}}'
```

Deleting the disk is the point of no return: the snapshot is then the only copy.
The `Vcluster` composition's controller may put the replica counts back while the child is stopped, which
would start etcd on an empty disk. Pause it for the restore: annotate the `Vcluster` with
`krateo.io/paused: "true"`, and remove the annotation at the end.

## Tested

Once, on a disposable cluster on one provider (Google Kubernetes Engine, 2026-11-24), a child of 72 pods: a ConfigMap changed after the snapshot had its old
value back after the restore, the child answered 74 s after it was started, and five minutes later all its
definitions were at their versions and its compositions Ready as before. Pruning with `keep` 2 left two snapshots
and removed the older ones from the storage backend too. Deleting the child left no disk, no snapshot and no snapshot
in the storage backend. **Not tested:** other CSI drivers (the steps above use only standard Kubernetes snapshot
objects, but no other provider was run), and the restore while the `Vcluster` composition's controller is running.
