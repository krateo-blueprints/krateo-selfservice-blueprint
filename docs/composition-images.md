---
type: Decision
title: Composition images (record the images a composition's pods really run in its status)
description: The composition-images RESTAction, the status.runningImages statusDataTemplate entry the child installer declares for every catalog blueprint, the pod-template label the blueprint contract requires, and what is not read from the parent.
tags: [status, restaction, statusDataTemplate, images, child, contract]
timestamp: 2026-12-13T00:00:00Z
---

# Composition images

## What it records

Each composition in a child Krateo gets `status.runningImages`: the image digests its pods are running, as the
container runtime resolved them, sorted and without duplicates, at most 64. The child's own portal and tenant read that field; the parent does not read into the child.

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
  The expression ends in `// empty` for this: a failed stage leaves no value, and without it the expression would write null,
  which drops the field.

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
    expression: ${ .api.images // empty }
    schema:
      type: array
      maxItems: 64
      items:
        type: string
```

The `schema` is required. Without it core-provider types the field as a string and the apiserver refuses the array. The
`maxItems` is the same bound as `maxImages`. An expression with no output (the apiRef did not resolve) leaves the field
as it was.

## Not read from the parent

Nothing on the parent reads the child's compositions: no ServiceAccount, no exported kubeconfig, no credential for the
child leaves it. This RESTAction and its apiRef serve the compositions inside the child, read there by the tenant and
by the child's own portal. The parent learns the child's images and health from the pods the child syncs to the host,
projected onto the child's own composition: see [child-composition-status](./child-composition-status.md).
