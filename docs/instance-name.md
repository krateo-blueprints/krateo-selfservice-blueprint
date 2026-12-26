---
type: Decision
title: The platform name
description: A platform name (instanceName) that another customer already uses is refused at render, how that is decided, and what an upgrade adds.
tags: [instance-name, claim, child, render]
timestamp: 2026-12-24T00:00:00Z
---

# The platform name

`instanceName` names a platform. Two customers cannot use the same one: the render of the second stops with one sentence,
"instanceName is already used by another platform: choose another instanceName", which names nothing of the other customer.

## How it is decided

- On a platform the chart renders one small ConfigMap in the platform's broker namespace, `<instance>-instance-claim`. It carries the
  label `krateo.io/purpose: instance-claim` and no data. Whose it is lives only in Helm's own release marks
  (`meta.helm.sh/release-name`, `meta.helm.sh/release-namespace`).
- The name is the instance name as the chart uses it everywhere (`clusterName`: lower-cased, at most 40 characters). The values schema already
  refuses capitals and more than 40 characters, so the claim is compared in the one form that can exist.
- Before it renders anything, the chart reads that ConfigMap, and then the accepted-key Secrets and the two broker-namespace Alerts of the
  platform (they cover a customer whose release does not carry a claim yet). Only metadata is read, never data.
- If such an object carries release marks that name another release, the render stops. An object of the same release renders as before.
  An object with no release marks at all is not refused: it is adopted, exactly as before.
  `chart/tests/instance_claim_no_marks_test.yaml` pins that behaviour.
- A standalone install (no platform) renders no claim.

Order platforms with new names one after the other: wait until the first is Ready before ordering the next.

## Existing customers

An upgrade adds the claim and changes nothing else; the platform's own objects are not rewritten, so nothing restarts. Going back to the
release before removes the claim with the release. Deleting a customer removes its claim, and the name is free for the next one.

With `tenant-capacity` installed, the admission rule `krateo-instance-name-unique` refuses the same name at admission as well.
