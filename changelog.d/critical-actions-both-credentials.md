### Changed
- **Critical actions in the children accept both kinds of personal credentials and ask for the higher sign-in level in both.** The 15 gated actions of a child platform fired only for callers in the group `krateo:principal:human`; they now also fire for `krateo:principal:delegated`, the credential issued to act for a person. Controllers and service accounts carry neither group and are untouched. `hack/kind-gated-principals.sh` measures this on a real API server.
  **Before you upgrade:** nothing to set. A child picks the change up on its next roll.
