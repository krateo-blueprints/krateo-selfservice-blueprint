### Fixed
- **The rest of a tenant's own telemetry reaches the child's collector too.** The same profile key, `childKrateo.otlpEndpoint`, now also sets
  `krateo-sse-proxy` `otel.endpoint` and, for the REST controllers that oasgen-provider generates, `oasgen-provider` `rdc.otel.nodeLocalEndpoint: false`
  together with `rdc.env` `OTEL_EXPORTER_OTLP_ENDPOINT` and `OTEL_TRACING_ENABLED: "true"` (both keys are needed: with the node-local switch on, the
  node address silently overrides `rdc.env`). The address is written from one place in the template. krateo-clickstack is deliberately not set: its
  telemetry is HyperDX's own environment list, and a value here would replace that list whole.

  **Before you upgrade.** In every tenant this restarts snowplow, authn and sse-proxy, and rolls the child's control plane once (the generated REST
  controllers restart with it). The child installer must declare `krateo-sse-proxy.otel.endpoint`, `oasgen-provider.rdc.otel` and `oasgen-provider.rdc.env`
  (0.3.937, the current pin, and 0.3.960 do).
