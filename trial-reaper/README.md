# trial-reaper

Platform singleton that tears down expired Self-Service Krateo trials, credential-first, and records the user in
`krateo-system/trial-ledger`. See `docs/trial-lifecycle.md` in the repository for the full lifecycle.

## Re-login refusal (`reloginPolicy.enabled`, default `true`)

authn recreates `<user>-clientconfig` on a user's next login, which would let tenant onboarding generate a fresh
namespace and so a fresh trial. The chart therefore ships the enforcement pair of the ledger: a Kyverno
`ValidatingPolicy` (`policies.kyverno.io/v1`) named `tenant-trial-relogin` that refuses the CREATE of a
`*-clientconfig` Secret in `creditNamespace` for a user whose entry in `trial-ledger` is non-empty, with
`The trial of <user> has expired.`

- Needs Kyverno installed (tested on chart 3.9.2 = v1.19.2). Set `reloginPolicy.enabled=false` on a cluster without it.
- A missing ledger, an empty ledger, or no entry for the user allows the login. The ledger is read with `resource.Get`,
  which returns `null` (not an error) when the ConfigMap does not exist; any other read error is a CEL runtime error and
  `failurePolicy: Ignore` turns it into an allow, so an error never blocks every login.
- Kyverno's default admission-controller ClusterRole already grants `get` on ConfigMaps, so the chart adds no RBAC.
- Validate-only and owning nothing: safe to remove or change at any time.
