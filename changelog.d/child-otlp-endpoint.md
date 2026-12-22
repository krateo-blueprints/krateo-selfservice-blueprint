### Fixed
- **A tenant's own platform no longer loses its response times, errors and audit records.** Inside a child, snowplow and authn sent their telemetry to the
  node's address (`http://$(HOST_IP):4318`, their chart default), where nothing listens in a tenant (the collector is an ordinary Deployment and the
  tenant isolation blocks the way), so every export timed out. The child's installer values now give both the Service of the child's own collector:
  snowplow `env.OTEL_EXPORTER_OTLP_ENDPOINT` and authn `otel.endpoint`, from the new platform-owned profile key `childKrateo.otlpEndpoint`
  (default `http://otel-collector-daemonset-local.krateo-system.svc:4318`; empty gives neither component an endpoint).

  **Before you upgrade.** The change restarts snowplow and authn in every tenant (one rolling restart each). The child installer must declare both keys
  (0.3.937, the current pin, and 0.3.960 do). Components that still use the node's address in a child are not changed by this fragment.
