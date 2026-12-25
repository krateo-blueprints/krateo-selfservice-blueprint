# backup-copy

A write-once S3 to S3 copier. One CronJob per entry of `jobs` keeps a destination bucket that refuses overwrite and delete a
faithful, restorable copy of a source bucket: layout `barman` for a barman-cloud backup set (WAL, and a base backup only when it is DONE,
its `backup.info` last), layout `plain` for any prefix of write-once objects, layout `locked-versions` for every version of an Object Lock bucket (with a manifest per run and a `restore` subcommand that rebuilds a fresh locked bucket). It never overwrites, never deletes, verifies every object
it writes by its SHA-256 and never lists the destination. A restore reports in `legal_hold_from_union` every legal hold it keeps ON that the newest recorded state had released. Nothing is configured by default.

Everything about it (guarantees, the result line, the checksum and why rclone is not used, credentials, network, Alerts, limits) is in
[docs/backup-copy.md](../docs/backup-copy.md). The values and their placeholders are in `values.yaml`; `ci/jobs.yaml` is a complete example.

- Credentials: `credentialsSecretRef` names the Secret the copier reads. Optionally `externalSecret` (per endpoint, off by default) makes the chart
  declare that Secret with the External Secrets Operator from a store (`storeRef`, `accessKeyIdRemoteKey`, `secretAccessKeyRemoteKey`, `refreshInterval`).
  Some secret managers store each secret as a JSON object. Without a property the whole object is read, so a credential that is one field of such an object needs `accessKeyIdRemoteProperty` / `secretAccessKeyRemoteProperty` (a `remoteRef.property`). With External Secrets 2.14.0 and the `ovh` provider the property is a gjson path, so a `.` or other path character in a field name has a special meaning (hyphens are fine: `access-key-id`); a property that does not exist makes the sync fail; with no property the provider returns the whole object as JSON. Other providers differ: check yours. Unset, no `property` is rendered. Both may name fields of the same remote key.
- API server (a `locked-versions` job holds a Lease): `networkPolicy.apiServerEgress` is `address` (default, `networkPolicy.apiServer.cidrs`/`to`), `port` (`networkPolicy.apiServer.port` alone) or `cilium` (a CiliumNetworkPolicy by entity on `networkPolicy.apiServer.port`, which is required there: the API server's own port, the one in the EndpointSlice of the `kubernetes` Service, not the Service's 443; needs the `cilium.io/v2` kind). With Cilium, `address` does not reach the API server (measured on kind and on one OVH managed cluster, Kubernetes 1.36). `port` reaches it and also opens that port to other pods. `cilium` reaches the API server and nothing else. List only port 6443 with `port`: adding 443 also opens 443 to the internet.
- Tests: `helm unittest backup-copy`; the copier's `go test ./...` in `backup-copier/`; the live proofs `hack/kind-e2e.sh` and `hack/kind-e2e-locked.sh`.
- Released by this repository's release workflow together with the image it runs (`backup-copier`, the same version). Not indexed.
