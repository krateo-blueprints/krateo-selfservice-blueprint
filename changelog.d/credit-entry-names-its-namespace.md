### Added
- **A credit entry names the namespace it was written for.** The entry in `llm-credit-state` carries `namespaceUID` (optional field of the contract page). The reaper starts a new entry when a namespace of the same name has a different UID, and a reader that knows the UID of its own namespace ignores an entry written for another one. An entry without the field is read and kept as before.
