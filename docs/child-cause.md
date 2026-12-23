---
type: Decision
title: Child cause (why a tenant's platform has not come up, carried into the tenant's status)
description: How a SelfserviceKrateo says WHY its child platform has not come up (the child installer CompositionDefinition's Ready condition, for example a name that does not resolve), through one small reporter pod in the child and a ConfigMap vcluster copies to the host; what is masked and capped on the host; the hint; the expected parts that make childPlatform say "installing"; cost and limits.
tags: [status, readiness, health, vcluster, installer, troubleshooting]
timestamp: 2026-12-22T00:00:00Z
---

# Child cause

## The problem

A tenant's platform is installed by the child's own core-provider from the CompositionDefinition `krateo-system/installer`. When that
cannot read its chart (the usual case: the child's name server does not answer, so `ghcr.io` does not resolve) the reason stands in one
place only: that CompositionDefinition's `Ready` condition, inside the child. The host holds no credential for the child and reads nothing
inside it ([child-composition-status](./child-composition-status.md)), so the tenant's status said only
`child portal not ready: frontend has no pod yet, authn has no pod yet, snowplow has no pod yet`, and `status.childPlatform` said
`total 5, ready 5, notReady 0`, because it counted only the pods that exist.

## What carries the cause

Same mechanism as the child access token ([child-access](./child-access.md)): an object the child marks with vcluster's
`vcluster.loft.sh/force-sync: "true"` is copied by the syncer, which runs in the tenant's host namespace, to that namespace.

1. **Inside the child**, one Deployment `installer-cause` in `krateo-system` (chart/templates/_installer-cause.tpl, applied with the init
   manifests, always) reads, every 30 seconds, the `Ready` condition of the CompositionDefinition `installer` and, once that is Ready, of the
   child's `Installer` composition. It writes the result into the ConfigMap `installer-cause`: `state` (`ok`, `notReady` or `unknown`),
   `source`, `reason`, `message`, `observedAt`. It writes **only when the text changed**, plus one heartbeat rewrite every 2 minutes (the only
   exception: it keeps `observedAt` fresh, so the host can tell a stuck reporter from a stable cause). When an API call fails for any other
   reason it writes nothing: no news is not a change.
2. **On the host**, the selfservice-status RESTAction has a stage `childCause`: a list of ConfigMaps in the composition's own namespace
   (namespaced, no Secret, no new right), then the one the syncer annotated `object-name=installer-cause` in the platform namespace.
3. **The `health` entry** appends it to the message when a part of the platform is not Ready: `. Cause: <source> is <reason>: <message>`.

The reporter's rights, inside the child, in `krateo-system` only: `get` and `list` on `compositiondefinitions.core.krateo.io` and
`installers.composition.krateo.io`, `get`, `patch` and `update` on the ConfigMap `installer-cause` by name. It reads no Secret.

## What the host does with the text (the host side is the one that counts)

The child's administrator can write that ConfigMap too, so the text is untrusted and is made safe in the RESTAction filter before it can reach
any status. Only ever shown, never used to decide readiness (a forged `ok` cannot make a not-ready child Ready: the pods decide).
- control characters and line breaks become spaces, runs of white space one space: plain text, one line;
- the rejected value is left out: from "Invalid value:", "Unsupported value:", "Duplicate value:", "cannot unmarshal", "patch:", a conflict followed by an object, or "unable to decode" on, and from the first `{` or a run of more than 40 base64 characters on, the text is replaced by "(rejected value not shown)"; the field name and the reason before it stay. Reason and source go through the same text. The child's reporter does it first (so the value never leaves the child) and the host does it again (the ConfigMap is untrusted); the platform status page applies it to the Ready messages it lists. One text, `hack/cause-redact.jq`, kept identical in the three places by `hack/check-cause-redact.sh`;
- masked: `user:password@` in an address (`://***@`), `?token=`, `&access_token=`, `api_key`, `secret`, `password`, `sig` and the like in a URL or
  as `key=value`, `Bearer` and `Basic` values, JWTs, GitHub-style tokens, AWS access key ids, hex runs of 32 or more and opaque runs of 40
  or more characters;
- cut at 500 characters (80 for reason and source), and the whole health message at 1000;
- `observedAt` must be an RFC 3339 UTC time, or it is dropped and the cause is shown as last known.

**A cause older than 5 minutes** (the reporter stopped, the child is gone) is shown as `Last known cause (read <time>, not refreshed since): ...`.

## The hint

When the message matches `lookup ... server misbehaving`, `no such host` or `i/o timeout`, one sentence is appended after the message, never in place
of it: `Hint: check tenant-isolation nodeResolverCIDRs and outgoing port 443.`

## childPlatform says "installing"

The Vcluster carries the annotation `selfservice.krateo.io/expected-parts`: `frontend,authn,snowplow` while `features.portal` is on, `-` (none)
when it is off, so a tenant without a portal does not expect a frontend; the list follows the features, not three fixed names. A Vcluster
without the annotation (rendered before it existed), or with an empty one, expects the three; only `-` means none; names are trimmed, and an annotation of only blanks counts as empty. A child without a portal stays Ready, so a child's own administrator cannot hold back their platform; a FRESH not-ready report of the installer is shown in `status.health.message` (the status carries no `ready` key then, and the Ready condition of the composition is not touched by it: the expression never projects `ready: true`, which core-provider would take as proof when its own check has no evidence). Platform parts are matched only among the pods of the platform namespace of the child (`vcluster.loft.sh/namespace` = `krateo-system`): a tenant's own app named `frontend` in another namespace neither stands in for a missing platform part nor holds a healthy platform back, and a pod without that label counts as missing. `status.childPlatform` counts every expected part that has no pod as one
more pod, not ready, with reason `NoPod`, and `status.childPlatform.installing` is `true` while any is missing. `status.health` names what is
missing, and when it has no cause to show it says since when: `(child created <time>; no cause reported)`, which is also what a tenant sees when
the reporter cannot run (quota, image): nothing is worse than before.

## Cost and upgrade

The reporter requests **5m CPU and 24Mi** memory (limit 100m / 64Mi), is a platform part (namespace `krateo-system`, label
`krateo.io/tier: platform`), runs as non-root with a read-only root file system and no capability. It uses the tools image the child already
pulls. Adding it changes the child's init manifests, so each existing child's Vcluster spec changes once: **one control-plane restart on the next
reconcile** after the upgrade, and nothing else.

## Limits

- The live test (selfservice-status/hack/kind-live.sh, on kind with a real vcluster) uses a stand-in CompositionDefinition whose condition carries a
  wrong-resolver message; a real wrong resolver is not reproduced there. The reporter, the force-sync, the host stage, the masking and the
  disappearance after the correction are the real ones.
- The cause is what the child's own components say: a failure before the child's core-provider runs (the control plane not up) has no cause here, and
  health then says "no pod yet, child created <time>".
