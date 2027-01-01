---
type: Component
title: krateo-selfservice-blueprint — index
description: The map of the krateo-selfservice-blueprint doc bundle — a Krateo blueprint that provisions an isolated child Krateo inside a vcluster, seeds a tenant admin, and pre-registers the OpenStack catalog.
resource: oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo
tags: [blueprint, selfservice, vcluster, openstack, compositiondefinition]
timestamp: 2026-08-11T00:00:00Z
---

# krateo-selfservice-blueprint

A Krateo blueprint (kind `SelfserviceKrateo`, group `composition.krateo.io`, registered with a `core.krateo.io/v1alpha1` `CompositionDefinition`) that provisions an
**isolated child Krateo** inside a [loft/vcluster](https://github.com/loft-sh/vcluster)
virtual cluster, seeds a **per-tenant admin user** into that child, and pre-registers
the **OpenStack catalog blueprint** so the tenant admin can self-serve an OpenStack
install from their own portal.

The whole virtual control plane and its seeding are declarative — **no Jobs, no
container images of our own**. The chart renders a single `Vcluster` CR
(`composition.krateo.io`); its Composition Dynamic Controller helm-installs
loft/vcluster, and the child Krateo install plus tenant seeding ride vcluster's own
init stage (`spec.experimental.deploy.vcluster.{helm,manifests}`).

Published to `oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo`.

## The bundle (start here)

- [overview](./overview.md) — the design, the substrate migration from k3k to
  vcluster, the zero-Job seeding path, and the one-namespace-per-tenant rule.
- [usage](./usage.md) — the prerequisites, how to register the `vcluster`
  CompositionDefinition, and how to create a `SelfserviceKrateo` CR.
- [etcd-backup](./etcd-backup.md) — snapshots, about every 6 hours, of an etcd child's disk, and how to restore one
- [alerts-maintenance](./alerts-maintenance.md) — every Alert the charts render, its maintenancePolicy, and the alert-provider-crds version it needs
- [backup-copy](./backup-copy.md) — the write-once S3 to S3 copier for barman-cloud backups and write-once objects: guarantees, checksum, result line, Alerts
- [child-substrate-upgrade](./child-substrate-upgrade.md) — where a child's vcluster, Kubernetes, etcd and CoreDNS are pinned, and the upgrade order
- [instance-name](./instance-name.md) — the platform name: a name another customer already uses is refused at render
- [child-storage-class](./child-storage-class.md) — the StorageClass of a new platform's volumes: one platform key, new platforms only, what an existing one keeps
- [tenant-network-isolation](./tenant-network-isolation.md) — the network rules between the tenants of one customer platform, what the render refuses, the order of switching on and off
- [child-keycloak-one-source](./child-keycloak-one-source.md) — moving a child's Keycloak and its Postgres operator to the installer's keycloak feature: ownership, CloudNativePG and Keycloak upgrades, rollback
- [configuration](./configuration.md) — every form field and static value: the
  vcluster substrate, the child installer lineage, the catalog blueprints, ingress,
  and SSO federation.
- [api](./api.md) — the `SelfserviceKrateo` CRD (generated from
  `values.schema.json`) and the `CompositionDefinition` that registers this blueprint.
- [examples](./examples.md) — the runnable example under `examples/`.
- [release](./release.md) — how a tag ships the chart to GHCR.
- [child-platform-profile](./child-platform-profile.md): the `child-platform-profile` platform chart (and its sibling `child-platform-profile-crd`, deployed first), the cluster-scoped
  `ChildPlatformProfile` named `default` that holds every platform-wide setting of a child; the blueprint reads it with
  `lookup` and refuses to render without it, so its schema holds tenant inputs only.
- [tenant-access](./tenant-access.md): the `tenant-access` platform chart, which lets a tenant
  read (own namespace only, never Secrets) the resources its composition manages.
- [llm-credits](./llm-credits.md): USD LLM credits: the trial-reaper computes each tenant's spend against its plan allowance, writes llm-credit-state, and the gateway key carries the suspension (HTTP 402).
- [child-admin-password](./child-admin-password.md): The child admin's password: generated in the tenant's namespace and synced into the child, never in a composition; who can read it; how an existing tenant moves over without a lockout; what restarts.
- [llm-key-rotation](./llm-key-rotation.md): Rotating a tenant's LLM client key: the overlap, switch, done annotation, what each phase interrupts and leaves behind.
- [llm-key-rotation](./llm-key-rotation.md): Rotating a tenant's LLM client key: automatic, External Secrets generator and refresh interval, on demand by force-sync, the grace window, what each consumer does.
- [llm-credit-state-contract](./llm-credit-state-contract.md): the public contract of the `llm-credit-state` ConfigMap: fields, `state` values, the consumer rule (only `active` serves), cadence, compatibility promise and reader RBAC.
- [log-shipper](./log-shipper.md): the per-tenant log shipper: each child's pod logs into its own
  ClickHouse, with one stock otel-collector DaemonSet per child in a shared namespace; off by default
- [service-desk](./service-desk.md): support requests from a child portal to Krateo's Zendesk as the tenant's own support contact: what `childKrateo.serviceDesk` renders, the token Secret contract; off by default
- [service-desk-demo-runbook](./service-desk-demo-runbook.md): the order to bring the child service desk up for one tenant: Zendesk setup, CR edit, wait, the run-once authorization script, first test request
- [git-provider-token](../git-provider-token/README.md): the `git-provider-token` platform chart, which mints a one-hour GitHub App token with External Secrets Operator and serves only the token to tenant namespaces; the platform keys that deliver it into each child are in [configuration](./configuration.md).
- [tenant-capacity](./tenant-capacity.md): the `tenant-capacity` platform chart, which refuses a
  new `SelfserviceKrateo` once the platform runs the admin-configured maximum (`max-children`).
- [blueprint-contract](./blueprint-contract.md): the `blueprint-contract` platform chart, two Kyverno ValidatingPolicies: a descriptor check (contract
  sections, role mapping, capability aggregation, ticket queue, usage metrics) and a registration check (a blueprint's CompositionDefinition has a
  descriptor that passes the same rules); Audit by default.
- [blueprint-close](./blueprint-close.md): the `blueprint-close` chart, a native ValidatingAdmissionPolicy that refuses new applications of a blueprint that is no longer offered.
- [blueprint-rollout](./blueprint-rollout.md): the `blueprint-rollout` platform chart, a Kyverno ValidatingPolicy that guards the
  admin ConfigMap recording each blueprint's rollout stage and tenants: forward-only, after a passing test, by approvers.
- [blueprint-sandbox](./blueprint-sandbox.md): the `blueprint-sandbox` platform chart, the first layer of a blueprint's sandbox test: a request
  ConfigMap starts a run in its own stamped, confined namespace, and the platform alone writes the result to the rollout ConfigMap.
- [tenant-onboarding](./tenant-onboarding.md): the `tenant-onboarding` platform chart, a Kyverno
  GeneratingPolicy that onboards human sign-ins as `tenant-<username-label>` and never deletes a
  tenant; replaces the hand-applied `tenant-namespace-on-login`.
- [sign-in-trigger](./sign-in-trigger.md): what starts `tenant-onboarding` and `user-layouts`, the session Secret or authn's Person object, and what
  a change means for objects that exist.
- [tenant-onboarding-migration](./tenant-onboarding-migration.md): the runbook that hands onboarding from `tenant-namespace-on-login`
  to the chart with no tenant lost; its command blocks are run by a CI e2e on kind.
- [user-layouts](./user-layouts.md): the `user-layouts` platform chart, two Kyverno GeneratingPolicies that
  give each human one `dashboard-<hex>` layout ConfigMap with a Role scoped to it; removes them when the person is removed.
- [child-readiness](./child-readiness.md): the `selfservice-status` stages that say whether the child
  portal's frontend, authn and snowplow pods are Ready, and the `health` statusDataTemplate entry (with its exact object `schema`) that
  holds a `SelfserviceKrateo` at `Creating` until they are.
- [child-cause](./child-cause.md): why a tenant's platform has not come up (the child installer's `Ready` condition, e.g. a name that does not
  resolve), carried by one small reporter pod and a force-synced ConfigMap into `status.health`, masked and capped on the host, with a hint; `childPlatform` says `installing`.
- [github-property-definitions](./github-property-definitions.md): the parent chart that defines one GitHub custom property per tag key, orphaned, with a token no tenant can read.
- [child-tag-properties](./child-tag-properties.md): how a child gets the tag keys mirrored to GitHub custom properties (host ConfigMap
  synced from the parent), the `RepoCustomPropertyValue` kind and its Configuration, and the per-child installer floor.
- [composition-images](./composition-images.md): the `composition-images` RESTAction and the entries that show the image digests a
  composition's pods run (`status.runningImages`) and the reports its blueprint writes (`status.reports`), the pod-template label the contract requires, and why the parent does not read the child.
- [child-composition-status](./child-composition-status.md): the child as a composition: `status.runningImages`, `runningImagesByComposition` and `childPlatform`
  read from the pods vcluster syncs to the host, the statusDataTemplate entries, the RBAC identity and grant, and what the host cannot see.
- [child-access](./child-access.md): a read-only identity in each child, a kubeconfig Secret for it on the parent, and `status.childAccess` (off by default)
- [owner-membership-by-account-id](./owner-membership-by-account-id.md): the owner's membership bound to the account's id, the stages `off`, `add`, `switch` of `parent-sso-membership-by-id`, their order and checks
- [child-platform-status](./child-platform-status.md): the `child-platform-status` chart, a page in each child portal that shows the child installer's
  version and Ready condition and the compositions that are not Ready, read inside the child; why the installer's own CompositionDefinition cannot project
  them, the RBAC, the field shape and the demo test plan.
- [child-agent-gateway](./child-agent-gateway.md): why the Autopilot rail 404ed in a child and the fix: each child with agents runs its
  own agent gateway, exposed by the tenant edge on `agent.<tenant>.<domain>`; TLS, DNS, token validation, quota, live check.
- [child-assistants-network](./child-assistants-network.md): network rules for the assistants, their tool servers, controller, dashboard and database - each admits only the callers it needs; why on the host, how the every-pod policy gives way, the safe upgrade order.
- [log](./log.md) — curated history, including the k3k → vcluster migration.
- [llms.txt](./llms.txt) — the version-pinned doc index of this bundle.

## Layout

- `chart/` — the blueprint chart:
  - `templates/vcluster.yaml` — renders the single `Vcluster` CR and folds the child
    Krateo installer + tenant-admin Secret into vcluster's init stage.
  - `templates/ingress.yaml` — the per-tenant Gateway API edge (Gateway, HTTPRoutes,
    alias Services, cert-manager Certificate), rendered only when
    `childKrateo.ingress.domain` is set.
  - `templates/_helpers.tpl` — names and labels.
  - `values.yaml` + `values.schema.json` — the form fields and static substrate config.
- `chart/compositiondefinition.yaml` — this component's own registration
  (`spec.chart.version: CHART_VERSION`, stamped from the release tag).
- `.github/workflows/` — `lint.yaml` (helm lint / render / determinism / zero-Job
  gate + the shared `lint-docs`), `release.yaml` (GHCR + Marketplace index),
  `security.yml`.
