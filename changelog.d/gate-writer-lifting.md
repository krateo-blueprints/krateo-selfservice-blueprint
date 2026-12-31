### Added
- **Every gate the gate-writer wrote can be lifted at once.** The key `all` in the ConfigMap `gate-writer-releases`, with a reason, empties every slot and keeps
  new gates from being written until the key is removed; without a reason it lifts nothing and is reported. The status carries `allReleased`, the check reports it
  and the Alert `gate-all-released` fires while it lasts. `docs/gate-writer.md` describes how to lift one gate, every gate, a gate while the program is not
  running, and how to switch the gates off. The status and the check's run line carry the reason, as one line, and the time it began (`allReleasedSince`). A release by name now also works for a record whose name has a dot.
- **Writing a release needs the second factor.** While the gate-writer is on, a person who creates, changes or deletes `gate-writer-releases` needs the group of the new
  value `releaseLevel` (a key of `levels`; it must be named when `levels` has more than one entry). Machines and `exemptGroups` pass, as for every gate. The chart
  refuses to render in the namespace of the records.
