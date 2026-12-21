### Fixed
- **The tenant's LLM client key Secret is one object, with one key, for the life of the composition: switching the agents off and on no longer deletes and re-creates it.**
  `<instance>-llm-client` is read by pods in the child (kagent agents, the voice UI), so vcluster syncs it both ways, and a delete and re-create under a running
  consumer can leave a stale child copy. It is now rendered whether or not the agents are on: off, the same object stays with the key it already holds (nothing is
  generated or changed); on again, it is the same key. The gateway's hash Secrets still go in the same upgrade when the agents go off, so the key is refused at once.
  Rotation patches the same object in place, as before. See docs/llm-key-rotation.md, "One Secret for the life of the composition".
