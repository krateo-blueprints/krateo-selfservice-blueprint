### Changed
- **The CRD generator the CI gates build is core-provider 2.13.181**, the version the installer now pins (`hack/crdgen/core-provider.version`); the crdgen and crdgen-cost-kind checks failed their pin guard on 2.13.179.
