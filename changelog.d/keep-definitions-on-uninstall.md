### Changed
- **Removing announcements keeps the definition and the announcements.** The `Announcement` CustomResourceDefinition
  carries `helm.sh/resource-policy: keep`; installing the chart again under the same release name takes them over (for
  another release name, see announcements/README.md). To remove them, delete the definition.
