# git-provider-token

A platform chart, installed **once on the parent**. It mints a one-hour GitHub App installation token with External Secrets Operator (ESO) and serves **only that token** to tenant namespaces. The App's private key never leaves this chart's namespace.

selfservice-krateo then copies the token into each tenant child as the Secret `git-provider-credentials` (key `token`) that the child's `github-provider-kog-config` reads; see "GitHub token for the child's github-provider-kog" in [docs/configuration.md](../docs/configuration.md).

## What it creates (in its release namespace)

| Object | Purpose |
|---|---|
| ExternalSecret `<tokenSecretName>-app-key` | Reads the App's private key from the Google Secret Manager `ClusterSecretStore` into a Secret in this namespace. |
| GithubAccessToken `<tokenSecretName>-generator` | The generator: App ID, installation ID, the key Secret, and the permissions: `administration: write`, `metadata: read` while the tenant store is on; with `tenantStore.enabled: false` exactly the ones you name (see Values). |
| ExternalSecret `<tokenSecretName>` | Mints the token every 50 minutes (GitHub tokens last 60) into Secret `<tokenSecretName>`, key `token`. |
| ServiceAccount, Role, RoleBinding `<tokenSecretName>-reader` | The Role grants `get` on the one Secret `<tokenSecretName>` (by `resourceNames`) and nothing else. It cannot read the private key Secret. |
| Role, RoleBinding `<tokenSecretName>-reader-token` | Grants External Secrets a token for the store's own account: `create` on `serviceaccounts/token` for `<tokenSecretName>-reader` alone, bound to External Secrets' controller (`externalSecretsController`). |
| ClusterSecretStore `<tokenStoreName>` | Kubernetes provider reading this namespace as that ServiceAccount. `conditions` allow only namespaces labelled `krateo.io/tenant=true`. |

Why not a ClusterGenerator: ESO reads a generator's private key Secret from the namespace of the ExternalSecret that references it, and a ClusterGenerator has no namespace restriction. Serving tenants that way would mean copying the long-lived key into every tenant namespace.

Git clients that can require this annotation (git-provider: `credentials.requireServerHost`, off by default) then refuse a Secret without it, or one that names another host. Turn the requirement on from the start on a new platform. On a platform that already runs, turn it on only once the number of its Secrets without the annotation is 0; git-provider's `CredentialServerNamed` condition reports them.

## The owner's steps

1. Create a GitHub App. Repository permissions: **Administration: Read and write** (Metadata: Read is implicit). Install it on the one organization used for tenant repositories and note the **App ID** and the **installation ID** (the number in the installation URL).
2. Generate a private key (PEM) for the App and store it in Google Secret Manager as a secret, say `<gsm-key>`. Do not put it anywhere else.
3. On the parent, have a `ClusterSecretStore` for Google Secret Manager that this chart's namespace may use (its name is `privateKeyStore.name`).
4. Install this chart with the values below, in a namespace tenants cannot read.
5. Set the two platform keys in `krateo-system/selfservice-platform` (see below).

## The server the token is for

The Secret `<tokenSecretName>` carries the annotation `git.krateo.io/server-host`, set from the value `serverHost` (default `github.com`): the exact host of the Git server the token is for, several separated by commas with no spaces, a port only when it is not the default, no wildcard, lower case. The schema refuses any other shape. The same host must be the platform key `git-provider-server-host` of `krateo-system/selfservice-platform` (absent means `github.com`), which annotates every platform's copy; when that ConfigMap exists and the key differs from `serverHost`, the render stops with a fixed text, so the two cannot differ unnoticed. Whoever creates `git-provider-credentials` by hand inside their platform adds the same annotation themselves.

## More tokens, each with its own rights

`additionalTokens` (a list, empty by default) writes more installation tokens beside the first, none of them widening it. Each entry `{secretName, permissions, username, repositories}` is its own `GithubAccessToken` generator `<secretName>-generator`, its own ExternalSecret and its own Secret `<secretName>` in this namespace, with the same `git.krateo.io/server-host` annotation and the same refresh (`tokenRefreshInterval`). `permissions` is written out in full with no default, at least one, from `administration` (read, write), `metadata` (read), `contents` (read, write), `workflows` (write) and `pull_requests` (read, write); `username` is optional (without it the Secret holds only the key `token`). A `secretName` equal to `tokenSecretName`, to the private key Secret's name, or used twice is refused. None of these Secrets is served to tenants: the reader Role names `<tokenSecretName>` alone. Every Secret the chart has written (the key, the first token, each additional one) is labelled `git.krateo.io/credential`, and `selfservice-krateo` refuses a Secret with that label as `childKrateo.agents.registryPull`. An entry's `repositories` (names, without the organization) limits its token to them; empty means every repository the App is installed on. A repository that does not exist yet cannot be named. Give each entry a `secretName` that nothing else in the namespace uses: a Secret of that name that already exists is taken over by the ExternalSecret (its data is replaced) and is removed together with the entry.

Two examples:

```yaml
additionalTokens:
  # the Secret git-provider-credentials is made from: pushes to repositories, workflow files, git over https
  - secretName: git-provider
    username: x-access-token
    permissions: {contents: write, workflows: write, metadata: read}
  # the token github-provider-kog's configuration github-blueprints-config reads: creates repositories and pull requests
  - secretName: github-blueprints
    permissions: {administration: write, pull_requests: write, metadata: read}
```

## Values (required, no defaults)

| Value | Meaning |
|---|---|
| `privateKeyStore.name` | The Secret Manager `ClusterSecretStore`. |
| `privateKeyStore.remoteKey` | The Secret Manager secret holding the PEM key (`<gsm-key>`). |
| `github.appID` | The App ID, as a **string** (`"<app-id>"`). |
| `github.installID` | The installation ID, as a **string** (`"<installation-id>"`). |
| `tokenSecretName` | Name of the token Secret (also the prefix of the other objects). |
| `tokenStoreName` | Name of the ClusterSecretStore tenants read through. Required only with `tenantStore.enabled: true`; with `false` no store is rendered and the value is not needed. |

Optional:
- `externalSecretsController.name`, `.namespace` (default `external-secrets` in `krateo-system`, where the platform installer puts External Secrets): the ServiceAccount its controller runs as. Installed another way it is usually `external-secrets` in the namespace `external-secrets`. It works with either setting of External Secrets' chart value `rbac.serviceAccountTokenCreate`; with `false`, a wrong account here keeps the store from being Ready.
- `tenantStore.enabled` (default `true`; `false` renders no store, Role or RoleBinding, for a parent-only token that is never served to tenants).
- `permissions` (accepted: `administration: write`, `metadata: read`, `repository_custom_properties: write`; and only with `tenantStore.enabled: false`: `organization_custom_properties: admin`, `contents: write`, `pull_requests: write`, `workflows: write`).
  - **`tenantStore.enabled: true`:** the defaults `administration: write` and `metadata: read` apply, and what you set is laid over them.
  - **`tenantStore.enabled: false`: there is no default at all.** Every permission the token holds must be named, and the render is refused,
    naming `permissions`, when none is. For the parent-only token that defines the organization's custom properties:
    `permissions: {metadata: read, organization_custom_properties: admin}`. **Do not write `administration: null` to drop the
    default.** As a Composition the values pass through a custom resource whose schema types the field as a string, the API server
    drops the null, and a default would come back; that is why there is no default to drop.
- `tokenUsername` (default empty): a user name written next to the first token, key `username` (for example `x-access-token`).
- `repositories` (default empty): the repositories the first token is limited to, by name. Empty means every repository the App is installed on.
- `additionalTokens` (default empty), see "More tokens, each with its own rights" above.
- `serverHost` (default `github.com`): the Git server(s) the token is for, see "The server the token is for" above.
- `tokenRefreshInterval` (default `50m`, keep it under an hour), `privateKeyRefreshInterval` (default `1h`).

The render fails, naming the value, when a required one is missing. No value is secret material.

## Platform keys for selfservice-krateo

In the ConfigMap `krateo-system/selfservice-platform`, set together:

- `git-provider-token-store: <tokenStoreName>`
- `git-provider-token-secret: <tokenSecretName>`

Unset, selfservice-krateo renders nothing for this and a tenant supplies the Secret inside its child.

## Notes

- The token is readable by the child's admin inside their own cluster (it is their cluster) and expires within the hour; the App's key is what to protect, and it is not delivered.
- `krateo.io/tenant=true` is the label tenant namespaces already carry; ESO re-checks the label on every reconcile.
- Rotating the private key: add a new version in Secret Manager; the key ExternalSecret re-reads it within `privateKeyRefreshInterval`.
- Reading one field of a JSON entry: Some secret managers store each secret as a JSON object. Without a property the whole object is read, so a credential that is one field of such an object needs `privateKeyStore.remoteProperty` (a `remoteRef.property`). With External Secrets 2.14.0 and the `ovh` provider the property is a gjson path, so a `.` or other path character in a field name has a special meaning (hyphens are fine: `access-key-id`); a property that does not exist makes the sync fail; with no property the provider returns the whole object as JSON. Other providers differ: check yours. Unset, no `property` is rendered.
