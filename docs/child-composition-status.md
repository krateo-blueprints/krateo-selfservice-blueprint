---
type: Decision
title: Child composition status (a child is just another composition: its images and health, read from the pods it syncs to the host)
description: How the SelfserviceKrateo composition carries status.runningImages, status.runningImagesByComposition and status.childPlatform, all read from the pods vcluster syncs into the composition's own host namespace; the fifteen statusDataTemplate entries as one component entry file the installer must carry, the RBAC identity and grant, the 403 a tenant gets for another namespace, and what the host cannot see. Replaces the reader-kubeconfig design.
tags: [status, restaction, statusDataTemplate, images, health, vcluster, rbac]
timestamp: 2026-12-13T00:00:00Z
---

# Child composition status

## Principle

A child (a tenant's vcluster) is one more composition. The platform learns about it the way it learns about any
composition: the composition's own `status`, projected by core-provider from a RESTAction the CompositionDefinition
names in `apiRef`. Nothing on the parent reads into a child cluster: no child credential, no kubeconfig, no
cross-cluster call. An earlier design had the child export a read-only ServiceAccount token to the host so the parent
could list the child's compositions. It is gone: no ServiceAccount, ClusterRole or binding in the child, no
`exportKubeConfig.additionalSecrets`, no extra certificate name.

## Where the data comes from

vcluster syncs every pod the child runs into the child composition's host namespace (`tenant-<name>`), and the host
sees them as ordinary pods. They keep their original labels (`app.kubernetes.io/name`, `app.kubernetes.io/version`,
`krateo.io/composition-id`, ...) and gain `vcluster.loft.sh/namespace` (the inner namespace) and
`vcluster.loft.sh/managed-by=<instanceName>`. Their status carries the real `containerStatuses[].imageID` digests and
the Ready condition. Images and health are therefore readable from the host, in the composition's own namespace.

## The stage

`selfservice-status` (the RESTAction the SelfserviceKrateo CompositionDefinition already names in `apiRef`; a
CompositionDefinition takes one `apiRef`, so the new reads are one more stage there, not a second RESTAction) gains
`childFleet`. It `dependsOn` the `vcluster` stage, which returns the instance name, and lists pods in
`${compositionNamespace}` with `labelSelector=vcluster.loft.sh/managed-by=<that name>`. The instance name is the
value vcluster stamps as `managed-by`; it equals the composition name unless `instanceName` was set differently, which
is why it is read from the Vcluster CR and not assumed. It is the same path as the existing `childPods` stage, so
snowplow serves both from one cached list, and the selector is always present (an unknown name selects nothing), so
the read never widens to a namespace-wide or cluster-wide pod watch.

The filter ignores a pod without a non-empty `managed-by` label, terminating pods, and pods in phase Failed or
Succeeded, and returns one object:

```
{ images:        [ "<imageID>", ... ]                       sorted, deduplicated, at most 64
  byComposition: [ {compositionId, group, kind, namespace, images}, ... ] sorted by compositionId, at most 64; images at most 16
  platform: { total, ready, notReady,
              notReadyPods: [ {namespace, name, count, reason} ],  sorted by (namespace, name), at most 50
              versions: { "<app name>": "<version[,version]>" } } }   krateo-system pods that carry app.kubernetes.io/version
```

- `images` reads `status.containerStatuses` and `status.initContainerStatuses` `imageID` and keeps only values that
  end in a `sha256` digest, never the spec image. The list is the whole child: platform and tenant workloads.
- `byComposition` groups the pods that carry the preserved `krateo.io/composition-id` label (the blueprint contract
  puts it on every pod template) by that id. `group` and `kind` are the composition's API group and Kind, from the
  preserved `krateo.io/composition-group` and `krateo.io/composition-kind` pod-template labels (empty string when a pod
  lacks them). The blueprint contract requires all three on the pod template, written from the values Krateo injects
  (`global.compositionId`, `global.compositionGroup`, `global.compositionKind`, in plumbing `InjectGlobalValues`, v1.138.1),
  with `| default "" | quote`, never `required`. A consumer maps a claim to a blueprint by `kind`. Pods without the
  composition-id label are in `images` only.
- `notReadyPods` groups the pods that are not Ready by inner namespace and `app.kubernetes.io/name` (falling back to
  `app`, then `(unlabelled)`). `reason` is, in order: a container's waiting or terminated reason (`CrashLoopBackOff`,
  `ImagePullBackOff`, `ContainerCreating`), the Ready condition's reason, an unscheduled pod's `PodScheduled` reason
  (`Unschedulable`), the phase. A group with several reasons lists them sorted, joined by `, `.
- `versions` maps each component in the child's platform namespace (value `platformNamespace`, default `krateo-system`) to its `app.kubernetes.io/version`. Two replicas on two
  versions (a rollout) show both, sorted, joined by `,`.
- The output is a function of the set of pods, not of their order, so a resync with no change writes nothing.
- The stage is `continueOnError`: a failed read leaves the previous values and lists them in `status.unrefreshedFields`.

## The assistant, on or off and why

The portal route `selfservice-status` already reads carries two more annotations: `krateo.io/assistant` (`On` or `Off`) and, only while off, `krateo.io/assistant-reason`. The reason is one of three fixed texts and names no tenant: `switched off for the platform (agents-enabled)`, `this tenant isn't on the platform's list (agents-tenants)`, `switched off in the tenant's own settings`. The platform order is the platform switch, then the list, then the tenant's own settings. The component entry carries two entries beside `plan`: `assistant` from `.api.portal.items[0].metadata.annotations["krateo.io/assistant"]` and `assistantReason` from the other annotation (empty while on). No new stage and no new right: the route is already read.

## The Git login, handed over or not

The same route carries `krateo.io/git-login`, which the entry `gitLogin` shows in the customer's status. It is one of four fixed texts:

| `status.gitLogin` | Meaning |
|---|---|
| `handed over` | the platform's Git login is delivered to this customer |
| `not named in git-provider-token-tenants` | the customer is missing in that platform key; the login comes by itself once the name is there |
| `own Git connection` | the customer's own connection is the source, whatever the list says |
| `removed after a disconnect` | the customer had a connection and removed it; the platform's login comes back only with the customer in both lists |

It says what this chart delivers, not whether the Git server accepts it. It is empty when the platform hands out no login. The rules are in
`docs/configuration.md`, "The credential follows the customer's connection".

## The entries the installer carries

The SelfserviceKrateo CompositionDefinition is owned by the platform installer (a Helm-managed object of the parent's
installer release, with `krateo.io/tier: catalog`). This chart does not render it: `chart/compositiondefinition.yaml` is the release
asset for registering the chart by hand and carries no `apiRef`. What the installer registers it with, `apiRef`
(`selfservice-status`), `upgradePolicy` and all fifteen `statusDataTemplate` entries (`url`, `plan`, `expiresAt`, `assistant`,
`assistantReason`, `gitLogin`, `health`, `runningImages`, `runningImagesByComposition`, `childPlatform`, `childAccess`, `console`, `ownerMembership`, `tenantIsolation`,
`tenantSeparation`), is one file:
`selfservice-status/component-entry/selfservice-krateo.component-entry.yaml`,
attached to every release as `selfservice-krateo.component-entry.yaml`. **The installer must carry that file as it is.** Without it a
new installation has no status block and the portal shows no address, plan or expiry for a tenant. Each `schema` in it is required
(without it core-provider types the field as a string).

`selfservice-status/tests/component-entry.sh` keeps the file honest: each expression equals its `selfservice-status/tests/*-expression.jq`
file; the five that read the portal route run against the route the chart renders; every entry has a `type` or a `schema`; every
stage an expression reads exists in the RESTAction.

The three entries this page is about, `runningImages`, `runningImagesByComposition` and `childPlatform`, each have no output until
the Vcluster is found and the stage answered, so a composition that is new, or a pass where the read failed, keeps its last value
and never reports a false zero.

## RBAC

- **Which identity.** The status is projected by the composition-dynamic-controller of the SelfserviceKrateo kind. It
  presents an authn-issued token whose subject is the group `krateo:cdc:<resource>-<apiVersion>` (for example
  `krateo:cdc:selfservicekrateos-v0-2-130`), and snowplow resolves the RESTAction's in-cluster stages as that group,
  not as the controller's ServiceAccount (core-provider `restactionrbac/generate.go`, `deploy/authnmapping.go`).
- **Which grant.** core-provider generates it: on deploy it asks snowplow for the RESTAction's read set, and because
  every path takes its namespace from the composition's extras, each row becomes a `Role` and `RoleBinding` in the
  composition's namespace (`status.apiRefRBAC.namespaces`), bound to that group, with the read verbs of the row. The pod
  row already existed for `childPods`, so `childFleet` adds no row: `list pods` in `tenant-<name>`, `list vclusters`,
  `get`/`list httproutes`, nothing else. No Secrets, no cluster-wide grant (`status.apiRefRBAC.clusterWide` stays
  empty). This chart renders no RBAC for it, deliberately: the group name carries the served version of the kind, so a
  grant rendered here would name the wrong group at the next version, and the generated Role is already the narrowest
  expressible grant.
- **A tenant cannot use the RESTAction to read another namespace.** The `/call` endpoint requires `get` on the
  RESTAction as the caller, and a stage with no `endpointRef` runs as the caller (snowplow `resolve.go`). The
  namespace in the path is `compositionNamespace` from the request's extras. A tenant who calls the RESTAction with
  another namespace in its extras is therefore evaluated as itself: the tenant roles hold no `list pods` in any other
  namespace, so the apiserver answers 403 with the tenant's own identity, and `continueOnError` leaves the field empty
  rather than hiding the denial. The controller's grant is a different identity and is not reachable from the call.
- **Cost.** Reading pods makes snowplow keep a pods watch; the labelSelector (`managed-by=<name>`) is in every path, so
  each child has its own small cell and no cluster-wide pod watch is kept for this.

## What the host cannot see

Only pods are visible from the host. Facts that live only in the child's etcd are not: the child Installer's version and
Ready condition, the child's CompositionDefinitions, and a composition whose pods are all fine but whose CR is not
Ready. They are shown, in full, by the child platform status page inside the child (`docs/child-platform-status.md`),
which runs under the tenant's own RBAC there. The numbers here are a count of pods the child runs, not a verdict of its
control plane. `runningImages` is complete for pods the child runs now; a pod that has exited is, by design, not listed.
Also: a tenant is cluster-admin in its own child, so these labels are the tenant's own claim (a tenant can label a pod
with another composition's id); the platform reads them as such.

## What stays in the child

The `composition-images` RESTAction and the apiRef that catalog blueprints in the child declare stay: they give each
composition inside the child its own `status.runningImages`, readable by the tenant in its own child, and by the child
platform status page. They no longer feed anything on the parent.

## The console state (`status.console`) and its object

The four strings of the OpenStack console's client (`clientId`, `found`, `written`, `confirmed`; the chart's `selfservice-krateo.consoleState`) are written twice,
from the same render: as the annotation `selfservice.krateo.io/console` on the Vcluster object (the status reads it there) and, on a platform, as a ConfigMap
per customer named `<customer namespace>-<cluster>-console-state`, label `krateo.io/purpose=console-state`, in the namespace of the platform key
`console-reports-namespace` (`krateo-system` without it). Its data holds those four keys and two more, `blueprint` (`openstack`) and `console` (`keystone`), which say
whose console it is, and nothing else. Anything that reads the state outside the status reads the ConfigMap: it needs a read on ConfigMaps of one namespace and no right
on the Vcluster kind. `chart/tests/vcluster_no_secret_value_test.yaml` fails when a value read from a Secret reaches the Vcluster object. A customer that the platform key
`openstack-sso-tenants` lists with the sign-in switched off has the object too, with `found: "unused"`; its status has no console state. An absent object
means not measured, never ok. Both carry the state as of the customer's last render (the last reconcile of the customer's composition) and no time of
their own. Changing the annotation or the object does not restart the customer's control plane and adds no inner Helm revision.
