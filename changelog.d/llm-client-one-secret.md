### Fixed
- **The tenant's LLM client key Secret is one object for the life of the composition: switching the agents off and on no longer deletes and re-creates it.**
  `<instance>-llm-client` is read by pods in the child (kagent agents, the voice UI), so vcluster syncs it both ways, and a delete and re-create under a running
  consumer can leave a stale child copy. It is now rendered whether or not the agents are on: off, the same object stays with its key emptied in place and marked
  `krateo.io/llm-key-state: revoked` (the gateway's hash Secrets still go in the same upgrade, so the key is refused at once); on again, a new key is written into the
  same object. The mark, not the absence of a Secret, is what separates "agents were off" from "the Secret was lost", so the guard against minting a new key for a lost
  Secret is unchanged. See docs/llm-key-rotation.md, "One Secret for the life of the composition".
