---
type: Decision
title: The Keycloak application moves to the installer's definitions (handover Job)
description: The one-shot Job, off by default, that hands the Keycloak application of a child from child-sso-federation's definitions to the platform installer's.
tags: [keycloak, installer, child, sso-federation, handover]
timestamp: 2026-12-25T00:00:00Z
---

# The Keycloak application moves to the installer's definitions

`childKrateo.keycloak.definitionHandover` (default `enabled: false`) seeds one Job in the child, next to the database handover Job. It needs
`childKrateo.keycloak.source: installer`. `installerRelease`, the Helm release name of the installer's objects in the child, has no default:
the render refuses `enabled: true` without it.

## What the Job does

Every check runs before the first change, and any failed check stops the Job with nothing changed. It repairs nothing and deletes nothing.

0. The federation release was applied with `keycloak.source: installer`: the ConfigMap `child-sso-federation-keycloak-source` (read by name) says so, with a chart version at or above the floor, and every preflight Job of that release has ended.
1. The database handover Job has recorded `moved` or `fresh`.
2. The installer's definitions exist and are Ready: the Keycloak chart at 0.14.0 or later (compared as versions) and the config definition.
3. No definition of either chart is being deleted, and the Keycloak kind serves a version other than the placeholder `vacuum`.
4. Every field the render writes for the installer (the same `componentValues.keycloak` node, so the two cannot drift apart) equals the same
   field of the live application. All differences are printed.
5. The UIDs of the application, the CloudNativePG Cluster and its volume claims are recorded.

Then, in this order: the live annotation `helm.sh/resource-policy: keep` on the definition both sides name `keycloak-config-kog` (read back);
the ownership marks of the installer's release on that definition and on the two applications; the application's definition label. After
settling, the UIDs are compared again and the result is written to the ConfigMap `keycloak-definition-handover`.

## Order

child-sso-federation applied with `keycloak.source: installer` (the floor release; it writes neither Keycloak object), then the database copy, then this Job, then child-sso-federation 0.6.0 (which removes its own definitions). The Job moves nothing in a step in which a
definition is removed or changes version.

Checked by `hack/check-definition-handover.sh` (every stop leaves zero changes) and `chart/tests/child_keycloak_definition_handover_test.yaml`.

## The gate for child-sso-federation 0.6.0

A federation release from 0.6.0 refuses to render while the Keycloak application still belongs to the definitions of the earlier release.
Inside a child a refused render of a release with two or more revisions is retried every few seconds and rolled back each time, so the
refusal is not a safe stop. The platform therefore writes a pin of 0.6.0 or later into a child's init list only once that platform's own
handover Job has reported:

- the Job's Pod (vcluster syncs it to the platform's namespace on the host) belongs to this platform's vcluster and namespace, is
  Succeeded with exit code 0, and its container termination message is exactly `result=relabelled definition=<name>` on its first line;
- the answer is kept in a ConfigMap `<name>-federation-handover` in the platform's namespace (`state` held or open, `reason`, `definition`,
  `seenAt` taken from the Pod), read at each render; once it says `open` it stays open whatever the Pod does later;
- until then the init list carries 0.5.2, so it does not change and the child gets no new revision, and the Vcluster object carries the
  annotation `selfservice.krateo.io/federation-held`;
- once the record says open, a lower pin or another source stops the render with a sentence, and the record is never dropped from the render;
  on an installer platform the live init list is read on an upgrade: a live list that already names 0.6.0 or later with a lower pin, a missing
  record or a record that is not open stops the render, so the render never goes back to 0.5.2;
- the record is kept in the render as long as it says open, whatever the switches say (federation off included); the stop sentences are tied to
  federation being on again;
- the one case the host does not catch: the record deleted by hand, the source and the pin changed, all at once;
- a list of Vclusters that was answered without this platform's Vcluster means it does not exist yet (a first installation that failed before it
  was created), and the render goes on, held; a list that got no answer at all stops it;
- a deliberate rebuild of a child takes the ConfigMap with the release;
- every platform goes through the Job, a new one too;
- a pin of 0.6.0 or later with source installer needs `definitionHandover.enabled`; the render refuses it otherwise.

The Job writes its verdict, `result=relabelled definition=<name>` or `result=stopped reason=<first reason>`, in every outcome.
