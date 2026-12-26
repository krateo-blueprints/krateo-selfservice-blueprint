### Changed
- **A tenant's quota has room for its control plane's rollout from the start.** `requests.cpu`, `requests.memory` and `pods` carry one
  control plane (`resourceQuota.etcdSurge.reserve`: 750m, 3Gi, 1 pod) from the tenant's creation, not only once the control plane
  exists. Tenants without an etcd platform get 750m CPU, 3Gi and 1 pod more than before. No existing quota gets smaller;
  with `resourceQuota.etcdSurge.enabled: false` nothing changes.
