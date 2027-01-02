### Added
- **The platform can say whether a blueprint's console asks for its sign-in level.** With `consoleLevels.enabled` (off by default) the gate writer writes the ConfigMap `blueprint-console-levels`:
  per blueprint record `enforced` (`yes`, `pending`, `no` or `notVerified`), one word why, and `checkedAt`. An answer counts for 15 minutes, so a stopped program reads as `notVerified`. An
  admission policy lets only the program write the data. `consoleReports.writers` entries name the list of customers (`customers`) or the reports (`reports`) the answer is measured against.
- A customer listed in the platform key `openstack-sso-tenants` that has OpenStack sign-in switched off now has a console report too, with `found: "unused"`; the gate check shows it as `unused`.
