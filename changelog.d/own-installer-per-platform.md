### Added
- **A platform can have its own inner installer version, and the daemonset collector can be held like any other part.**
  `childKrateo.installer.platforms` in the profile is a list of `{namespace, name, version, componentVersions}`; an entry
  replaces the default's `version` and `componentVersions` as a whole for that one platform. Absent or empty, nothing
  changes. `componentVersions` now takes `otel-collector-daemonset` (0.1.40 or later; 0.1.59 or later with an installer from 0.3.990 on).
- **A platform's installer and held parts no longer go back by accident.** A render that would take them to an older version
  stops; to go back, the platform's entry names the running installer version in `allowDowngradeFrom`. This also holds when only the
  default is lowered: platforms above it stop rendering and keep running as they are. Run `hack/check-own-installers.py` before each change. Before going back to
  an earlier version of this chart, empty the list: an earlier chart ignores it.
