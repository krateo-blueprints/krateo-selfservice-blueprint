### Breaking
- **break-glass: the controller can write only its own bindings, and the admin group setting is now a list.** A new
  ValidatingAdmissionPolicy, `krateo-break-glass-bindings`, applies only to the controller's ServiceAccount. It allows creating a
  binding only when it is named `pam-<grant>-<uid>`, carries the grant and grant-uid labels, binds one of the declared scopes' roles and
  has the single subject Group `<certGroupPrefix><grant>:<uid>`; it allows deleting only a binding that carries the grant label and is
  named `pam-*`; it refuses every update. Until now the controller's `create` and `delete` on bindings (which RBAC cannot narrow, as the
  names are dynamic) let a compromised or buggy controller delete any ClusterRoleBinding in the cluster. **`adminGroup` is replaced by
  `adminGroups`** (default `[admins]`, at least one entry; `system:*`, `krateo:*` and `*` are refused at render): a member of any listed
  group may file, approve, deny and revoke, the admin ClusterRoleBinding gets one subject per entry, and `portal.adminGroups` defaults
  to the list. The reason is that a planned change of group names from bare names to full paths (`admins` to `/admins`) needs both forms
  accepted for a window. The values schema is closed, so a stale `adminGroup` fails the install. This is a breaking values change for
  anyone who set `adminGroup`; the chart is not installed anywhere known.
