### Changed
- **The keys of a `chart.gate` entry are written in alphabetical order** (`acr`, `capability`, `covers`, `label`, `operations`), as `jq -cS` writes them. For a transition the record guard (rule 30) accepts the earlier order too; one list is all in one order. `[]` says that the chart declares no critical action.
- **While a record holds an approved gate that names an action, a new version or an approval states `chart.gate`** (rule 74): the gate of that version, or `[]`.
