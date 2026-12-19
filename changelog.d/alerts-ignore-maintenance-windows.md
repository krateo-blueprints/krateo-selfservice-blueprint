### Changed
- **The LLM budget and unpriced-usage alerts keep firing during a planned maintenance window.** Both Alerts now carry `spec.maintenancePolicy: Ignore`, because a spending limit and a metering gap are not about availability. The field is rendered only where the cluster's Alert CRD declares it (alert-provider CRD chart 0.2.98 or later); on an older CRD the Alerts render as before.
