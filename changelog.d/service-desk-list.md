### Added
- **A customer platform's service desk can list all requests of the customer's organization.** `childKrateo.serviceDesk.list`, off by
  default, adds one read-only list for the customer's administrators, also of requests that were not raised in the portal. The
  platform's operator sets the organization in the profile (`childKrateo.serviceDesk.platform.organizations`, entries of `{namespace,
  name, organizationId}`). It needs a child installer that accepts the settings; until then the switch is refused.
