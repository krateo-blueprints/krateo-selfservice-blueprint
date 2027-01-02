### Fixed
- **trial-reaper: a list of groups that authn had to cut is no proof.** With `status.issuedGroupsIncomplete` (authn 0.124.0) the namespace stays and the
  pass reports it, as for a missing or an empty list. Earlier authn versions don't write the field and nothing changes for them.
