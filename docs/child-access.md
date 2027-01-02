---
type: Decision
title: Child access (a read-only identity in each child, a kubeconfig for it on the parent, status.childAccess on the composition)
description: How the chart gives whatever reads a child from the parent a read-only identity in that child, a Secret with its kubeconfig in the composition's namespace, and status.childAccess on the SelfserviceKrateo composition; the ClusterRole, how the token reaches the parent, rotation, who may read the Secret, and what is not verified.
tags: [child-access, status, statusDataTemplate, rbac, rotation, vcluster]
timestamp: 2026-12-14T00:00:00Z
---

# Child access

## What it is

A child is a cluster with an API. Something on the parent (a usage collector, say) may need to list a child's pods and
compositions. The chart gives it exactly one thing for that, and the contract is substrate-neutral: nothing below names a
vcluster to the reader.

- **In the child:** a ServiceAccount `showback-reader` in the child's `krateo-system`, a ClusterRole and a ClusterRoleBinding
  of the same name, and a long-lived service-account token Secret.
- **On the parent, in the composition's own namespace:** an Opaque Secret `<instance>-child-access`, key `kubeconfig`
  (server, CA, token of that identity), readable only by the ServiceAccounts the platform names (`readers`).
- **On the composition:** `status.childAccess`.

```yaml
status:
  childAccess:
    version: v1
    secretRef: {name: <instance>-child-access, key: kubeconfig}
    identity: showback-reader
    observedAt: <RFC3339>
```

Off by default. The switch and the rotation period are a platform setting, never a composition value: they are read at render from the
cluster-scoped `ChildPlatformProfile` named `default` (`selfservice.krateo.io/v1alpha1`), `.spec.childAccess.enabled` (bool) and
`.spec.childAccess.rotationDays` (int, default 90). With no profile, or no `childAccess` in it, or `enabled` not true, nothing is rendered
and the chart is byte-identical to a render without the feature (`chart/tests/child_access_off_test.yaml` holds snapshots recorded before the
feature). Optional keys of the same object, defaulted when absent: `rotationEpoch` (0), `readers` (empty; see "Who may read
the parent Secret"), `pluralOverrides`, `readResources` (empty). The chart's values and its schema carry none of it, so a tenant
cannot switch the identity off, point the Secret's reader at another ServiceAccount or widen the role.

## The ClusterRole

`get`, `list`, `watch` on `pods`, `persistentvolumeclaims`, `namespaces`, `services`; on `composition.krateo.io` `*`; on
`metrics.k8s.io` `pods` and `nodes`; and on every `(group, kind)` named by a `MeterDefinition`
(`showback.krateo.io/v1alpha1`, cluster-scoped) found on the parent when the chart renders. No `secrets`, no `configmaps`,
no `pods/exec`, no `pods/log`, no write verb. Rules the chart will not render whatever a `MeterDefinition` says: the core
group's `secrets` and `configmaps`, a kind that is not a plain identifier, a group that is not a DNS name.

The `MeterDefinition` list is a cluster-scoped collection `lookup`, guarded by `.Capabilities.APIVersions` because Helm turns a lookup
of a kind the cluster does not serve into a render error (the profile lookup is guarded the same way). When the kind is not served
(showback not installed), or there is no object, the list is empty and the render succeeds with the base rules. A change to a `MeterDefinition`
reaches the role at the composition's next render.

A `MeterDefinition` names a kind and an RBAC rule names a resource, and the chart cannot ask the child's API for the
mapping, so it applies the Kubernetes default plural (lower case; `es` after s, x, z, ch, sh; `ies` after a consonant and
y; `s` otherwise). A kind whose plural differs goes in the profile's `childAccess.pluralOverrides` (`"<group>/<Kind>": "<plural>"`).

## More kinds to read

`readResources` in the profile's `childAccess` is a list of `{group, resource}` and empty by default. Each entry gives the identity `get` and
`list` on that resource in every customer's platform; the verbs are fixed. It is a platform setting: the chart's values and the order's form
have no such field. The profile's schema and the template both refuse:

- a group without a dot, so the core group, `apps` and `batch`, and every `*.k8s.io` group, RBAC among them;
- `*` and subresources;
- a group or resource whose name contains `secret`, `token`, `credential`, `passw`, `kubeconfig`, `vault`, `key` or `auth`.

A name says little about what a kind holds, so the last rule also refuses harmless kinds, and it can't know a kind that keeps a credential
under a harmless name. Look at the kind's fields before you add it.

**When Git connections are used**, the check that removes a connection lists the repository objects inside the customer's platforms with this
identity, and it keeps the connection as long as it may not. The setting must hold every kind that check looks for: with its default
(`disconnectCheck.kinds` of `git-connection`, `repositories.github.krateo.io`):

```yaml
childAccess:
  readResources:
    - {group: github.krateo.io, resource: repositories}
```

Whoever changes `disconnectCheck.kinds` changes this list too.

A change to `readResources` replaces the control plane of every platform with read access; set it together with a version step.

## How the token reaches the parent

There is no Job and no credential in the CR. The token Secret is seeded in the child's init manifests with vcluster's
`vcluster.loft.sh/force-sync: "true"` annotation, so vcluster's syncer, which runs in the tenant's host namespace and which
the tenant cannot reach, copies it to a Secret there (changing its type to Opaque; `pkg/controllers/resources/secrets`,
v0.36.4). The chart finds that copy with a `lookup` (a collection read of the host namespace's Secrets, matched on
vcluster's own `object-name` and `object-namespace` annotations and the `managed-by` label) and renders the kubeconfig
Secret from it. The server is the child's in-cluster Service, `https://<instance>.<namespace>.svc:443`; the chart adds that
host to the serving certificate's names (`controlPlane.proxy.extraSANs`).

If the copy is not there (the child has not synced it yet, or the tenant deleted the child's token Secret), the parent Secret
is re-rendered from its own current content: a gap never withdraws a credential. A first render, before the child is up, renders
no Secret and no `status.childAccess`.

## Rotation

`rotationDays` (default 90) is the age at which the credential is rotated; `rotationEpoch` (default
0) rotates it at once when raised. The generation, the time it last changed and the epoch it was computed for are kept in the
state ConfigMap `<instance>-child-access-state` (no secret material). On a rotation the generation steps, which names a new
child token Secret (`showback-reader-token-<generation>`); vcluster deletes the old one when it leaves the init manifests,
which invalidates the old token, and the parent Secret is re-rendered from the new copy. `observedAt` is bumped when a new
generation's credential has been installed in the parent Secret, not before. No rotation service, no proxy.

## Who may read the parent Secret

A Role in the composition's namespace with `get` on that one Secret by `resourceNames`, bound to the ServiceAccounts in the profile's
`readers`, each named exactly:

```yaml
childAccess:
  enabled: true
  readers:
    - {namespace: <namespace>, name: <ServiceAccount>}
```

Whatever reads the customers' platforms needs no other right on Secrets: it finds the Secret's name in `status.childAccess` and reads it
by that name. A change to `readers` changes the RoleBinding only, at the composition's next render; no platform restarts.

**Deprecated:** `collectorServiceAccount` (`{name, namespace}`, default `cmp-usage-collector` in `krateo-system`), the one reader before there
was a list. It still counts while `readers` is empty, so a profile from before keeps working. The next version drops it, and an empty
`readers` then means nobody: name the reader in `readers` before that. Once `readers` has an entry the old key counts no more, so an
account that is to keep the right must be in the list.

The chart grants the tenant
roles nothing; the tenant roles (`tenant-access`) hold no Secret verb in a host namespace. The same holds for the synced copy
of the child's token Secret, which sits in the same namespace.

## status.childAccess

The status is projected the way `status.childPlatform` is (`docs/child-composition-status.md`): the CompositionDefinition's
`apiRef` RESTAction, `selfservice-status`, gains a stage `childAccess` (only when that chart's own `childAccess.enabled` is on; it is a platform chart, not a composition) that
reads the state ConfigMap by label in the composition's namespace and yields the object above only once a credential has been
installed. The `statusDataTemplate` entry for it, `childAccess`, is one of the fourteen in the component entry the installer registers
SelfserviceKrateo with (the CompositionDefinition is the installer's, not this chart's), in `selfservice-status/component-entry/selfservice-krateo.component-entry.yaml`
(attached to every release as `selfservice-krateo.component-entry.yaml`); the installer must carry that file as it is. Its
expression is `selfservice-status/tests/child-access-expression.jq`, with the object `schema` the file declares, and
`selfservice-status/tests/component-entry.sh` fails if they differ.

The CDC's generated Role for the RESTAction's read set gains `list configmaps` in the composition's namespace and nothing
else (no Secrets).

## What this does not verify

Rendering and the unit tests prove the objects, the role, the rotation arithmetic and the projection filter. Not proven
without a cluster: that vcluster's syncer copies the annotated token Secret and populates it, that the copy's `ca.crt` verifies the
served certificate, that the composition is re-rendered often enough for the parent Secret to follow a sync, and the chart
inspector's RBAC for the collection `lookup` of Secrets in the tenant namespace.
