### Breaking
- **Two defaults that silently assumed one provider are gone: an empty S3 endpoint no longer means AWS, and the Zendesk base URL has no default.**
  **Before you upgrade:** (1) restore-check: `sets.keycloak.objectStore.endpointURL` (string) is now required whenever the Keycloak set is enabled, and the
  render is refused, naming that key, when it is empty. To keep today's behaviour for a copy on AWS S3, set it to `https://s3.amazonaws.com`; for any other
  S3 API set that API's `https://host[:port]`. Nothing changes while restore-check or the set is off. backup-copy already refused an empty endpoint
  (`endpoint` is required and must be `https://host[:port]` in its schema); backup-copier is an image with no values of its own. (2) The child platform profile:
  `childKrateo.serviceDesk.platform.baseUrl` (string, in the ChildPlatformProfile `spec`, shipped by `child-platform-profile`) is now empty by default and is required
  while a SelfserviceKrateo turns `childKrateo.serviceDesk.enabled` on: the render is refused, naming the key. To keep today's behaviour, set it to the Zendesk
  instance URL the child has been using (`https://<subdomain>.zendesk.com`; the previous default was a single shared instance). It is platform-owned: a tenant
  cannot set it. Upgrading the `child-platform-profile` chart re-renders the profile with the new empty default, so set the key in the same upgrade. The profile CRD and the generated CI inputs are regenerated.
