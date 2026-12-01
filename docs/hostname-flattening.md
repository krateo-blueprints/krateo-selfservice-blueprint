---
type: Decision
title: One wildcard per domain, not per tenant
description: Why per-trial certificate issuance hits Let's Encrypt caps, and the exact hostname flattening that lets a single wildcard cover every trial.
tags: [ingress, tls, trials, letsencrypt]
timestamp: 2026-08-20T00:00:00Z
---

# One wildcard per domain, not per tenant

## The problem

The per-tenant external ingress (`chart/templates/ingress.yaml`) issues a Certificate
per trial:

```
dnsNames:
  - <tenant>.<domain>          # $base
  - *.<tenant>.<domain>        # $wild
```

Every browser-facing service sits **two labels under the domain** — `authn.<tenant>.<domain>`,
`keycloak.<tenant>.<domain>`, `horizon.<tenant>.<domain>`, … — so each needs the per-tenant
`*.<tenant>.<domain>` wildcard. That wildcard cannot be shared: a new trial means a new
tenant label means a **new certificate**.

Let's Encrypt caps certificates **per registered domain per week** (~50 on the production
endpoint). At trial scale, per-trial issuance exhausts the cap and new trials come up with no
valid TLS — a hard ceiling on concurrent signups. This is called out as a prerequisite for the trial lifecycle.

## The fix: flatten to one label

Move every service **one label under the domain** by joining the service and tenant with a
hyphen instead of a dot:

| today (2 labels) | flattened (1 label) |
|---|---|
| `<tenant>.<domain>` | `<tenant>.<domain>` (unchanged — apex) |
| `authn.<tenant>.<domain>` | `authn-<tenant>.<domain>` |
| `keycloak.<tenant>.<domain>` | `keycloak-<tenant>.<domain>` |
| `keystone.<tenant>.<domain>` | `keystone-<tenant>.<domain>` |
| `horizon.<tenant>.<domain>` | `horizon-<tenant>.<domain>` |
| `snowplow.<tenant>.<domain>`, `sse.<tenant>.<domain>`, `sso-bridge.<tenant>.<domain>` | `snowplow-<tenant>.<domain>`, … |

Every flattened host is now a **single label** under `<domain>`, so one wildcard covers all of
them for every tenant:

```
dnsNames:
  - <domain>
  - *.<domain>          # covers <tenant>.<domain> AND authn-<tenant>.<domain> for ALL tenants
```

That certificate is issued **once for the whole platform**, DNS-01, and shared by every
tenant Gateway. Per-trial issuance disappears; the LE cap is a non-issue.

## Touch points (all must change together — a mismatch breaks login)

The hostname is the same string in five places; flattening one without the others logs nobody
in.

1. **`chart/templates/ingress.yaml`** — the per-service `host` (lines building
   `printf "authn.%s" $base` etc.) → `printf "authn-%s.%s" $tenant $domain`; the Certificate
   `dnsNames` → `[$domain, "*."+$domain]`; the cert Secret name shared, not per-tenant.
2. **`chart/templates/vcluster.yaml` frontend config** — `AUTHN_API_BASE_URL`,
   `SNOWPLOW_API_BASE_URL`, `EVENTS_API_BASE_URL` (`https://authn.<h>` → `https://authn-<tenant>.<domain>`).
3. **`chart/templates/vcluster.yaml` SSO values** — `hosts.{keycloak,keystone,horizon}` and
   the **`issuer: https://keycloak-<tenant>.<domain>/realms/krateo`**.
4. **`child-sso-federation`** (separate chart) — the Keycloak realm/client **redirect URIs**
   and the Keystone `mod_auth_openidc` **callback** are derived from these hosts and must match
   the flattened form, or the OIDC round-trip fails at the redirect.
5. **DNS** — records for `*-<tenant>.<domain>` (the flattened names) must resolve; with a single
   `*.<domain>` record they all do, which is also simpler than per-service records.

The clean implementation is a shared helper `selfservice-krateo.svchost <svc> <tenant> <domain>`
gated by an `ingress.flatHostnames` toggle (default off = today's behaviour), used
identically in ingress.yaml and vcluster.yaml, plus the matching change in child-sso-federation.

## Validation plan (required before this becomes the trial default)

Render-consistency is necessary but not sufficient — this is the SSO path, so it needs a live
login. On a disposable cluster:

1. Deploy one flat-mode child with `ingress.flatHostnames: true` and a real `ingress.domain`.
2. Confirm **exactly one** Certificate is issued (`*.<domain>`), not one per tenant, and it goes
   Ready.
3. Drive the full federated login headlessly (Keycloak password+TOTP → Keystone token → Horizon
   302) against the flattened hosts — the same check that validated the original SSO demo.
4. Deploy a **second** child on the same domain and confirm it reuses the shared cert (no new
   issuance) and logs in.

Only after (3) passes on flattened hosts should `flatHostnames` default to true for trials.

## Status

Design complete and precise. Not implemented in-tree yet because the change is only safe once
validated end-to-end across both charts on a live child — implementing the toggle without that
validation would ship a silent login break to the working ingress path.
