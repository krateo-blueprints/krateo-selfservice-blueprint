### Fixed
- **The key-rotation CI proof no longer fails intermittently on a key it read too early.** `hack/kind-llm-key-rotation.sh` read the
  generated key once after a force-sync and then waited 90 s for the gateway to accept that value. When External Secrets wrote the
  staging Secret a second time, the chart staged the newer key and the old value was never accepted. The proof now renders, reads the key
  the Secret holds at that moment and waits, bounded, for the gateway to accept that same key (it prints a NOTE when the value moved).
  No assertion is weaker: the staged key must still be accepted, the previous key must stay accepted, and the child's key must never be refused.
