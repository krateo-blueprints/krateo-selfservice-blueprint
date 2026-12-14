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
  (server, CA, token of that identity), readable only by one ServiceAccount.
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
feature). Optional keys of the same object, defaulted when absent: `rotationEpoch` (0), `collectorServiceAccount` (`{name, namespace}`,
default `cmp-usage-collector` in `krateo-system`), `pluralOverrides`. The chart's values and its schema carry none of it, so a tenant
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

A Role in the composition's namespace with `get` on that one Secret by `resourceNames`, bound to the ServiceAccount named by
`collectorServiceAccount` (default `cmp-usage-collector` in `krateo-system`). The chart grants the tenant
roles nothing; the tenant roles (`tenant-access`) hold no Secret verb in a host namespace. The same holds for the synced copy
of the child's token Secret, which sits in the same namespace.

## status.childAccess

The status is projected the way `status.childPlatform` is (`docs/child-composition-status.md`): the CompositionDefinition's
`apiRef` RESTAction, `selfservice-status`, gains a stage `childAccess` (only when that chart's own `childAccess.enabled` is on; it is a platform chart, not a composition) that
reads the state ConfigMap by label in the composition's namespace and yields the object above only once a credential has been
installed; the installer declares one `statusDataTemplate` entry for it, beside the others (the CompositionDefinition is the
installer's, not this chart's):

```yaml
statusDataTemplate:
  - forPath: childAccess
    expression: >-
      ${ if (.api.childAccess | type) == "object" then .api.childAccess else empty end }
    schema:
      type: object
      properties:
        version: {type: string}
        secretRef:
          type: object
          properties:
            name: {type: string}
            key: {type: string}
        identity: {type: string}
        observedAt: {type: string}
```

The expression as the tests run it (the text between `${ ` and ` }`):

```
if ((.api.childAccess | type) == "object")
then .api.childAccess
else empty
end
```

The CDC's generated Role for the RESTAction's read set gains `list configmaps` in the composition's namespace and nothing
else (no Secrets).

## What this does not verify

Rendering and the unit tests prove the objects, the role, the rotation arithmetic and the projection filter. Not proven
without a cluster: that vcluster's syncer copies the annotated token Secret and populates it, that the copy's `ca.crt` verifies the
served certificate, that the composition is re-rendered often enough for the parent Secret to follow a sync, and the chart
inspector's RBAC for the collection `lookup` of Secrets in the tenant namespace.
