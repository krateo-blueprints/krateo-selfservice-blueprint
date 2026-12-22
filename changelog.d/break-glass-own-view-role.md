### Security
- **The break-glass `view` scope can no longer read Secrets.** On some managed Kubernetes services the cluster's `view` role is aggregated
  and carries a rule over every resource, so a grant for `view` read every Secret. The scope now binds the chart's own fixed role
  `krateo-break-glass-view` (no aggregation, no Secrets, no exec). Every scope is checked at render and, on every pass of the controller,
  against the live role: a role that reaches Secrets, impersonates, mints tokens, binds, writes RBAC or workloads, or opens exec or proxy
  is refused unless the scope declares `readsSecrets: true` (the default `cluster-admin` does). A grant whose role widens, vanishes or
  changes, or whose scope changes kind or is removed, ends at once with the reason in `status.reason` (written by the controller only); the admin page shows which scopes can read Secrets.

  **Before you upgrade.**
  - A values file with `scopes: [{name: view, clusterRole: view}]` (or `edit`, `admin`) now fails the upgrade with a message naming the
    way out: use `clusterRole: krateo-break-glass-view`, or add `readsSecrets: true` to accept it.
  - Grants that are Active at upgrade and were bound to the cluster's `view` are ended at once on the first controller pass (reason
    `ScopeChanged`); the access they gave is removed and a new grant must be filed.
  - A scope of your own whose role reaches Secrets, directly or through aggregation, needs `readsSecrets: true`. The controller now reads
    (get) the roles its scopes name, nothing wider, and holds list and delete on role bindings cluster-wide so that a removed or moved scope
    never leaves an access without an end.
