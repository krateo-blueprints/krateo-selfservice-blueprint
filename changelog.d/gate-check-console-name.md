### Changed
- **The gate check takes the consoles from the console reports and has no list of names of its own.** Each report now says whose console it is (`blueprint`, `console`), and it
  counts for that blueprint's record and that console only. An approved console that no report of its blueprint names is `unknownConsole`, counted in the run line (`consoleUnknown`),
  without an Alert; this replaces `notVisible`. A report without the two names, as earlier versions wrote it, is `reportOutdated` until the customer's next render and counts for
  `gate-console-not-confirmed`. The OpenStack console is called `keystone`, the client id in the blueprint contract, also in the client's label `krateo.io/console-client`; its former
  name `horizon` is still accepted in this version, in an approved mark and in the label.
- **The console reports can have a namespace of their own.** `consoleReports.create` in the gate-writer chart creates it, the platform key `console-reports-namespace` points the
  selfservice chart at it, and `check.consoleNamespace` moves the check, whose right to list ConfigMaps then ends in `krateo-system`. Without these settings nothing moves.
  On a platform that is already installed a platform key is written on the Installer object, not in the Helm values (docs/configuration.md, Setting a key).
