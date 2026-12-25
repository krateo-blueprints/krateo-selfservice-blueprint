### Added
- **The sandbox's verdict Job can be given a CA for the calls to ClickHouse.** `verdict.clickhouse.tls` (`enabled`, `port`, `mountPath`,
  `caConfigMap`) is off by default and then renders exactly as before. With `enabled: true` the Job mounts key `ca.crt` of the ConfigMap
  `krateo-internal-ca` (optional mount), talks to ClickHouse only over `https` with a certificate that CA signed, and stops with an error
  that names the certificate when the CA is missing or wrong, or when `server-url` is not `https`. The NetworkPolicy allows `port` and the
  encrypted `tls.port` together; `verdict.clickhouse.ports` (a list, optional) can name more.
