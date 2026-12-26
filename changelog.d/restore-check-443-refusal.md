### Changed
- **restore-check: the refusal of port 443 names both ways on.** Where the API server answers on 443, use `apiServerEgress: cilium`, or `apiServerEgress: address` with its `/32`.
