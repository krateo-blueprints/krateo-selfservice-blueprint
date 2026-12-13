---
type: Decision
title: Composition images (record the images a composition's pods really run in its status)
description: The composition-images RESTAction, the status.runningImages statusDataTemplate entry the child installer declares for every catalog blueprint, the pod-template label the blueprint contract requires, and the read-only reader of the child.
tags: [status, restaction, statusDataTemplate, images, child, contract]
timestamp: 2026-12-13T00:00:00Z
---

# Composition images

## What it records

Each composition in a child Krateo gets `status.runningImages`: the image digests its pods are running, as the
container runtime resolved them, sorted and without duplicates, at most 64. The platform reads that field from outside
the child to know which images a blueprint's compositions run, including an image a tenant chose with a values override.

## The RESTAction

`composition-images` (chart `composition-images`, installed once in the child's `krateo-system`) has one stage, `images`:

| Stage | Reads | Produces |
|---|---|---|
| `images` | pods in the composition's namespace whose label `krateo.io/composition-id` is the composition's UID | a JSON array of strings, the `imageID` of each container and init container |

- The array is sorted and de-duplicated, then cut at `maxImages` (64). Core-provider projects the apiRef on every
  reconcile, so equal pods must give byte-identical output or every resync would write the status.
- `imageID` comes from `status.containerStatuses` and `status.initContainerStatuses`, never from the spec: a spec image
  may be a tag, the `imageID` is the digest the node ran. A container with no resolved digest yet is left out.
- Pods that are terminating, or in phase Failed or Succeeded, are ignored.
- The path takes its namespace and the id from the composition's extras (`compositionNamespace`, `compositionId`) with an
  empty default, and nothing from a prior stage, so core-provider grants it as a Role and RoleBinding in the composition's
  namespace. `status.apiRefRBAC.clusterWide` stays empty.
- `continueOnError`: if the read fails, the previous value stays and the field is listed in `status.unrefreshedFields`.

## The pod-template label

The release name is not the composition name: core-provider appends a hash of the UID. Krateo's post-renderer stamps
`krateo.io/composition-id` on every rendered object, but not on the pod template inside a workload, so the pods do not
carry it. The blueprint contract therefore requires every workload's pod template to carry
`krateo.io/composition-id: {{ .Values.global.compositionId | default "" | quote }}` (`global.compositionId` is the
composition's UID, which core-provider injects into the values of every composition). The chart must never use
`required` for it: the render that records a chart's images does not inject `global.*`, so `required` would stop that
render and drop the chart from the image lock. Declare `global.compositionId: ""` in the chart's values instead. The
UID changes when a composition is recreated, which is right: the label names the composition that ran. Pods that a
workload controller outside the chart's templates creates (an operator, for example) do not carry the label and are not
listed; no namespace-wide fallback is used, because it would let a tenant claim pods that are not its blueprint's. See the `krateo-blueprint-pod-identity` policy in
`blueprint-contract`.

## The entry the child installer declares

The child's CompositionDefinitions for catalog blueprints are rendered by the installer from the entries
`selfservice-krateo` appends to the child installer's `components`; each carries:

```yaml
apiRef:
  name: composition-images
  namespace: krateo-system
statusDataTemplate:
  - forPath: runningImages
    expression: ${ .api.images }
    schema:
      type: array
      maxItems: 64
      items:
        type: string
```

The `schema` is required. Without it core-provider types the field as a string and the apiserver refuses the array. The
`maxItems` is the same bound as `maxImages`. An expression with no output (the apiRef did not resolve) leaves the field
as it was.

## The read-only reader

A ServiceAccount `composition-reader` in the child's `krateo-system`, bound by a ClusterRole to `get` and `list` on the
`composition.krateo.io` group and on `core.krateo.io` `compositiondefinitions`. Nothing else: no Secrets, no wildcard
verb, no write. A tenant is cluster-admin in its own child, so what the reader returns is the tenant's own claim and is
never trusted on its own.

**Delivery to the parent, with no person in the path.** The Vcluster composition asks vcluster's syncer, through
`exportKubeConfig.additionalSecrets`, to mint a token for that ServiceAccount and write a kubeconfig Secret named
`composition-images-reader` in the tenant's own host namespace (`tenant-<name>`). The kubeconfig holds the token, the
child's CA and the child's in-cluster Service as server, under the key `config`. Nothing is seeded in the child: no token
Secret exists there to be read or replaced. The syncer runs in the host namespace, which the tenant cannot reach; the
tenant can change what the account may do inside its own child, which is its own cluster already, but not which account
the Secret names nor the Secret itself, and the Secret reads no more on the parent than the tenant roles there allow
(none of them read Secrets). The default `vc-<name>` Secret, with the child's admin credential, is not used.
