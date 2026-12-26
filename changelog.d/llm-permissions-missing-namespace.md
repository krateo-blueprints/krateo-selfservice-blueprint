### Fixed
- **A customer's permissions ConfigMap no longer stops the release while its namespace does not exist yet.** While the cluster answers and the namespace named by `llm-permissions-namespace` is missing, the ConfigMap is left out and appears on the first render after the namespace exists; the permissions in the key's metadata are the same all along.
