### Fixed
- **backup-copy's values schema generates a CRD the API server admits.** The CEL rules the generator derives from the `externalSecret` `if/then` were
  costed at the worst case (`jobs` had no `maxItems`, the remote keys no `maxLength`) and the API server refused the CRD ("estimated rule cost exceeds
  budget"). `jobs` is bounded to 16 entries, the two remote keys to 1024 characters, the store name to 253 and `refreshInterval` to 16; the rules are unchanged. A new `crdgen-cost-kind` check generates the CRD of every chart's schema, through the same generator build and pin check as `crdgen-live.sh` (now shared in `hack/crdgen-lib.sh`), and offers it to a kube-apiserver (Kubernetes 1.36 and 1.37); a planted control must be refused.
