### Added
- **Tenant edge Gateways send `Strict-Transport-Security` on HTTPS responses.** The new platform key `edge-hsts-max-age` (seconds; default `86400`, `0` off, at most `31536000`) sets the lifetime; the header comes from one `AgentgatewayPolicy` `<tenant>-prerouting` per edge Gateway, without `includeSubDomains` or `preload`, and is sent once per response.
