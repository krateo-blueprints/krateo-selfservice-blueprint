---
type: Decision
title: The child's own agent gateway
description: Why the Autopilot rail in a child portal got a 404, and the design that fixes it - each child with agents runs its own agent gateway, and the tenant edge exposes it on agent.<tenant>.<domain>.
tags: [agents, autopilot, gateway, tenant-edge, child]
timestamp: 2026-12-09T00:00:00Z
---

# The child's own agent gateway

## The problem

In a child portal the Autopilot rail posted to `https://<tenant>.<domain>/autopilot/` and got a 404. The child frontend's
`AUTOPILOT_API_BASE_URL` was the frontend default, `/autopilot`, and nothing in the child serves that path: the request
reached the portal's web server. agentiko itself ran fine in the child.

The installer's designed path for the rail is the agent gateway: the installer component `agentgateway-policies`
(feature `agentGateway`, with `agentgateway-controller`) validates the user's token, applies its limits and forwards to
agentiko, and the installer writes the frontend's `AUTOPILOT_API_BASE_URL` from that component's `configKeys`. A parent
without `features.ingress` runs it that way. (`features.ingress` and `features.agentGateway` are mutually exclusive in the
installer, so a parent that runs the ingress feature has no agent gateway and does not offer the rail this way.) A child
had no such gateway.

## Design

A child with agents runs the same thing, in the child, and the tenant edge exposes it on one more host.

| Piece | What it does |
| --- | --- |
| `features.agentGateway: true` in the child installer values | Installs `agentgateway-controller` and `agentgateway-policies` in the child, with the Gateway `krateo-agent-gateway` (A2A listener on 8080). On exactly when the fleet is: the chart's effective `agents.enabled` (the same value that drives `features.coreAgents`). |
| `componentValues.agentgateway-policies.llm.enabled: false` | Model calls go to the parent's broker through `model-configs`' `modelRoute`, never through this gateway, so it renders no LLM route or backend of its own. `modelRoute.enabled: true` and its URL are already set explicitly by the chart, and an explicit value wins over the installer's pairing. |
| `componentValues.agentgateway-policies.cors.allowOrigins: [https://<tenant>.<domain>]` | The rail is a cross-origin browser call (portal origin to the agent host). The installer forces CORS on and leaves the origin at the chart default `*`; with the tenant edge on, the child admits only its own portal origin. |
| `componentValues.frontend.config.AUTOPILOT_API_BASE_URL: https://agent.<tenant>.<domain>` | The rail posts to the child's gateway. An explicit frontend config key wins over the installer's auto-computed URL (the same mechanism that pins the authn, snowplow and sse URLs). |
| HTTPRoute `<tenant>-agent` + alias Service `<tenant>-agent` in `templates/ingress.yaml` | The tenant edge routes `agent.<tenant>.<domain>` to the gateway's synced proxy pods on 8080, like the other edge hosts. The alias Service selects `gateway.networking.k8s.io/gateway-name=krateo-agent-gateway` plus `vcluster.loft.sh/managed-by=<this child>`, so it matches only this tenant's pods. |

### Host name

`agent.<owner>.<domain>`, beside `authn.`, `snowplow.` and `sse.`. No path prefix: the frontend appends the A2A path itself,
and the route passes every path.

### TLS

Nothing to add. The tenant certificate already lists `*.<owner>.<domain>` and the Gateway's `https-wild` listener serves
it, so `agent.<owner>.<domain>` is covered. TLS terminates at the tenant edge and the edge forwards plain HTTP to the
gateway on 8080, as for every other host.

### DNS

external-dns watches the HTTPRoutes and publishes the record from the Gateway's address, as for the other hosts: no new
record to create by hand. Do not resolve `agent.<owner>.<domain>` before the route exists: a lookup before the record
exists is negatively cached by the DNS provider.

### Token validation

The gateway validates the bearer token itself, in the child, against the child's own authn (the policies chart's
defaults: authn in `krateo-system`, which has the same name and namespace in every child). The token the portal holds is
the one the child's authn issued at sign-in, so the same component and the same trust as on the parent, with the
child's issuer. The edge adds nothing and strips nothing; the CORS preflight (no token) is answered by the gateway.

### NetworkPolicy

No change. The tenant edge's proxy runs in the child's host namespace, as do all the child's synced pods, and the
tenant-isolation policy already admits traffic inside that namespace. The gateway's call to the child's authn JWKS is
in-child. Model calls leave through the existing egress to the parent broker, unchanged.

### Quota

The gateway adds its controller, the policies chart's workloads and one proxy pod to the child, counted against the tenant's pod and CPU quota. Only children with agents pay for it.

### Whether the rail shows

The installer sets the frontend config `AUTOPILOT_AVAILABLE: "false"` only when `features.coreAgents` is off
(`templates/compositions.yaml:355-361` in installer 0.3.754); it is not derived from `features.agentGateway`. With agents
on it leaves the key unset, and the frontend's runtime reachability probe decides whether the rail is usable, so a child
with agents gets the rail enabled once the gateway answers. The chart sets nothing for it.

## Agents off

Nothing is rendered: `features.agentGateway` is `false`, there is no `agentgateway-policies` value, no
`AUTOPILOT_API_BASE_URL`, and the edge has no `agent` route or Service. The child runs no agentiko, and the frontend
keeps its default `/autopilot`. Because `coreAgents` is off, the installer sets `AUTOPILOT_AVAILABLE: "false"`, so the
rail is shown disabled rather than as a dead click.

## Installer constraints checked

At the pinned child installer (`childKrateo.installer.version`, 0.3.754) every key above is declared in
`values.schema.json` (`features.agentGateway`, `componentValues.agentgateway-policies.llm.enabled`,
`...cors.allowOrigins`, `componentValues.frontend.config`), so the installer's silent pruning does not drop them;
`hack/check-child-installer-schema.sh` renders an agents-with-edge shape and checks it. `features.ingress` and
`features.agentGateway` are mutually exclusive in the installer; this chart never sets `features.ingress`. The two
gateway charts live in the private agent registry that the child already authenticates to for the fleet
(`childKrateo.agents.registryPull`).

## Known cost

With `exposure.type: LoadBalancer` (the only non-Gateway choice the installer accepts for a child) the gateway's Service
is exposed like the other browser-facing components: one more load balancer per child with agents. The edge route is the
path the portal uses; the token requirement is what protects the direct address. Reducing the number of load balancers is a
separate change to the child's exposure type, not made here.

## What a live check must show

On a child with agents and the tenant edge, signed in as the tenant:

1. The child's installer has the components `agentgateway-controller` and `agentgateway-policies` Ready and a Gateway
   `krateo-agent-gateway` Programmed in `krateo-system`.
2. On the host, `<tenant>-agent` has endpoints: the synced proxy pod carries
   `gateway.networking.k8s.io/gateway-name=krateo-agent-gateway` (the label selector is the assumption to confirm) and
   listens on 8080.
3. `agent.<owner>.<domain>` resolves and answers over HTTPS with the tenant certificate; an unauthenticated request is
   refused by the gateway (401/403), not by a 404.
4. The child frontend's `config.json` carries `AUTOPILOT_API_BASE_URL: https://agent.<owner>.<domain>`.
5. From the portal, the rail's first message reaches agentiko and answers; the browser shows no CORS error.
6. With agents off on another child, none of the above exists.
