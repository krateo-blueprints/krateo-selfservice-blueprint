### Added
- **A tenant whose platform has not come up now shows why, and `childPlatform` no longer looks healthy while it is being installed.** When the child's
  installer cannot read its chart (for example the child's name server does not answer, so `ghcr.io` does not resolve), `status.health` of the
  SelfserviceKrateo now carries the installer's own reason and message ("Cause: CompositionDefinition/installer is Unavailable: ... lookup ... server
  misbehaving"), with a hint ("check tenant-isolation nodeResolverCIDRs and outgoing port 443") for a name that does not resolve, an address that times out or a
  host that does not exist. One small pod in the child (`installer-cause`, 5m CPU / 24Mi, read-only, not root) reads the two conditions every 30 seconds and
  writes a ConfigMap only when the text changed; vcluster copies it to the host. The host masks credentials (user:password in an address, a token in a URL,
  Bearer and Basic values), removes control characters and cuts the text, because the child's administrator can write that ConfigMap; a cause not refreshed for 5
  minutes is shown as "last known". `status.childPlatform` counts an expected part with no pod (frontend, authn and snowplow while the portal feature is on, none
  when it is off) as not ready and has a new field `installing`. selfservice-status renders a fifth stage `childCause` and two changed stages; the component
  entry file changes (`health`, `childPlatform`), and the platform installer must carry the new file. See docs/child-cause.md.

  **Before you upgrade:** the platform installer must carry the new `selfservice-krateo.component-entry.yaml` from this release; with the old one nothing breaks, the cause
  just does not show. The child gets one new Deployment in its init manifests, so each existing child's control plane restarts once on its next reconcile.
- **The child's platform parts are read only in the platform namespace.** A tenant's own app named `frontend`, `authn` or `snowplow` in another namespace of its child no longer stands in for a missing platform part (before, it could make a broken child look healthy) and no longer holds a healthy one back; a pod without the namespace label counts as missing. An empty `expected-parts` annotation now means the three parts, like an absent one; only `-` means none. A child without a portal is not held back, and a fresh installer report is shown in `status.health.message` without any `ready` key (the expression never projects `ready: true`).
