### Added
- **An entry of `llm-external-models-tenants` and `llm-external-speech-tenants` can be bound to one namespace by its uid.** `<owner>.<instance>/<namespace uid>` lists the customer only while the namespace of its release has that uid. An entry with a uid never lists a customer whose namespace uid cannot be read. A malformed entry refuses the render and names the key and the entry's position, never its text. Entries without a uid work as before.

### Fixed
- **A customer's permissions ConfigMap no longer stops the release while its namespace does not exist yet.** While the cluster answers and the namespace named by `llm-permissions-namespace` is missing, the ConfigMap is left out and appears on the first render after the namespace exists; the permissions in the key's metadata are the same all along.
