---
type: Decision
title: The storage class of a child platform
description: How the platform key childKrateo.storageClass names the StorageClass of a new customer platform's volumes, which volumes take it, why a platform that exists keeps its class, what refuses a render, and what the status annotation says.
tags: [storage, storageclass, child, platform-key, vcluster]
timestamp: 2026-12-23T00:00:00Z
---

# The storage class of a child platform

Every volume of a customer platform takes the cluster's **default** StorageClass unless one is named. A cloud provider can
recreate its default class (measured), so volumes can land on a class that is not the one the operator meant, without a
word. The platform key `childKrateo.storageClass` of the ChildPlatformProfile names the class for **new** platforms.

It is a platform setting, not a tenant setting: it is not in the composition's schema, and a composition that carries it is
refused like any other platform-owned key.

## What it sets

When a class is applied, it goes to:

| Volume | Where it is written |
|---|---|
| The control store (etcd, or SQLite) | the Vcluster's `volumeClaim.storageClass` |
| ClickHouse and its keeper | the child installer's `krateo-observability` values, `dataVolumeClaimSpec.storageClassName` (keeper from installer 0.3.982) |
| MongoDB behind the dashboard | the same node, `mongodb.spec.statefulSet.spec.volumeClaimTemplates`: `data-volume` (10G) and `logs-volume` (2G), each with the class. The list replaces the operator's own two entries, so both are written whole with the operator's default sizes; the key changes a class and no size (from installer 0.3.982) |
| Keycloak's database, when the child has its own | the child installer's `keycloak.db.cloudnativepg.storage.storageClass` |
| The etcd snapshot job | it checks the named class's provisioner against the VolumeSnapshotClass driver, instead of the cluster default's |

A platform that was created with a class also gets it on ClickHouse, its keeper and Keycloak's database when it is rendered again (so does a platform whose control store was set to a class by hand); MongoDB refuses a changed claim on an existing platform, which is why the other places follow the control store and never the key.

Left out or empty, nothing changes: every render is what it was before the key existed.

## New platforms only

A StatefulSet's `volumeClaimTemplates` cannot change. A render that moved the class of a platform that exists would be
refused by the API and the upgrade would fail. So what the namespace holds decides, never the key:

| What the namespace holds | State | Applied class |
|---|---|---|
| The control store's StatefulSet (`<child>` for SQLite, `<child>-etcd` for etcd) | `existing` | the class its `data` claim template names; none if it names none |
| No StatefulSet, but its volume claim (`data-<child>-0`, `data-<child>-etcd-0`) | `claim-only` | none |
| Neither | `new` | the key |
| No cluster answered (a plain `helm template`) | `no-cluster` | the key, checked for format only |

- The key, changed from A to B or removed, changes **nothing** on an existing platform: its spec is byte-identical
  (`hack/check-storage-class-stable.py` compares three renders of the same platform).
- `claim-only` is a StatefulSet deleted by hand for a repair. A claim carries a class even when none was named (the default
  is written into it), so what was named cannot be read from it; nothing is applied, and the status says so.
- A lookup that reached a cluster and found nothing is `new`. A cluster that refuses the read fails the render, as every
  lookup in this chart does; an empty answer from a refused read is never taken for `new`.

## Refusals (new platforms only)

- A class the cluster does not have: a claim that names it stays Pending without a word (measured with vcluster 0.37.9: a claim made inside the child keeps the name it was given, and nothing binds it). The render says the cluster has no class of that name.
- A `childKrateo.installer.version` older than the first that accepts the class keys of every volume it creates.
- Volume claims of this platform's components (vcluster's managed-by label) that are still in the namespace on another class, from an earlier platform of the same name: a new platform would take them over, old data included. The sentence says how to list them and to back them up or remove them first. Claims on the asked class, and claims without the label, do not stop it.
- A name that is not a StorageClass name (a render with no cluster can check only this).

## The status

When a class is asked or applied, the Vcluster carries the annotation `selfservice.krateo.io/storage-class`, a JSON object
`{"asked": ..., "applied": ..., "reason": ...}`. `reason` is empty unless what was asked is not what is applied (an existing
platform keeps its class; a claim without its StatefulSet). Without a class, no annotation is written.

Unencrypted or unexpected volumes are found by comparing this with the cluster's StorageClasses; the cluster-wide alarm is
the installer's.

## Deleting a platform and creating it again at once (measured on kind, vCluster 0.37.9, 23 December)

Measured with a class that deletes its volumes with the claim (reclaim policy `Delete`): the platform was deleted and the same
one installed again straight away. The install was accepted; the new control store claim waited for the old one to go; both
the control store and a component claim came back as new claims with new volumes. Nothing of the old platform's data was
there: a file written in the old platform's volume was read back there after a pod restart (the control of the read), and the
re-created platform's pod found no file.

Not tested: a class whose reclaim policy is `Retain`. What happens to the volume and to a new claim with the same name is not
measured here.

## Not covered here

- A platform that exists keeps the volumes it has. Moving one to another class is a copy of its data, not a render.
- The database of the agents (the bundled PostgreSQL of the agent runtime): the child installer has no storage class key for it. The bundled database is being replaced by one on a CloudNativePG cluster; this follows once that is in the installer. With agents on, the status reason says that this one volume still takes the default class.
- OpenStack's volumes (database and image store) come from the child-sso-federation release, which is a second change.
