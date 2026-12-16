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

## The first upgrade to this version: a window on the old name

The first upgrade of an existing tenant to this version moves the key out of the vcluster config (it is now synced from the host Secret as
`krateo-system/llm-client-credential`) and restarts that child's control plane once. Vcluster then deletes the old Secret (it left the init
manifests) and creates the synced one in two steps. Between the control plane's restart and the child installer's own update, the agents still
reference the OLD name, which no longer exists:

- Running pods are not affected (same pod, no container restart, a mounted key file stays readable; asserted in CI).
- A pod that starts or restarts in that window waits (`CreateContainerConfigError`) until its spec moves to the new name, or the old name exists
  again; it then starts by itself.
- Measured in the kind run (`hack/kind-llm-key-upgrade.sh`, no child installer there): the syncer deleted the old Secret and created the new one
  2.3 to 3.5 s apart (bounded at 10 s in CI); a pod created in that window stayed in `CreateContainerConfigError` until the script moved its spec
  to the new name (ready 0.8 to 1.0 s after) or recreated the old Secret (ready 13 to 15 s after). The length of the real window, until the child
  installer and kagent update the agents, has NOT been measured on a real child yet.

## Where the old key stays

Helm release Secrets keep the rendered old values until three newer revisions of each release exist (the composition controller's
`HELM_MAX_HISTORY`, default 3; both the tenant's selfservice release and its vcluster release), and etcd snapshots keep it until their
retention ends. Rotation closes the exposure only in the gateway, not in these copies.

## Requirement: tenants cannot edit their namespace

The annotation is trusted because a tenant cannot patch or update its own host namespace. That is a property of the platform's RBAC, not of
this chart: the tenant Role (`tenant-onboarding` `role.rules`) must never grant `update` or `patch` on `namespaces`, directly or through a
group the tenant belongs to. Verify with `kubectl auth can-i patch namespace/<tenant-namespace> --as <tenant-user> --as-group tenants`
(expect `no`) after any RBAC change.

## Before `done`: every consumer must be on the new key

An environment variable is read when a container starts, so a consumer that reads the key that way keeps the OLD key after `switch` until its pod
is restarted; `done` then breaks it. A volume-mounted file follows by itself within seconds. Do not set `done` until no pod in the child that uses
`krateo-system/llm-client-credential` started before the switch. Note the time the host Secret took the new key (the `switch` render), then, with the
child's kubeconfig:

    SWITCH=<RFC 3339 time of the switch render>
    kubectl get pods -A -o json | jq -r --arg t "$SWITCH" '
      .items[] | select([.spec.containers[].env[]?.valueFrom.secretKeyRef.name, (.spec.volumes[]?.secret.secretName)] | index("llm-client-credential"))
      | select(any(.status.containerStatuses[]?; .state.running.startedAt < $t)) | .metadata.namespace + "/" + .metadata.name'

An empty answer means every such container started after the switch. Anything listed has not restarted on the new key: restart it (or wait for
its controller to roll it) and check again. Only then set `done`.

## Recovery: one procedure for every stuck state

If a rotation cannot continue, the render fails and says so; the failure is always one of: the next-key Secret is missing (deleted in `overlap` or
`switch`, or `done` was applied only partly: the generator and the next-key Secret are gone but the old hash is still there), or the next-key
Secret changed (External Secrets generated another value after a deletion). Both hash Secrets exist and the rotation cannot go on. The rule is the
same in every case:

1. The hash Secret that matches the key in the host Secret `<cluster>-llm-client` stays. The failure message names it, and the one to delete
   (names only; nobody needs to read or hash a Secret).
2. Delete the other hash Secret in the broker namespace.
3. Set the annotation `krateo.io/llm-key-rotation` on the tenant namespace to `done`.

The next render then finds one hash that matches the host key: the rotation is idle. The key the child holds is accepted all along, whether it was
the old or the new one. If the recovery ran during `overlap` the rotation is cancelled (set `overlap` again to start over); during `switch` or a
partly applied `done` the new key is kept. With the annotation still at `switch` or `overlap` after the recovery, the render refuses and says to
set `done`. If the host Secret matches NEITHER hash the message says so and offers no recovery: the child's key is then not accepted through
either hash and needs a decision by a person.

## External Secrets behaviour that the render relies on (measured on v2.14.0)

With `refreshInterval: "0"` the generated next key is made once and stays unchanged for the whole overlap, including across an External Secrets
controller restart. If someone deletes the next-key Secret, External Secrets makes ANOTHER value; the render then refuses (the new value matches
neither hash) and the gateway keeps accepting both existing keys. Use the recovery above.
