# git-connection

Connects one customer's own GitHub organization to their platform. One release per customer, installed by a platform administrator on the
main platform. The customer proves that the organization is theirs; from then on a short-lived installation token is made for them, and
only their namespace can read it. `selfservice-krateo` delivers it into the customer's platform as the Secret `git-provider-credentials`
(key `token`); see "The credential follows the customer's connection" in [docs/configuration.md](../docs/configuration.md).

## Set up the platform (once)

1. **A GitHub App for customer connections.** Permissions: repository **Administration: Read and write** (Metadata: Read comes with it),
   organization **Custom properties: Admin**. Generate a private key and store it as a Secret in `krateo-system`, key `privateKey`.
2. **The ConfigMap `git-connection-platform`** in `krateo-system`:

   | Key | Meaning |
   |---|---|
   | `appID` | the App's ID, as a string |
   | `keySecretName` | the Secret with the private key |
   | `serverHost` | optional, default `github.com`: the host the token is for, one bare host name such as `git.example.org`. A scheme, port, path, list or wildcard is refused |
   | `url` | optional: the API address of a GitHub Enterprise Server |
   | `externalSecretsControllerName`, `externalSecretsControllerNamespace` | optional, default `external-secrets` and `krateo-system`, where the platform installer puts External Secrets: the ServiceAccount its controller runs as. Each connection's store has an account of its own, and a Role `git-connection-<customer namespace>-token` lets that controller ask for a token of this account and no other |

3. **External Secrets Operator, and `github-provider-kog` with the kinds `CustomProperty` and `OrgInfo`**, on the main platform. The chart
   reads both kinds and never writes to the organization through them.
4. **The read right for the disconnect check** in the platform profile. Set it together with a version step: it restarts the control plane of
   each customer platform with read access once.

   ```yaml
   childAccess:
     enabled: true
     readResources:
       - group: github.krateo.io
         resource: repositories
   ```

5. **The rules for connections**: `gitConnections.enabled: true` in the `tenant-admission` chart, before the first connection is made. A
   connection is then not deleted by hand, and a `serverHost` that is not a bare host name is refused when the ConfigMap of step 2 is
   written. Without the rules the connection itself refuses such a value.
6. **The definition** of this chart, so that a connection is an object of kind `GitConnection`:

   ```yaml
   apiVersion: core.krateo.io/v1alpha1
   kind: CompositionDefinition
   metadata:
     name: git-connection
     namespace: krateo-system
   spec:
     chart:
       url: oci://ghcr.io/krateo-blueprints/charts/git-connection
       version: "<version>"
   ```

## Connect a customer

1. The customer installs the App on their organization and tells you the organization's name and the installation ID (the number at the
   end of the installation's address).
2. Choose a one-time name, `krateo-connect-` followed by 8 to 40 random lower-case letters and digits, and create the connection with it.
   Leave `confirmed` at `false`.

   ```yaml
   apiVersion: composition.krateo.io/<served version>
   kind: GitConnection
   metadata:
     name: example
     namespace: krateo-system
   spec:
     customerNamespace: tenant-example
     github:
       organization: example-org
       installationID: "12345678"
       challenge: krateo-connect-4f7k2m9x
   ```

3. The organization's owner creates a custom property for repositories with exactly that name, type **Text**, and nothing else set.
4. The state says "Proven. Waiting for the administrator's confirmation." Check the request with the customer's named contact, then set
   `confirmed: true`.

The customer keeps the one-time property: every pass reads it again.

## The state

`kubectl -n krateo-system get configmap git-connection-<customer namespace> -o yaml`, keys `state` and `reason`:

| State | Meaning |
|---|---|
| `Waiting` | something is still missing; the reason names it |
| `Connected` | proven, confirmed, and the token is there |
| `Refused` | the values are not proven, or belong to another connection; a recorded connection stays as it is |
| `Unverified` | the organization could not be read now; what is connected keeps working |
| `Lost` | the token can't be renewed: the App was removed or suspended, or GitHub did not answer; everything is kept |
| `Disconnecting` | the disconnect was asked for; the reason says what it waits for |

`Unverified` and `Lost` end by themselves once the organization answers again.

## Change a connection

- Another name or installation of the **same** organization: enter the new values with a new one-time name. The recorded values stay in
  use until the new ones are proven.
- `customerNamespace` can't be changed once the connection is confirmed.

## Disconnect a customer

Set `disconnect: true`. A check then looks every minute for repository objects that still use the connection, in the customer's namespace and inside
their platforms, and removes the connection once there are none. For each repository, choose:

- **Keep it on GitHub:** set the annotation `krateo.io/deletion-policy: orphan` on its object.
- **Give it up:** delete the object. The repository on GitHub is deleted too.

The reason in the state names up to five of the objects. Set `disconnect` back to `false` to stop. Don't create repositories while a customer is being
disconnected: an object made after the check's last look is not noticed.

The customer counts as disconnected once the Secret `git-provider-credentials` inside their platform is gone, usually a minute or two
after the connection. They don't get the platform's own Git login afterwards, unless both lists in the platform settings name them.

The ConfigMap `git-connection-record-<customer namespace>-<id>` stays after a disconnect. Don't delete it: the platform knows from it that there was a
connection.

## Values

| Value | Default | Meaning |
|---|---|---|
| `customerNamespace` | `""` | the customer's namespace on the main platform |
| `confirmed` | `false` | the administrator's confirmation; without the proof it has no effect |
| `disconnect` | `false` | asks for the removal |
| `disconnectCheck.kinds` | `[repositories.github.krateo.io]` | the kinds the check looks for, as `<plural>.<group>`; the same ones belong in `childAccess.readResources` |
| `disconnectCheck.schedule` | `* * * * *` | how often it looks |
| `disconnectCheck.image` | `docker.io/alpine/k8s`, by digest | an image with `kubectl`, `jq` and a shell |
| `github.organization` | `""` | the organization's name |
| `github.installationID` | `""` | the App's installation ID, as a string |
| `github.challenge` | `""` | the one-time name |
| `github.tagPrefix` | `""` | written to the connection's ConfigMap as `tagPrefix` |
| `tokenRefreshInterval` | `50m` | how often the token is renewed; it lives for 60 minutes |

## Tests

- `helm unittest git-connection`: the states, and the names of the check's objects.
- `git-connection/tests/disconnect/run.sh`: the disconnect on two kind clusters, with planted faults. Needs docker, kind, kubectl and helm.
