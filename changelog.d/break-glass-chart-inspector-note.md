### Changed
- **break-glass: the README records that chart-inspector sees live ClusterRoles in a render.** Measured with core-provider 2.13.183: a collection lookup of ClusterRoles
  in a composition render sees a planted wide role, so the scope guard refuses at render there as well.
