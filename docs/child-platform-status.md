---
type: Decision
title: Child platform status (the tenant's own view of its child Krateo)
description: The child-platform-status chart, a portal page inside each child that shows the child installer's chart version, its Ready condition and the compositions that are not Ready; the widget to RESTAction to compositions chain, why the installer's own CompositionDefinition cannot project these fields, the field shape, RBAC, and the demo test plan. On by default.
tags: [status, portal, restaction, widgets, child, tenant]
timestamp: 2026-12-13T00:00:00Z
---

# Child platform status

A tenant's admin opens their child portal and sees, on one page, which Krateo version the child runs, whether
it is Ready, and which of the child's compositions are not. It is read **inside the child**, by the child's own
snowplow: there is no collector, no credential that crosses clusters, and no change to core-provider or snowplow.

On by default (`childKrateo.platformStatus.enabled: true`). With it set to false the `Vcluster` CR is byte-identical to a render
without this feature. Platform-wide: it is part of the `ChildPlatformProfile`.

## The chain

```
Flex page-platform-status  (sidebar: Platform > Platform status, /platform-status)
  |- PageHeader platform-status-header
  |- Listy      platform-status-figures    four figures: Installer, Compositions, Ready, Not ready
  |- Table      platform-status-not-ready  one row per composition that is not Ready
  |   (or Result platform-status-all-ready when there are none)
  `- Result     platform-status-unavailable  only when nothing could be read and a read failed
        each one reads the RESTAction platform-status (apiRef)
              stage crds             CompositionDefinitions the caller may list
              stage allCompositions  one cluster-scope LIST per generated kind, kept where the caller may list it
```

This is Krateo's own pattern: a widget calls a RESTAction, the RESTAction lists compositions, and the
compositions carry the fields their own `status` holds. The two stages are the ones the portal's compositions
list uses (`portal.crdsStage`, `portal.allCompositionsStage`), so a caller sees only what their own RBAC lets them
list, with no hardcoded namespace and no tenant ClusterRole.

## Why the conditions are read, not projected by the installer's CompositionDefinition

The preferred shape is a composition whose CompositionDefinition carries `apiRef` and `statusDataTemplate`, so a
RESTAction projects `version`, `ready` and `notReady[]` into the composition's own status. The component entries
of the installer do exactly that (for example `internal-ca-bundle` and `selfservice-status`).

The child's top-level **Installer** CompositionDefinition cannot. In installer 0.3.806 it is built by
`templates/self-bootstrap.yaml` from the chart's own template, with `spec.chart` and `spec.controller.resources`
only, and applied by a hook; no value reaches it, and `childKrateo.*` writes `components[]` and `componentValues`,
which describe the components, not the Installer's own definition. The installer's `values.schema.json` declares
`apiRef` and `statusDataTemplate` only on `components[]` entries. So this page reads what every composition
already has:

| Field | Source |
|---|---|
| installer version | `status.helmChartVersion` of the `Installer` composition (core-provider writes it after each install) |
| installer Ready | its `Ready` condition in `status.conditions` |
| not Ready | any composition whose `Ready` condition is not `True`, or that has none |
| short reason | the `Ready` condition's `reason` (`NoReadyCondition` when there is no such condition), and its `message` cut to 120 characters |

If a later installer lets its own CompositionDefinition take an `apiRef`, the RESTAction here becomes that
RESTAction and the page reads the projected status; nothing in the widgets changes.

## The field shape

The RESTAction `platform-status` (in the page namespace `krateo-platform-status`) returns one object.

```yaml
failed: false                     # true only when nothing was read and a read failed
error: ""                         # the first read error, cut to 300 characters
installer:
  found: true
  name: installer
  namespace: krateo-system
  version: 0.3.806
  ready: true
  reason: ""                      # the Ready reason when not ready
  message: ""
counts: {total: 41, ready: 40, notReady: 1, shown: 1, more: 0}
notReady:                         # sorted by kind, namespace, name; cut at maxNotReady (50)
  - {kind: KeycloakConfig, name: example, namespace: krateo-system, reason: Creating, message: ""}
stats: [...]                      # the four Listy tiles, with their colour and highlight
emptyTitle: Every composition is Ready.
emptyText: ""
```

Deterministic: the list sorts before it is cut, the counts are over everything read, and the same compositions in
any order give byte-identical output (`child-platform-status/tests/filters.sh`).

Colour marks an exception only: a missing or not Ready Installer is orange, a not Ready count above 0 is red and
highlighted; every caption says the same in words.

## RBAC

- The page namespace grants each `readerGroups` entry `get` and `list` of the widgets and of `restactions` there. The
  groups are the child's admin group (platform key `admin-group`, default `admins`) and, when parent SSO is on, the instance's parent-SSO group (the same two the
  service desk uses). The sidebar discovers the namespaces where the caller may list page roots, so a group with no
  binding never sees the entry.
  The Role and RoleBinding of a group are named `<group>-read-platform-status-page`. A group that is not a legal object name
  (a full path such as `/acme/dev`) gets `<sanitised>-<first 8 hex of sha256(group)>` in place of `<group>`; the binding's
  subject is always the group string as given.
- The data is the caller's own: snowplow lists compositions and compositiondefinitions as its own account and keeps
  only the objects the caller may `list`. The child's admins are cluster-admin inside the child. A caller with no
  grant gets an empty list, which the page words as "No compositions are readable by you", never as "all Ready".
- No ClusterRole, no tenant grant on a ClusterRole, and **no Secret is read**: neither the Role nor the RESTAction
  names a Secret, a ConfigMap or a `spec`.
- New Roles and RoleBindings take effect in the child within about a second; no snowplow restart is needed. The
  caveat is the token: groups come from the user's token, so a user whose token was minted before the group
  mapping existed must sign in again (or refresh) to see the page.

## How it reaches a child

`chart/templates/vcluster.yaml` appends one more init-helm entry, last, after the child installer and
composition-images: chart `child-platform-status` from `oci://ghcr.io/krateo-blueprints/charts`, at this chart's own
version, release `platform-status` in the child's `krateo-system`. The widget and RESTAction CRDs appear once the
child installer has installed the frontend and snowplow, so the entry is retried every 10 seconds until they exist,
the same way the OIDCConfig and the composition-images RESTAction are delivered. The chart is released with this
one under the same tag and is indexed (the child pulls it anonymously); the first release makes its GHCR package
private, as for every new chart, until a maintainer makes it public (docs/release.md).

Needs a child installer that installs the frontend with the widget CRDs at frontend-crd >= 1.8.133 and snowplow
>= 1.12.92 (installer 0.3.806 pins 1.8.205). `child-platform-status/hack/check-widgets.sh` validates the rendered
widgets against the frontend CRDs the pinned installer pins, with a planted wrong type that must fail.

The page is on by default. Existing children get it on their next roll, and that roll changes one thing: the child's
init-helm list grows by one entry (`platform-status`, last). vcluster 0.36.4 restarts the child control plane for it:
the whole vcluster config, `experimental.deploy` included, is hashed (`chart/templates/_vclusterconfighash.tpl:1-4`
@v0.36.4) into the pod template annotation `vClusterConfigHash` (`chart/templates/statefulset.yaml:49` @v0.36.4), and
the StatefulSet's `RollingUpdate` strategy (`statefulset.yaml:43` @v0.36.4) replaces the pod when it changes. The
restarted syncer then applies the list and reports success once the chart count matches the list length
(`pkg/controllers/deploy/deploy.go:142` @v0.36.4). Turn the page off for a release with
`childKrateo.platformStatus.enabled: false`; that render is byte-identical to one without the feature.

## Demo test plan (tenant acme, child portal)

Preconditions: the parent runs this release with `childKrateo.platformStatus.enabled: true`; the acme child runs
installer 0.3.806.

1. In the acme child, `helm -n krateo-system list` shows the release `platform-status` deployed. The namespace
   `krateo-platform-status` holds one Flex, one PageHeader, one Listy, one Table and two Results, and the RESTAction
   `platform-status`.
2. Wait about 5 seconds for the Roles and RoleBindings to be picked up. No restart.
3. Sign in fresh (a token minted earlier does not carry the group) to the acme child portal as the acme admin (the tenant's own sign-in, not a break-glass account). The
   sidebar shows Platform > Platform status.
4. Open `/platform-status`. Expect: the Installer figure reads `0.3.806` with the caption `Ready`, neutral colour;
   Compositions equals the count on `/compositions`; Not ready is `0` and the page shows "Every composition is Ready."
   (If some compositions are still converging, they are listed with their Ready reason and the Installer figure is
   still `0.3.806`.)
5. Fault check: scale a composition's controller down, or create a composition with a failing chart; reload. The Not
   ready figure rises and turns red, and the row names the kind, the name, the namespace and the Ready reason, in
   kind, namespace, name order. Remove it; the row leaves.
6. Reload twice with no change and compare the page data (`/call` of the RESTAction): byte-identical.
7. Access: a child user without `list` on compositions sees "No compositions are readable by you", not zero
   not-Ready compositions. No Secret appears in the network responses.
