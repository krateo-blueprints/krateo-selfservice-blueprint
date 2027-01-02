### Added
- **A platform can say which controller writes the console reports of which blueprint.** `consoleReports.writers` in the gate-writer chart (empty by default) renders an admission policy
  for the namespace of the reports; every version of a listed controller passes, and deletes are not matched. The gate check reads the policy and its binding by name and says `ok` only
  while they are in force and the report was written under them; otherwise a console at the approved level is `notVerified`, counted in the run line (`consoleNotVerified`), without an Alert.
