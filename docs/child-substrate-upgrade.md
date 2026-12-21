---
type: Runbook
title: Upgrading the child substrate (vcluster, Kubernetes, etcd, CoreDNS)
description: Which versions a child's control plane runs, where each is pinned, and the order in which to move them without losing a child.
tags: [vcluster, etcd, coredns, upgrade]
timestamp: 2026-12-19T00:00:00Z
---

# Upgrading the child substrate

A child's control plane is four third-party pieces. Each has one place where it is pinned.

| Piece | Pinned in | Now |
|---|---|---|
| vcluster | chart version of the `vcluster` CompositionDefinition on the host (installer), and the `composition.krateo.io/v0-<minor>-<patch>` apiVersion in `chart/templates/vcluster.yaml` and `selfservice-status/values.yaml` | 0.37.9 |
| Kubernetes of the child | `vcluster.controlPlane.distro.k8s.image.tag` in `child-platform-profile/values.yaml` | v1.36.8 |
| etcd | `vcluster.controlPlane.backingStore.etcd.deploy.statefulSet.image.tag` in the same file | 3.6.18-0 |
| CoreDNS in the child | `vcluster.controlPlane.coredns.deployment.image` in the same file | 1.15.0 |

The three images carry a digest next to the tag, so a moved tag cannot change a child.

## What vcluster supports

vcluster ships a table of the Kubernetes and etcd it tests (`K8SVersionMap` and `K8SEtcdVersionMap` in its source). At vcluster
0.37.9 and 0.38.1 the table holds Kubernetes 1.36 and 1.35 only, with etcd 3.6.16-0; there is no 1.37 or 1.38 and no etcd 3.7.
So the newest Kubernetes a child can run is the latest 1.36 patch, and etcd stays in the 3.6 line. The pins above take the newest
patches in those lines. CoreDNS is not in the table beyond a default (1.14.2 for Kubernetes 1.36), so its pin is ours.

vcluster's documentation asks for one minor version at a time, and calls 0.38 a limited-availability release for new deployments,
with 0.37 the long-term line for existing clusters. The pins therefore stop at 0.37.9, the step after 0.36.

## Order

1. Roll the installer with the new `vcluster` CompositionDefinition chart version. core-provider generates the `Vcluster` kind at the
   new version (`v0-37-9`); until it is served, the blueprint's render is refused (it requires the CRD).
2. Roll the blueprint release that emits the new apiVersion and the new pins. Each child's `Vcluster` is re-applied; the control
   plane and etcd restart once.
3. Check each child: its API answers, `kubectl get --raw /version` shows the new version, the CoreDNS Deployment runs the new image,
   and the next hourly etcd snapshot prints `etcd-snapshot-good`.

`hack/kind-child-substrate-upgrade.sh` (workflow `child-substrate-upgrade-kind`) proves the data path on a throw-away cluster: a
child at the previous pins gets a namespace and a ConfigMap, is upgraded with `helm upgrade` to the new chart and pins, and must
keep both, report the new versions, resolve a name through the new CoreDNS and take a snapshot with the unchanged snapshot script.
Its VolumeSnapshot API is a stand-in (kind has no snapshot driver); the composition step (1 and 2) is not exercised there.

`hack/kind-vcluster-handover-rehearsal.sh` (workflow `vcluster-handover-rehearsal-kind`) exercises the composition steps with the real
core-provider and the published charts: the `vcluster` definition moves to the new chart with `upgradePolicy: Manual` and no
`krateo.io/upgrade-to-version` (both versions are served, the old controller stays and the existing `Vcluster` is not migrated), the
parent composition is paused, the `selfservice-krateo` definition and the profile move together (the parent migrates while paused and
the `Vcluster` still does not change), and the parent is unpaused. The old controller must treat the delete of the old-version
`Vcluster` as a handover, the new controller must upgrade the same helm release in place, the etcd disk must be the same one, data
written in the child must survive, and the control plane must restart once. A second job runs the same sequence with
`upgradePolicy: Automatic`: core-provider then migrates the existing `Vcluster` before the parent renders, the later delete is a real
one, and the job passes only if the release is uninstalled and the data is lost. Keep the `vcluster` definition on `Manual` for
the roll, and move it to `Automatic` only afterwards, to retire the old controller.
