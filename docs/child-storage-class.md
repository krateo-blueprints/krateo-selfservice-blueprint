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
| ClickHouse and its keeper | the child installer's `krateo-observability` values, `dataVolumeClaimSpec.storageClassName` |
| Keycloak's database, when the child has its own | the child installer's `keycloak.db.cloudnativepg.storage.storageClass` |
| The etcd snapshot job | it checks the named class's provisioner against the VolumeSnapshotClass driver, instead of the cluster default's |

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

- A class the cluster does not have: vcluster rewrites the class name of a claim made inside the child to a prefixed name,
  and the claim stays Pending without a word. The render names the class and says the cluster has none of that name.
- A `childKrateo.installer.version` older than the first that accepts the class keys of every volume it creates.
- A name that is not a StorageClass name (a render with no cluster can check only this).

## The status

When a class is asked or applied, the Vcluster carries the annotation `selfservice.krateo.io/storage-class`, a JSON object
`{"asked": ..., "applied": ..., "reason": ...}`. `reason` is empty unless what was asked is not what is applied (an existing
platform keeps its class; a claim without its StatefulSet). Without a class, no annotation is written.

Unencrypted or unexpected volumes are found by comparing this with the cluster's StorageClasses; the cluster-wide alarm is
the installer's.

## Not covered here

- A platform that exists keeps the volumes it has. Moving one to another class is a copy of its data, not a render.
- Platform parts whose child installer schema has no storage class key yet (MongoDB behind the dashboard, the agents' database)
  are not written; the key does not ship before the installer accepts them.
- OpenStack's volumes (database and image store) come from the child-sso-federation release, which is a second change.
