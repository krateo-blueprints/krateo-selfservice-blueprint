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
