# trial-reaper

Platform singleton that tears down expired Self-Service Krateo trials, credential-first, and records the user in
`krateo-system/trial-ledger`. See `docs/trial-lifecycle.md` in the repository for the full lifecycle.

## Trial length, per tenant

A trial's deadline is the tenant namespace's creation time plus its length in hours. The length comes from, first match wins:

1. the namespace annotation `trial.krateo.io/duration-hours` (a namespace an admin created by hand; a Kyverno-generated
   tenant namespace cannot be annotated durably, its metadata is rewritten on every sync);
2. the admin ConfigMap **`krateo-system/tenant-trial-durations`**, `<namespace>: "<hours>"` (decimal allowed, e.g.
   `tenant-zz-example: "0.5"`), trial plan only. Optional: when it does not exist there are no overrides. This is how an
   admin shortens or extends ONE tenant's trial;
3. `tenant-onboarding` `trial-duration-hours` (the deploy-time default), trial plan only.

An entry must be a plain decimal greater than 0 and at most 87600 (ten years). Anything else (`soon`, `0`, `-5`, `NaN`,
`1e3`, an empty value) is logged as a warning, ignored, and the next source applies; it never fails the pass. An entry for
a tenant on a paid plan does nothing: only trial plans expire. The selfservice chart's countdown (`expiresAt`, the portal
route's `trial-expires-at`) applies the same precedence, so what the tenant sees is what the reaper enforces.

```sh
kubectl -n krateo-system patch configmap tenant-trial-durations --type merge -p '{"data":{"tenant-zz-example":"0.5"}}'
# (create the ConfigMap first if it does not exist)
```

The ConfigMap lives in `krateo-system`, which tenants cannot read or write. The reaper's Role in that namespace already
grants `get` on ConfigMaps, so this chart adds no RBAC for it; the reaper never writes it.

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
