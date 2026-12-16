---
type: Runbook
title: Rotating a tenant's LLM client key
description: The per-tenant overlap, switch, done rotation of the LLM client key, driven by a host-namespace annotation; what each phase does, interrupts and leaves behind.
tags: [llm, key, rotation, gateway, external-secrets]
timestamp: 2026-12-16T00:00:00Z
---

# Rotating a tenant's LLM client key

The tenant's client key has two halves: the raw key in the host Secret `<cluster>-llm-client` (key `apiKey`, synced into the child as
`krateo-system/llm-client-credential`) and its hash in a Secret in the broker namespace, `<cluster>-llm-client-key` (slot a) or
`<cluster>-llm-client-key-b` (slot b), which the gateway's `llm-client-keys` policy selects by label. A rotation moves a tenant from one key to
another with no moment at which the key the child holds is refused: the gateway accepts both hashes for a while.

## Driving it

A platform admin sets one annotation on the tenant's HOST namespace, one phase at a time. Nothing else is needed and the key is never in a spec.

    kubectl annotate namespace <tenant-namespace> krateo.io/llm-key-rotation=overlap --overwrite
    kubectl annotate namespace <tenant-namespace> krateo.io/llm-key-rotation=switch  --overwrite
    kubectl annotate namespace <tenant-namespace> krateo.io/llm-key-rotation=done    --overwrite

Nothing watches the namespace: a changed annotation takes effect at the tenant composition's NEXT reconcile (which the composition controller
runs on its resync period, or when the composition changes). Set the next phase only after the previous one has been rendered, which is what
the checks below confirm.

| Phase | What the render does | How to confirm before moving on |
| --- | --- | --- |
| `overlap` | renders a Password generator and an ExternalSecret `<cluster>-llm-client-next` (refreshInterval 0: generated once), and, once that Secret exists, a second hash Secret with the SAME tenant, owner and plan metadata. The child still holds the old key. | both hash Secrets exist in the broker namespace. Probe the NEW key against the gateway from inside the cluster: it answers like the old one. (A first render only creates the generator; the hash follows on the next one.) |
| `switch` | the host Secret `<cluster>-llm-client` takes the new key; vcluster syncs the content into the child with no control-plane restart; the agents roll when kagent sees the key's hash change. Both hashes stay. | the child's `llm-client-credential` holds the new key and the agents run on it. |
| `done` | the old hash Secret is no longer rendered (deleted) and so are the generator and the next-key Secret. | the old key is refused (401), the new one works. |

A hash is never replaced in place (that leaves a window in which neither key works). Phases only move forward, one at a time: the render
reads the state from the objects it left (not from the annotation alone) and FAILS, naming both, when the request skips or reverses a
phase (for example `overlap` straight to `done`, or removing the annotation while a rotation is in progress), when the next-key Secret is
missing or changed, or when the hash Secrets do not match the host key. A lookup miss never creates a key. After `done` the tenant is idle on
the other slot, and a second rotation starts clean by setting `overlap` again (the annotation may stay at `done` until then).

## What it interrupts

`overlap` and `done` interrupt nothing on the tenant side. `switch` changes the content of the synced Secret: no control-plane restart, and
agents roll one at a time. See the measured numbers in the pull request that introduced this document.

## Where the old key stays

Helm release Secrets keep the rendered old values until three newer revisions of each release exist (the composition controller's
`HELM_MAX_HISTORY`, default 3; both the tenant's selfservice release and its vcluster release), and etcd snapshots keep it until their
retention ends. Rotation closes the exposure only in the gateway, not in these copies.

## Requirement: tenants cannot edit their namespace

The annotation is trusted because a tenant cannot patch or update its own host namespace. That is a property of the platform's RBAC, not of
this chart: the tenant Role (`tenant-onboarding` `role.rules`) must never grant `update` or `patch` on `namespaces`, directly or through a
group the tenant belongs to. Verify with `kubectl auth can-i patch namespace/<tenant-namespace> --as <tenant-user> --as-group tenants`
(expect `no`) after any RBAC change.

## External Secrets behaviour that the render relies on (measured on v2.14.0)

With `refreshInterval: "0"` the generated next key is made once and stays unchanged for the whole overlap, including across an External Secrets
controller restart. If someone deletes the next-key Secret, External Secrets makes ANOTHER value; the render then refuses (the new value matches
neither hash: "changed since the overlap began") and the gateway keeps accepting both existing keys. Recovery: remove the annotation only after
`done`; during an overlap, delete the second hash Secret and the next-key ExternalSecret's Secret together and start the overlap again.
