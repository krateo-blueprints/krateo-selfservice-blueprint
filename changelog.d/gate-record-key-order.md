### Changed
- **The keys of a `chart.gate` entry are in alphabetical order** (`acr`, `capability`, `covers`, `label`, `operations`), as `jq -cS` writes them. The record guard (rule 30) accepts only this order. No platform program writes the key yet; a record with a gate in the earlier order, written by hand, has to be rewritten.
