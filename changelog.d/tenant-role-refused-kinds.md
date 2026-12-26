### Breaking
- **tenant-onboarding: kinds a tenant Role may not write.** The new platform setting `tenantRole.refusedCompositionResources`
  (default `vclusters`, `openstacks`, `novas`) fails the render when one of its kinds is listed in
  `tenantRole.compositionResources` or written by a `role.rules` entry. With the chart's other defaults nothing changes.
