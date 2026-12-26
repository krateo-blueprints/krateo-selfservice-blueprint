### Changed
- **Removing child-platform-profile-crd keeps the definition and the profile.** The `ChildPlatformProfile`
  CustomResourceDefinition carries `helm.sh/resource-policy: keep`; installing the chart again under the same release name
  takes them over. To remove them, delete the definition.
