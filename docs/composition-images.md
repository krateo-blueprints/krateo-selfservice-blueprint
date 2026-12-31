---
type: Decision
title: Composition images and reports (what a composition's pods run and what its blueprint reports, in its status)
description: The composition-images RESTAction, the status.runningImages, status.reports and status.reportsOmitted statusDataTemplate entries the child installer declares for every catalog blueprint, the pod-template label the blueprint contract requires, how a blueprint writes a report, and what is not read from the parent.
tags: [status, restaction, statusDataTemplate, images, reports, child, contract]
timestamp: 2026-12-31T00:00:00Z
---

# Composition images and reports

A CompositionDefinition has one `apiRef`. The platform's `composition-images` RESTAction is the one every catalog blueprint in
a child gets, so it carries both things a composition's status should say: the images its pods run, and the small reports
its blueprint writes ([Reports](#reports-of-a-blueprint)).

## What it records

Each composition in a child Krateo gets `status.runningImages`: the image digests its pods are running, as the
container runtime resolved them, sorted and without duplicates, at most 64. The child's own portal and tenant read that field; the parent does not read into the child.

## The RESTAction

`composition-images` (chart `composition-images`, installed once in the child's `krateo-system`) has two stages that do not depend on each other:

| Stage | Reads | Produces |
|---|---|---|
| `images` | pods in the composition's namespace whose label `krateo.io/composition-id` is the composition's UID | a JSON array of strings, the `imageID` of each container and init container |
| `reports` | ConfigMaps in the composition's namespace with that same label and the label `krateo.io/composition-report` | `{items, omitted}`: at most 5 reports, and how many more there are |

For `images`:

- The array is sorted and de-duplicated, then cut at `maxImages` (64). Core-provider projects the apiRef on every
  reconcile, so equal pods must give byte-identical output or every resync would write the status.
- `imageID` comes from `status.containerStatuses` and `status.initContainerStatuses`, never from the spec: a spec image
  may be a tag, the `imageID` is the digest the node ran. A container with no resolved digest yet is left out.
- Pods that are terminating, or in phase Failed or Succeeded, are ignored.
- The path takes its namespace and the id from the composition's extras (`compositionNamespace`, `compositionId`) with an
  empty default, and nothing from a prior stage, so core-provider grants it as a Role and RoleBinding in the composition's
  namespace. `status.apiRefRBAC.clusterWide` stays empty.
- `continueOnError`, on both stages: if a read fails, the previous value stays and the field is listed in
  `status.unrefreshedFields`; the other stage's field is refreshed as usual. The expressions end in `// empty` for this: a
  failed stage leaves no value, and without `// empty` the expression would write null, which drops the field. A read that
  succeeds and finds nothing is different: it writes the empty list.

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
  - forPath: reports
    expression: ${ .api.reports.items // empty }
    schema:
      type: array
      items:
        type: object
        properties:
          kind: {type: string}
          state: {type: string}
          message: {type: string}
          notHeld:
            type: array
            items:
              type: object
              properties:
                key: {type: string}
                reason: {type: string}
          truncated: {type: boolean}
  - forPath: reportsOmitted
    expression: ${ .api.reports.omitted // empty }
    schema:
      type: integer
```

The `schema` is required. Without it core-provider types the field as a string and the apiserver refuses the array. The
`maxItems` of `runningImages` is the same bound as `maxImages`. The bounds of `reports` are in the RESTAction's filter only: a
bound in the schema that the data does not meet makes the apiserver refuse the whole status write. An expression with no
output (the apiRef did not resolve) leaves the field as it was.

## Reports of a blueprint

A blueprint that has something to tell whoever ordered it renders a ConfigMap in the composition's namespace. It needs no
RESTAction, no `apiRef` and no rights of its own:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ .Release.Name }}-tags
  namespace: {{ .Release.Namespace }}
  labels:
    krateo.io/composition-report: tags    # the kind of the report: any label value, not empty
data:
  state: not-served                       # one short word of the blueprint's own
  message: This platform does not apply tags.    # one sentence, or ""
  notHeld: |                              # one "<key>: <reason>" a line, or ""
    team: not on the platform's key list
    (all): the platform's key list was not found
```

Krateo's post-renderer adds `krateo.io/composition-id`, the composition's UID, to every rendered object; the chart must not set
it. The composition then carries:

```yaml
status:
  reports:
    - kind: tags
      state: not-served
      message: This platform does not apply tags.
      notHeld:
        - {key: team, reason: not on the platform's key list}
        - {key: (all), reason: the platform's key list was not found}
      truncated: false
  reportsOmitted: 0
```

- **A list, not a map by kind.** Two ConfigMaps of the same kind both show; in a map the second would replace the first
  without a word. The order is by kind, then by ConfigMap name.
- **No report is an empty list, not an absent field.** An expression without output leaves the field as it was, so a report
  that is gone could never disappear. An absent `reports` means that it was never read.
- `kind` comes from the label. `state`, `message` and `notHeld` are the only keys read; any other key is ignored. A line of `notHeld` is
  split on the first `: `; a line without one becomes a `reason` with an empty `key`. Blank lines are dropped.
- **Limits:** 5 reports, 20 entries each, 40 characters for `state`, 300 for `message`, 100 for a `key`, 200 for a `reason`. Text
  that was cut ends in `…`, a report that lost anything has `truncated: true`, and `reportsOmitted` counts the reports
  beyond the fifth.
- **The text is untrusted.** Control characters, line separators and bidirectional overrides are removed, and a tab or a line
  break inside a text becomes a space. What is left is plain text: show it as text, never as markup.
- **A report is information, not a control.** Nothing may be allowed or refused because of a report.

The `openstack` component of a child is registered separately, with its own entries and without this `apiRef`, so it carries
neither `runningImages` nor `reports`.

### What it may read

core-provider derives a `Role` with `list` on `configmaps` in the composition's namespace, next to the one on `pods`, for the
group its controller presents to snowplow (`krateo:cdc:<resource>-<apiVersion>`). `status.apiRefRBAC.clusterWide` stays empty. RBAC cannot
limit a list by label, so **this group can list every ConfigMap of that namespace**, not only reports; the RESTAction asks
for the labelled ones and returns the three keys. For the group this is new.

### When the entries change

A changed `statusDataTemplate` changes the `status` schema of the blueprint's API, at the same version, and the settings of its
controller, whose pod restarts once per blueprint. The instances are not touched: no new Helm revision and no recreated pod.
`hack/kind-composition-reports.sh` measures this on a kind cluster, forward, back and forward again.

## Not read from the parent

Nothing on the parent reads the child's compositions: no ServiceAccount, no exported kubeconfig, no credential for the
child leaves it. This RESTAction and its apiRef serve the compositions inside the child, read there by the tenant and
by the child's own portal. The parent learns the child's images and health from the pods the child syncs to the host,
projected onto the child's own composition: see [child-composition-status](./child-composition-status.md).
