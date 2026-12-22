### Changed
- **A tenant's control plane now reserves the memory it uses: request 3Gi (was 256Mi) and 750m CPU (was 2).** Measured over a day on a live tenant, the
  control plane (`syncer`) used 1.9 GiB of memory at the median and 2.1 GiB at most against a request of 256Mi, so under memory pressure it was among
  the first pods the node would evict, and with it the whole tenant platform; its CPU was 518m at the median, 646m at the 95th percentile and 1,556m in
  the highest minute against a request of 2. The limits do not change (6 CPU, 4Gi). A tenant's quota counts requests: each child now asks 2.75Gi more memory
  and 1.25 CPU less. With the usual 24Gi quota a tenant of about 15 Gi requested stays at about 18 Gi, and an etcd child's restart surge (one more control-plane pod
  beside the old one) now needs 3Gi of headroom, so `tenant-onboarding`'s `resourceQuota.etcdSurge.max.memory` follows it (320Mi to 3136Mi; the CPU cap stays).
  Trial and standard tenants have the same quota in this chart; a per-tenant override in `resourceQuota.overrides` is counted on top as before.

  **Before you upgrade.** Every existing child gets the new requests with the update, which restarts its control plane once (about a minute; etcd and data
  are untouched). Check that the nodes have room for 3Gi more per control plane and that no tenant has a quota override below about 20Gi of memory.
