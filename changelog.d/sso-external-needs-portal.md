### Fixed
- **`childKrateo.openstackSso` now refuses `childKrateo.features.portal: false`**, as the own Keycloak mode already did: the federation release renders a widget whose CRD exists only with the portal, so without it the release and every entry after it would never converge.
