### Added
- **A tenant's platform now writes its audit trail.** In a child three writers had their audit switch off, so a tenant's compositions and portal actions left
  no record in the tenant's own store. One platform-owned profile key, `childKrateo.auditRecords` (default `true`), now turns them all on in the child's
  installer values: snowplow `env.OTEL_LOGS_ENABLED: "true"`, the generated REST controllers `oasgen-provider.rdc.env.OTEL_LOGS_ENABLED: "true"`
  (`OTEL_ENABLED` and `OTEL_TRACING_ENABLED` do not turn the audit trail on), and core-provider with the composition controllers, in the one root
  `core-provider:` block, `otel.enabled: true` and `otel.auditLogs: true`. `otel.tracing: false` is written explicitly beside them: the chart's own default
  is true, and with it every controller writes a trace marker on all of a composition's child objects, which counts as a change, so every composition would
  get one new Helm revision with its hooks. The endpoint of core-provider needs nothing here (the installer's default is the child's collector Service).
  `false` turns them off, also for a customer that already has them on: it is written explicitly (`OTEL_LOGS_ENABLED: "false"`; `otel.enabled`, `otel.auditLogs` and `otel.tracing` `false`), because an omitted key keeps its value when an existing customer's componentValues is merged. `otel.enabled` also brings the metrics of core-provider and the composition controllers (every 30 seconds) to the collector along with the audit records. The address prepared for `krateo-sse-proxy` is only prepared: sending from it is off.

  **Before you upgrade.** This restarts snowplow, core-provider, the composition controllers and the generated REST controllers in every tenant. It needs
  the change that gives snowplow, authn and the REST controllers the collector Service as endpoint (#318); without an endpoint the records go to the
  node's address and are dropped. If the collector cannot be reached the records are dropped without a message, so a check has to look at the tenant's
  store, not at a controller's log.
