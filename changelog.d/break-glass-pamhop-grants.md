### Added
- **`break-glass`: the PAM gateway may `get` a grant.** ClusterRole `krateo-break-glass-pam-hop-grants` (`get` on `grants`, no list, watch, status or write) bound to `pamHop.serviceAccount`, the same ServiceAccount and required name as its Secret access. Unit tests pin the rules and subject; the kind test asks the API server as the gateway, with a planted control.
