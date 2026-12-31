### Changed
- **Text fields of the platform charts hold one line and are written as one text.** In `child-platform-status` (`readerGroups`),
  `tenant-access`, `tenant-onboarding`, `tenant-admission`, `tenant-placement`, `user-layouts`, `trial-reaper` and `clean-up-check`
  a value with a line break or a control character is refused by the schema, and names have the form their objects accept. Values
  that were usable before render the same objects.
