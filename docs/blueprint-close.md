---
type: Decision
title: Blueprint close (a removed blueprint takes no new applications)
description: The blueprint-close chart refuses to create a new application of a blueprint that is no longer offered, with one native ValidatingAdmissionPolicy; existing applications keep running.
tags: [blueprint, admission, validatingadmissionpolicy, platform-chart]
timestamp: 2026-12-25T00:00:00Z
---

# Blueprint close

`blueprint-close` refuses `CREATE` of an object of the group `composition.krateo.io` when the blueprint of its kind is closed (rule 72). Updates, status writes and
deletes pass, so existing applications keep running. It is a native `ValidatingAdmissionPolicy` with `failurePolicy: Fail`: no service can be away, and
the expressions read every parameter guarded, so no ConfigMap content can raise an error. Off by default.

Closed means, on the platform, a blueprint record of `blueprint-rollout` whose `install.state` is `removed` (mode `records`); in a cluster that follows a platform, a
ConfigMap that lists the kind's plural as `closed` (mode `closed`). Core-provider, the composition controllers and `exemptUsers` are never refused, so an application that holds another
blueprint keeps working. `blueprint-rollout` with `blueprintClose.enabled` adds rule 73: a removed blueprint takes no new approval.

See `blueprint-close/README.md` for the install order, the values, the way back and `hack/blueprint-close-check.sh`.
