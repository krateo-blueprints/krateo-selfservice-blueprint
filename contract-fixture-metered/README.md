# contract-fixture-metered

A test fixture for the blueprint-contract and blueprint-sandbox conformance tests. It is not a blueprint, ships no
CompositionDefinition, is not indexed in the Marketplace and is not for production use.

It is the adapter-metered counterpart of `contract-fixture-conforming`: a conforming descriptor, a blueprint that declares
adapter metering, and a small workload (the emitter) that sends the declared metrics over OTLP to the sandbox's per-run
collector. A sandbox run of it ends in a full `Passed` verdict on a platform where the telemetry gateway is deployed.

## How adapter metering is declared

Metering is a property of the blueprint's record, not of the chart: register the blueprint with

| record key | value |
|---|---|
| `chart.metering` | `adapter` |
| `chart.usage` | `[{"name":"instances.count","unit":"{instance}","kind":"gauge"}]` |

The chart's descriptor (`templates/descriptor.yaml`) carries the same usage declaration. Register it under the blueprint name
`contract-fixture-metered` (the sandbox requires the chart name to equal the registered name), with `contract.version: v2`
to also exercise the descriptor policy.

## What the emitter sends

The emitter is the OpenTelemetry Collector (contrib distribution, pinned by digest in `values.yaml`, anonymously pullable).
Its `otlp_json_file` receiver reads the two metrics in `templates/emitter.yaml` and its `otlp` exporter sends them to
`sandbox-collector:4317`, the per-run collector's address (`sandbox-values.yaml` sets it, the sandbox injects nothing):

| metric | kind | unit | attributes |
|---|---|---|---|
| `krateo.usage.instances.count` (value 3) | gauge | `{instance}` | `krateo.usage.kind=gauge`, `krateo.resource.id=r1` |
| `krateo.service.health.status` (value 1) | gauge | `1` | `krateo.health.component=_service`, `krateo.health.status=OK` |

The data point times are rendered when the chart is installed, which is inside the run's observation window. The run id is
stamped by the per-run collector and the blueprint by the platform's gateway, so the emitter sets neither.

A purpose-built telemetry generator was not used because the OpenTelemetry telemetrygen tool sets no metric unit, and the
verdict compares the unit verbatim with the declared one.

## Expected sandbox result

* Telemetry gateway and ClickHouse deployed: `Passed;<runId>;<finishedAt>` (and `tested-contract: v2` for a run stamped v2).
* No gateway on the platform: the collector's forward has nowhere to go, no row reaches ClickHouse, and the verdict is
  `Failed;..;verdict:declared-missing,health-missing` (the run is never `Passed`, never `Passed (install-only)`).

Publish: it is pushed by the release workflow like the other charts of this repository, as the OCI package
`ghcr.io/krateo-blueprints/charts/contract-fixture-metered`. A sandbox run pulls it anonymously by digest, so the package must be public.
