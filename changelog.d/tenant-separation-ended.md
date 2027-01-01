### Changed
- **The network rules between the tenants of a customer platform end by a step of their own.** Taking a platform out of the platform key `child-tenancy-tenants`
  ends its tenants' group and onboarding, and the rules stay until the new platform key `child-tenancy-ended` names them. The new field `status.tenantSeparation`
  says `off`, `on` or `kept` and holds the entry to write. Sessions that are already open run until they expire. The platform installer has to declare the key and carry this release's component entry. A platform
  without tenants renders as before.
- **Namespaces of a customer's own can stay with the platform when it gets tenants.** The new platform key `child-tenancy-own-namespaces` names them exactly;
  every other namespace counts as a tenant, as before. `tenant-onboarding` now refuses the same kinds in a tenant's Role as the `tenant` chart never offers.
  The platform key `child-tenancy-compositions` refuses them too.
