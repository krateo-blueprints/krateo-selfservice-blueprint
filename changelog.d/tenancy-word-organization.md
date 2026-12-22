### Added
- **A platform can call its customers "organization" instead of "tenant".** New optional value `tenancy.word` (`tenant`, the default, or `organization`; any other word is refused) in the charts announcements, tenant-admission,
  tenant-placement, tenant-onboarding and trial-reaper. It changes whole sentences, never single words, and only where the sentence means the customer (a sentence about namespaces, such as "the quota every tenant namespace gets", keeps "tenant"); the form field that picks the namespace of a notice is titled "Organization" and lists namespaces, so the page names one thing once. It changes only what a person reads: labels, namespaces, value names and the stored scope `tenant` stay. In announcements each affected text
  has a second catalog key ending in `-organization`, and `tenancy.label` (default `krateo.io/tenant`) says by which label the form finds the namespaces it offers.

  **Before you upgrade:** nothing to set; without the value every text is as before. A tenant's own platform does not inherit it.
