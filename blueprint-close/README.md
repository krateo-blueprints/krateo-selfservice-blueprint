# blueprint-close

Refuses to create a NEW application of a blueprint that is no longer offered. Existing applications keep running: an update, a status write and a delete always pass.

It is one native `ValidatingAdmissionPolicy` and its binding. There is no webhook and no service that can be away, so nothing depends on a program being up.
Off by default: with `enabled: false` nothing is rendered.

## What it does

- It matches exactly `CREATE` of every resource of the group `composition.krateo.io`. Updates, status writes, deletes and every other group never reach it.
- A create is refused with `This blueprint isn't offered any more. Existing applications keep running. [rule 72]` (HTTP 403, reason `Forbidden`). A dry run is
  refused with the same sentence, so a form that checks a request with a dry run sees the refusal before it is sent.
- Cluster-admin is refused too: nobody creates an application of a closed blueprint. Offer the blueprint again first.
- `failurePolicy` is `Fail`. The policy runs inside the API server; what is left is an error in an expression, and the expressions read every parameter
  guarded (`has` and `in`), so no ConfigMap content (no data, `binaryData` only, missing keys, empty values, a 1 MiB value, a ConfigMap being deleted) can raise one.

## Which blueprints are closed

| `mode` | Where | A blueprint is closed when |
|---|---|---|
| `records` (the platform) | the blueprint records of `blueprint-rollout`, in `recordNamespace` | the record's name starts with `recordPrefix`, its `install.state` is `removed` and its `chart.resource` is the plural of the object being created |
| `closed` (a cluster that follows a platform) | the ConfigMaps of `closedNamespace` | a ConfigMap lists the plural with the value `closed` (`data: {<plural>: closed}`) |

Only ConfigMaps of that one namespace are read, and a namespace with no ConfigMap closes nothing (`parameterNotFoundAction: Allow`). In `records` mode a
ConfigMap that is not named like a record closes nothing, whatever its keys.

## Who is never refused

So that the platform keeps working, these accounts are never refused, by exact name or by an anchored pattern:

- `coreProviderUser`, the account core-provider runs as. **Required when enabled, no default**: it depends on the release name of the installation.
  Read it with `kubectl -n <controllerNamespace> get deploy <core-provider> -o jsonpath='{.spec.template.spec.serviceAccountName}'` and write
  `system:serviceaccount:<namespace>:<name>`. `hack/blueprint-close-check.sh -d <deployment>` compares it with what the Deployment really uses.
- The composition controllers (`system:serviceaccount:<controllerNamespace>:<resource>-v<major>-<minor>-<patch>[-<suffix>]` and `...:cdc-pool-<name>`),
  in `controllerNamespace` only.
- `exemptUsers`: exact user names, no wildcard.

**An application that contains another blueprint keeps working, on purpose.** The application's own creation is the one that is checked.

## Install order (platform)

1. `blueprint-rollout` with its record guard.
2. `blueprint-close` with `mode: records`. It refuses to render when the record guard is not in the cluster or carries no install rules
   (the annotation `blueprints.krateo.io/install-rules`).
3. `blueprint-rollout` with `blueprintClose.enabled: true`. It refuses to render when the `krateo-blueprint-close` binding is not in the cluster. Then it
   renders rule 73 (a removed blueprint takes no new approval: `A removed blueprint can't get a new version. Offer it again first. [rule 73]`) and writes
   `activeRules` (72 and 73) and `installRules` into its settings.

The two checks read the cluster when the chart is installed or upgraded; `helm template` and `--dry-run=client` skip them.

## Way back

Switch it off with `enforce: false`: the policy and its binding stay and refuse nothing (`validationActions: [Audit]`), and `enforce: true` refuses again at once.
Don't uninstall and don't set `enabled: false` while blueprints are closed. If it was removed, restart the API server after installing it again, then run
`hack/blueprint-close-check.sh -p`.

To remove it: first set `blueprintClose.enabled` to false on `blueprint-rollout`, then change this chart. Records keep their `install.*` data.

## Is it in force?

`hack/blueprint-close-check.sh [-n controller-namespace] [-d core-provider-deployment] [-r record-namespace] [-p manifest]` reads the cluster (`kubectl get` only).
With `-p`, the manifest of an application of a blueprint that is removed, it also sends ONE server-side dry-run creation (nothing is stored) and proves that it is
refused with rule 72's sentence: "exists but does not refuse" is exit 1.
Exit 0: in force. Exit 1: something is missing or differs (printed). Exit 2: the cluster could not be read.

## Values

| Value | Default | |
|---|---|---|
| `enabled` | `false` | nothing is rendered until it is true |
| `enforce` | `true` | `false` keeps the policy and the binding and refuses nothing (Audit); the way to switch it off |
| `mode` | `records` | `records` or `closed` |
| `recordNamespace`, `recordPrefix` | `krateo-blueprint-records`, `blueprint-record-` | mode `records` |
| `closedNamespace`, `createClosedNamespace` | `krateo-blueprint-closed`, `true` | mode `closed`; the namespace is kept on uninstall |
| `coreProviderUser` | none, required | exact account |
| `controllerNamespace` | `krateo-system` | where the composition controllers run |
| `exemptUsers` | `[]` | exact names |
