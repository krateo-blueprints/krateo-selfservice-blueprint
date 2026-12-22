### Added
- **A tenant can have readers of its own portal.** The platform key `parent-sso-readers` (`<owner>.<instance>=<username>:<keycloak-user-id>`, comma-separated; the id is required) names accounts
  that may sign in at ONE tenant's own portal and only read there; the tenant cannot give itself one, as there is no composition value. For a listed tenant the chart renders
  a Keycloak group `child:<owner>.<instance>:reader` with one membership per account, admits the group in the child's OIDCConfig, grants it
  the read of the portal shell and of exactly the dashboard, marketplace, blueprints, observability, incidents and alerts pages (not compositions, not readable, and not audit, for which the role has no right: a page that could only be empty for a reader is not offered), and binds it
  to a ClusterRole of the chart's own inside the child: get, list and watch on a fixed list of resources, no `*`, no Secret, no pods or other workload objects (so the observability Components tab is empty for a reader), no exec or logs, no writing verb, no
  `view`, `edit` or `admin`, and not the compositions themselves. `hack/check-reader-role.py` fails CI on a Secret, a workload object, a `*` or any other verb.
  An account only in the reader group is refused by the platform's own portal (`GroupNotAllowed`), as intended. The account is created in the realm, not here
  (docs/child-portal-readers.md).
- **Before you upgrade.** Nothing to set: without the key, or with no entry for a tenant, the render is byte-for-byte what it was (pinned by tests). Needs
  parent SSO and a child installer from 0.3.937 (the render refuses an older pin when a reader is listed). **Setting an entry for a tenant restarts that tenant's control
  plane once, for about a minute** (its Installer values and its `parent-sso` release change; etcd and data are untouched); do it for one tenant first and
  check that it comes back before listing more.
- **Readers and agents do not go together yet.** A tenant that has readers listed AND the child's agents on is refused at render, with a message
  naming the missing gateway value: the child's agent gateway admits "any request with a token it validated" to its agents, MCP servers and sessions, and
  a reader holds such a token. The gateway's `authorization.defaultSubjects` closes all of them to the member group in one place, but no published
  agentgateway-policies has it yet (planned for 0.8.31). Until it is published and pinned, a tenant with readers keeps its child's agents off.
  The child also gets a ConfigMap `krateo-access-groups` naming the groups a person can be given there (ids `member` and `reader`, fixed for ever), built from
  the same values as the OIDCConfig's `allowedGroups`.

### Security
- **A person's platform group no longer travels into a customer's child.** The child's OIDCConfig now always sets `spec.onlyAllowedGroups` (authn and authn-crds 0.83.0 and
  later): the certificate authn issues carries only the groups the OIDCConfig admits (the tenant's member group and, when readers are listed, the reader group), and no
  others. Until now it carried EVERY group of the parent token, so a person who is also in the platform group `admins` was cluster-admin of the child they signed in to,
  because the child's own `admins` group is bound to cluster-admin; for a reader this was an escalation from read to administrator. `child-parent-sso` refuses a render in
  which an `adminGroups` or `readerGroups` entry is not in `allowedGroups` (it would never be issued). The chart refuses a child installer older than the first
  one that pins authn 0.83.0 (`selfservice-krateo.minInstallerAuthn`, shared with the critical actions) when a reader is listed, because an older CRD drops the field without a word.
  `hack/kind-reader-no-admin.sh` (CI job `reader-no-admin-kind`) proves it with real sign-ins of made-up people through authn 0.83.0: the reader's certificate has no `admins`
  and no cluster-admin, and the same reader under the OIDCConfig as it was IS cluster-admin (the planted control).
- **Who loses what.** A platform administrator who signs in to a customer's portal with their platform group no longer arrives with it (see docs/child-portal-readers.md,
  "Which groups carry rights in a child"). The way in for supporting a customer is the break-glass account, which is not an OIDC sign-in.
