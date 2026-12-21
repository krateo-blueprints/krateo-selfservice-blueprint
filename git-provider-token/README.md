# git-provider-token

A platform chart, installed **once on the parent**. It mints a one-hour GitHub App installation token with External Secrets Operator (ESO) and serves **only that token** to tenant namespaces. The App's private key never leaves this chart's namespace.

selfservice-krateo then copies the token into each tenant child as the Secret `git-provider-credentials` (key `token`) that the child's `github-provider-kog-config` reads; see "GitHub token for the child's github-provider-kog" in [docs/configuration.md](../docs/configuration.md).

## What it creates (in its release namespace)

| Object | Purpose |
|---|---|
| ExternalSecret `<tokenSecretName>-app-key` | Reads the App's private key from the Google Secret Manager `ClusterSecretStore` into a Secret in this namespace. |
| GithubAccessToken `<tokenSecretName>-generator` | The generator: App ID, installation ID, the key Secret, and the permissions `administration: write`, `metadata: read`. |
| ExternalSecret `<tokenSecretName>` | Mints the token every 50 minutes (GitHub tokens last 60) into Secret `<tokenSecretName>`, key `token`. |
| ServiceAccount, Role, RoleBinding `<tokenSecretName>-reader` | The Role grants `get` on the one Secret `<tokenSecretName>` (by `resourceNames`) and nothing else. It cannot read the private key Secret. |
| ClusterSecretStore `<tokenStoreName>` | Kubernetes provider reading this namespace as that ServiceAccount. `conditions` allow only namespaces labelled `krateo.io/tenant=true`. |

Why not a ClusterGenerator: ESO reads a generator's private key Secret from the namespace of the ExternalSecret that references it, and a ClusterGenerator has no namespace restriction. Serving tenants that way would mean copying the long-lived key into every tenant namespace.

## The owner's steps

1. Create a GitHub App. Repository permissions: **Administration: Read and write** (Metadata: Read is implicit). Install it on the one organization used for tenant repositories and note the **App ID** and the **installation ID** (the number in the installation URL).
2. Generate a private key (PEM) for the App and store it in Google Secret Manager as a secret, say `<gsm-key>`. Do not put it anywhere else.
3. On the parent, have a `ClusterSecretStore` for Google Secret Manager that this chart's namespace may use (its name is `privateKeyStore.name`).
4. Install this chart with the values below, in a namespace tenants cannot read.
5. Set the two platform keys in `krateo-system/selfservice-platform` (see below).

## Values (all required, no defaults)

| Value | Meaning |
|---|---|
| `privateKeyStore.name` | The Secret Manager `ClusterSecretStore`. |
| `privateKeyStore.remoteKey` | The Secret Manager secret holding the PEM key (`<gsm-key>`). |
| `github.appID` | The App ID, as a **string** (`"<app-id>"`). |
| `github.installID` | The installation ID, as a **string** (`"<installation-id>"`). |
| `tokenSecretName` | Name of the token Secret (also the prefix of the other objects). |
| `tokenStoreName` | Name of the ClusterSecretStore tenants read through. |

Optional: `permissions` (accepted: `administration: write`, `metadata: read` (both the default), `repository_custom_properties: write`, and `organization_custom_properties: admin` only with `tenantStore.enabled: false`), `tenantStore.enabled` (default `true`; `false` renders no store, Role or RoleBinding, for a parent-only token that is never served to tenants), `tokenRefreshInterval` (default `50m`, keep it under an hour), `privateKeyRefreshInterval` (default `1h`). The render fails, naming the value, when a required one is missing. No value is secret material.

## Several tokens in one release: `tokens`

Instead of the top-level `tokenSecretName`, `tokenStoreName`, `permissions` and `tenantStore`, set `tokens`: a list, one token per entry. Setting both forms is refused. `privateKeyStore`, `github` and the refresh intervals are shared by all entries; each entry reads the App's key into a Secret of its own (`<secretName>-app-key`) and has its own generator, token Secret and, when it has a tenant store, its own ServiceAccount, Role, RoleBinding and ClusterSecretStore.

```yaml
tokens:
  - name: tenant                    # served to tenants, default permissions
    secretName: git-token
    storeName: git-token-store
  - name: definitions               # parent-only: no store, no Role, no door
    secretName: git-definitions-token
    permissions: {administration: write, metadata: read, organization_custom_properties: admin}
    tenantStore: {enabled: false}
```

| Entry key | Meaning |
|---|---|
| `name` | Required, unique; labels the entry's objects (`app.kubernetes.io/component`). |
| `secretName` | Required, unique; the token Secret (key `token`) and the prefix of the entry's other objects. |
| `storeName` | The ClusterSecretStore tenants read through. Required unless `tenantStore.enabled` is `false`; unique. |
| `permissions` | The same closed set as the top-level `permissions`; default `administration: write`, `metadata: read`. |
| `tenantStore.enabled` | Default `true`. An `organization_custom_properties` permission is accepted only with `false`. |

Refused: a duplicate `name`, `secretName` or `storeName`; a `secretName` equal to another entry's `<secretName>-app-key`; an organization permission with a tenant store; both forms at once; a top-level `permissions` or `tenantStore` that is not at its default (set them per entry). With `tokens` unset or empty the chart renders exactly what it always did.

## Platform keys for selfservice-krateo

In the ConfigMap `krateo-system/selfservice-platform`, set together:

- `git-provider-token-store: <tokenStoreName>`
- `git-provider-token-secret: <tokenSecretName>`

Unset, selfservice-krateo renders nothing for this and a tenant supplies the Secret inside its child.

## Notes

- The token is readable by the child's admin inside their own cluster (it is their cluster) and expires within the hour; the App's key is what to protect, and it is not delivered.
- `krateo.io/tenant=true` is the label tenant namespaces already carry; ESO re-checks the label on every reconcile.
- Rotating the private key: add a new version in Secret Manager; the key ExternalSecret re-reads it within `privateKeyRefreshInterval`.
