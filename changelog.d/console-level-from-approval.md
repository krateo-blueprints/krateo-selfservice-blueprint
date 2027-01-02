### Added
- **An approved blueprint version can switch its console's sign-in level on for every customer.** Off by default: `consoleLevels.apply: always` of the `gate-writer` chart. The OpenStack console of every customer with this sign-in
  then asks for the level the approved version names, and a later version without one takes it away. The platform key `openstack-console-requires-acr` always wins when it names a level. Each change ends the open OpenStack
  sessions once. It needs `childKrateo.openstack.version` 0.3.83 or later and `childKrateo.ssoFederation.chart.version` 0.5.3 or later; the way back, with `apply: never`, is in `docs/gate-writer.md`. For customers with this sign-in the
  selfservice controller reads the lists of ValidatingAdmissionPolicies and their bindings.
- The keys of `blueprint-console-levels` say whether an approved level is applied (`applies`: `yes`, `no`, or `notSet` while nobody decided), and which level is in force instead when the platform's setting differs (`enforced: no`, `why: platformLevel`, `level`). A level is
  set or taken away only by an approval whose record names a submitter who is not the approver; otherwise the answer is `notVerified`, `approval`.
