---
type: Runbook
title: Migrating tenant onboarding from tenant-namespace-on-login to the tenant-onboarding chart
description: The ordered, verified steps that hand tenant onboarding from the legacy ClusterPolicy tenant-namespace-on-login to the tenant-onboarding chart without losing a tenant namespace or its data, with the stop point after each step. The e2e in CI executes the command blocks of this page.
tags: [onboarding, tenant, kyverno, migration, runbook, generatingpolicy]
timestamp: 2026-12-06T00:00:00Z
---

# Migrating tenant onboarding from `tenant-namespace-on-login`

Design and background: [tenant-onboarding](./tenant-onboarding.md). This page is the runbook for the
hand-over, with commands.

**Never delete the legacy policy before step 2 (the orphan flag) is verified on every rule.** The legacy
rules use `synchronize: true`. Deleting the policy without the flag deletes every tenant namespace it
generated, with everything in it: ConfigMaps, PVCs, compositions. The CI job runs exactly that as a
control (the `control` job) and fails if the namespaces survive, so the danger is measured, not assumed.

## The command blocks are tested

Every command block preceded by an `<!-- e2e: <id> -->` marker is executed, verbatim, by
`tenant-onboarding/hack/migrate-from-legacy-e2e.sh` on a kind cluster, in the workflow
`tenant-onboarding-migration-kind` (Kyverno chart 3.9.2, the version the platform runs). The script extracts
the blocks from this file, so the script and the runbook cannot diverge. Blocks marked `<!-- not-run -->` are
the production-only counterparts of a block the e2e runs in a different form.

What the e2e simulates, and what it cannot:

- **authn.** It does not run authn. It writes the `<user>-clientconfig` Secrets with the labels and annotations
  authn 0.61.0 writes with exact naming on (`authn.krateo.io/principal`, `authn.krateo.io/username-label`,
  `authn.krateo.io/username`, `authn.krateo.io/groups`, `authn.krateo.io/strategy`; authn#140 and #144).
  Legacy logins are written bare, as before the identity keys existed, and step 3 stamps them as authn's
  startup backfill does. The e2e Secrets hold a dummy value, never a credential.
- **The legacy policy.** It installs a reconstruction of `tenant-namespace-on-login`
  (`tenant-onboarding/hack/migrate-e2e/legacy-policy.yaml`), not an export. Pre-check P2 reads the live one so a
  difference is settled before anything is changed.
- **The installer.** Step 6 on the platform is an installer roll (`features.tenantOnboarding: true` and the
  chart at its defaults). The e2e runs the same chart with `helm upgrade --install`, which is what the
  roll's composition controller does. The refusal guard is a Helm `lookup`, so it only bites on a real install,
  and the e2e proves it that way.

## Every command below

```bash
# Once, in the shell you run the steps from. KC is the kubeconfig of the cluster you mean to change.
export KC=/path/to/kubeconfig
# Fully qualified kinds, always: on a platform cluster `get deployment` or `get rc` can hit a CRD's short name.
```

Shared helper, defined once per shell (the e2e prepends it to every block):

<!-- e2e: lib -->
```bash
LEGACY=tenant-namespace-on-login
NEWPOL=krateo-tenant-onboarding
# Prints the username of every legacy tenant that is a human in a tenant group, one per line:
#  - the namespace carries krateo.io/tenant=true and krateo.io/tenant-user=<u> (what the legacy policy wrote);
#  - the session Secret <u>-clientconfig carries annotation authn.krateo.io/username=<u> (canonical);
#  - its groups annotation (one group per line) includes `tenants`.
# Anything else is reported on stderr as SKIP and never touched.
eligible_tenants() {
  local u groups name
  for u in $(kubectl --kubeconfig "$KC" get namespaces -l krateo.io/tenant=true \
      -o jsonpath='{range .items[*]}{.metadata.labels.krateo\.io/tenant-user}{"\n"}{end}'); do
    name=$(kubectl --kubeconfig "$KC" -n krateo-system get secrets "$u-clientconfig" \
      -o jsonpath='{.metadata.annotations.authn\.krateo\.io/username}' 2>/dev/null || true)
    groups=$(kubectl --kubeconfig "$KC" -n krateo-system get secrets "$u-clientconfig" \
      -o jsonpath='{.metadata.annotations.authn\.krateo\.io/groups}' 2>/dev/null || true)
    if [ "$name" = "$u" ] && printf '%s\n' "$groups" | grep -qxF tenants; then echo "$u"
    else echo "SKIP tenant-$u: username annotation='$name', tenants group $(printf '%s\n' "$groups" | grep -qxF tenants && echo yes || echo no)" >&2; fi
  done
}
```

## Preconditions

- Kyverno chart 3.9.2 (app v1.19.2) or later 1.19. The `orphanDownstreamOnPolicyDelete` field on a
  ClusterPolicy generate rule is accepted and mutable from 1.19 (the e2e proves it on 3.9.2). Do not use this
  runbook on an older Kyverno without re-proving it.
- authn **0.28.0 or later** is not enough for this chart. The chart reads authn#140/#144's identity keys, which authn writes only with exact
  naming on (chart value `exactUsernames.enabled`, off by default). Until that is on, **no login matches the
  new policy and nobody is onboarded**. The platform's pinned authn is 0.61.0.
  Do not roll authn before step 3: its startup backfill UPDATEs every `<user>-clientconfig` Secret, and the
  legacy policy answers each UPDATE by onboarding that login, whatever its groups.
- The Kyverno controllers can read Secrets and read and write the tenant objects. The hand-applied
  `kyverno:tenant-isolation:*` ClusterRoles (or the Kyverno values) usually grant that. Kyverno checks
  those grants **when the policy is created**, and a grant that arrives with the policy by RBAC aggregation
  races that check (step 6 retries for it). Pre-check P4 lists them.
- A maintenance window. The access gap per tenant is in "Access gap" below.
- The installer roll for step 6 prepared but not applied.

## Pre-checks (read only)

Nothing here changes the cluster. Stop and settle any surprise before step 1.

<!-- e2e: precheck-versions -->
```bash
# P1: Kyverno version, and the CRDs both policies need.
kubectl --kubeconfig "$KC" -n kyverno get deployments.apps -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.template.spec.containers[0].image}{"\n"}{end}'
kubectl --kubeconfig "$KC" get customresourcedefinitions.apiextensions.k8s.io \
  clusterpolicies.kyverno.io generatingpolicies.policies.kyverno.io -o name
```

<!-- e2e: precheck-legacy-policy -->
```bash
# P2: the legacy policy is there, and which of its rules already carry the orphan flag.
kubectl --kubeconfig "$KC" get clusterpolicies.kyverno.io "$LEGACY" -o json \
  | jq -r '.spec.rules[] | "\(.name)\tsynchronize=\(.generate.synchronize)\torphan=\(.generate.orphanDownstreamOnPolicyDelete // false)\tkind=\(.generate.kind)"'
# Save it, so a difference from this runbook's assumptions can be reviewed offline.
kubectl --kubeconfig "$KC" get clusterpolicies.kyverno.io "$LEGACY" -o yaml > "${WORK:-.}/legacy-policy.before.yaml"
```

<!-- e2e: precheck-legacy-objects -->
```bash
# P3: everything the legacy policy generated, by Kyverno's own labels. The count is what steps 1 and 2
# must leave untouched. A tenant namespace NOT listed here was not generated by this policy: this runbook
# does not touch it.
kubectl --kubeconfig "$KC" get namespaces,roles.rbac.authorization.k8s.io,rolebindings.rbac.authorization.k8s.io,limitranges,resourcequotas \
  --all-namespaces -l "generate.kyverno.io/policy-name=$LEGACY" \
  -o custom-columns=KIND:.kind,NAMESPACE:.metadata.namespace,NAME:.metadata.name,UID:.metadata.uid --no-headers
```

<!-- e2e: precheck-rbac -->
```bash
# P4: can the Kyverno controllers do what both policies need? (SubjectAccessReview, not `can-i --list`.)
for sa in background-controller admission-controller reports-controller; do
  for spec in "get secrets" "list secrets" "create namespaces" "create resourcequotas" "create limitranges" "create roles.rbac.authorization.k8s.io" "create rolebindings.rbac.authorization.k8s.io"; do
    verb=${spec% *}; res=${spec#* }
    printf '%s %s: ' "$sa" "$spec"
    kubectl --kubeconfig "$KC" auth can-i "$verb" "$res" --as "system:serviceaccount:kyverno:kyverno-$sa" || true
  done
done
# Read-only grants are enough for the reports and admission controllers; the background controller
# needs the writes. A "no" on a write for background-controller must be fixed before step 6.
```

<!-- e2e: precheck-sessions -->
```bash
# P5: every session Secret, with ONLY its metadata. Which logins will be tenants, and which lack the
# identity keys authn writes (principal label, username-label, username annotation, groups annotation).
# Group names are metadata; the Secret's data is never printed.
kubectl --kubeconfig "$KC" -n krateo-system get secrets \
  -o jsonpath='{range .items[*]}{@.metadata.name}{"\t"}{@.metadata.labels}{"\t"}{@.metadata.annotations}{"\n"}{end}' \
  | awk -F'\t' '$1 ~ /-clientconfig$/' \
  | jq -Rr 'split("\t") | ((.[1]|fromjson? // {})) as $l | ((.[2]|fromjson? // {})) as $a
      | "\(.[0])\tprincipal=\($l["authn.krateo.io/principal"] // "-")\tusername=\($a["authn.krateo.io/username"] // "-")\tgroups=\(($a["authn.krateo.io/groups"] // "-") | gsub("\n";"|"))"'
# The legacy tenants that will be regenerated, and the ones that will be left alone:
eligible_tenants
```

Record the output of P3 and P5. Anything unexpected here (a tenant namespace with no Secret, a Secret whose
`username` annotation is not the name it is filed under, a human without `tenants`) is a decision for the
platform owner, not for this runbook. Those namespaces are left alone, and the new policy never touches a
namespace it did not generate.

## Step 1: orphan the legacy downstream objects

Adds `generate.orphanDownstreamOnPolicyDelete: true` to **every** rule of the legacy policy. The flag is
mutable on 1.19, and adding it deletes nothing.

<!-- e2e: orphan-patch -->
```bash
n=$(kubectl --kubeconfig "$KC" get clusterpolicies.kyverno.io "$LEGACY" -o json | jq '.spec.rules | length')
ops=$(for i in $(seq 0 $((n-1))); do
  printf '{"op":"add","path":"/spec/rules/%d/generate/orphanDownstreamOnPolicyDelete","value":true},' "$i"
done | sed 's/,$//')
kubectl --kubeconfig "$KC" patch clusterpolicies.kyverno.io "$LEGACY" --type=json -p "[$ops]"
```

**Verify** (this block is the gate for step 2 and exits non-zero if any rule lacks the flag):

<!-- e2e: orphan-gate -->
```bash
bad=$(kubectl --kubeconfig "$KC" get clusterpolicies.kyverno.io "$LEGACY" -o json \
  | jq -r '.spec.rules[] | select((.generate.orphanDownstreamOnPolicyDelete // false) != true) | .name')
total=$(kubectl --kubeconfig "$KC" get clusterpolicies.kyverno.io "$LEGACY" -o json | jq '.spec.rules | length')
if [ -n "$bad" ] || [ "$total" -lt 1 ]; then echo "STOP: rules without orphanDownstreamOnPolicyDelete: ${bad:-<policy has no rules>}"; exit 1; fi
echo "orphan flag set on all $total rules"
```

Also re-run P3: the same objects with the same UIDs. **Stop point:** if the patch is rejected, or any rule
shows no flag, stop; nothing has changed. **Roll back:** a JSON `remove` of the same paths.

## Step 2: delete the legacy policy

Only after the gate in step 1 printed `orphan flag set on all N rules`.

<!-- e2e: delete-legacy -->
```bash
kubectl --kubeconfig "$KC" delete clusterpolicies.kyverno.io "$LEGACY"
```

**Verify:** P3 lists the same namespaces and objects with the **same UIDs**, and every tenant's data is
still there. Wait two minutes and check again (a deletion would be seen by then).

<!-- e2e: verify-orphaned -->
```bash
kubectl --kubeconfig "$KC" get clusterpolicies.kyverno.io "$LEGACY" 2>&1 | grep -q NotFound && echo "legacy policy gone"
kubectl --kubeconfig "$KC" get namespaces -l krateo.io/tenant=true \
  -o custom-columns=NAME:.metadata.name,UID:.metadata.uid,PHASE:.status.phase --no-headers
```

**Stop point:** a missing or `Terminating` tenant namespace here means the flag did not take. There is no
roll-back for a deleted namespace; this is why step 1's gate exists. From here until step 6, **new logins are not
onboarded**. **Roll back:** never re-apply the legacy policy.

## Step 3: roll authn (outside this page) and verify the identity keys

Roll authn to 0.61.0 or later with exact naming on (`exactUsernames.enabled`). Its startup backfill stamps the
identity keys on every existing `<user>-clientconfig`. With no policy live, the stamping creates nothing.

<!-- e2e: verify-identity-keys -->
```bash
# Classifies every legacy tenant namespace from the metadata of its session Secret (no Secret data is read), the way
# eligible_tenants selects (the groups annotation includes `tenants`), and from what authn's backfill can stamp:
#   OK          in the tenant group, keys human|<u>|<u>
#   MISSING     in the tenant group, provable (certificate annotations and a human strategy), keys not stamped: FAIL
#   MISMATCH    in the tenant group, stamped human, but username-label or username differs from the legacy tenant-user: FAIL
#   UNPROVABLE  in the tenant group, or groups unknown, with no certificate annotations or strategy `unknown`: not a failure
#   SKIP        stamped, not in the tenant group: not a failure
bad=0
for u in $(kubectl --kubeconfig "$KC" get namespaces -l krateo.io/tenant=true \
    -o jsonpath='{range .items[*]}{.metadata.labels.krateo\.io/tenant-user}{"\n"}{end}'); do
  g=$(kubectl --kubeconfig "$KC" -n krateo-system get secrets "$u-clientconfig" \
    -o jsonpath='{.metadata.annotations.authn\.krateo\.io/groups}' 2>/dev/null || true)
  m=$(kubectl --kubeconfig "$KC" -n krateo-system get secrets "$u-clientconfig" \
    -o jsonpath='{.metadata.labels.authn\.krateo\.io/principal}|{.metadata.labels.authn\.krateo\.io/username-label}|{.metadata.annotations.authn\.krateo\.io/username}|{.metadata.annotations.authn\.krateo\.io/strategy}|{.metadata.annotations.authn\.krateo\.io/certificate-not-before}|{.metadata.annotations.authn\.krateo\.io/certificate-not-after}' 2>/dev/null || true)
  IFS='|' read -r principal label name strategy nb na <<EOF
$m
EOF
  if [ -n "$g" ] && ! printf '%s\n' "$g" | grep -qxF tenants; then
    echo "SKIP $u: not a human tenant, stays orphaned"; continue
  fi
  if [ -n "$g" ] && [ "$principal" = human ] && [ "$label" = "$u" ] && [ "$name" = "$u" ]; then continue; fi
  if [ -n "$g" ] && [ "$principal" = human ]; then
    echo "MISMATCH $u: stamped username-label '$label' differs from the legacy tenant-user '$u' (username '$name'); stop, the backfill never overwrites, decide explicitly"; bad=1; continue
  fi
  case "$strategy" in oidc|ldap|oauth|basic) provable=1;; *) provable=0;; esac
  if [ -n "$g" ] && [ "$provable" = 1 ] && [ -n "$nb" ] && [ -n "$na" ]; then
    echo "MISSING identity keys on $u-clientconfig (got '$principal|$label|$name')"; bad=1; continue
  fi
  echo "UNPROVABLE $u: authn cannot prove this identity; it stays an orphaned legacy tenant (namespace, data and access unchanged) until an admin claims it"
done
[ "$bad" = 0 ] && echo "identity keys present on every provable human legacy tenant's session Secret"
exit $bad
```

**Stop point:** the block prints one class per tenant. `MISSING` (provable, in the `tenants` group, keys not stamped: the authn roll did not happen or did not run) and `MISMATCH` (stamped, but the label authn took from the certificate differs from the legacy `krateo.io/tenant-user`: stop, the backfill never overwrites, decide explicitly) fail the block and are a stop point. `UNPROVABLE` (in the group, or its groups unknown, with no certificate annotations, or strategy `unknown`) and `SKIP` (not in the tenant group) are not failures: those tenants stay orphaned legacy tenants, with namespace, data, access and their four legacy objects unchanged, because steps 4 and 5 act only on what `eligible_tenants` selects. **Roll back:** authn's own rollback. Do not touch the policy.

## Step 4: annotate each legacy human tenant namespace

The new policy renders nothing for an existing namespace whose annotation `krateo.io/tenant-username` is not
the username it is generating for (the "never squats" guard). Legacy namespaces have no such annotation, so
without this step the new policy leaves them alone and **does not regenerate their objects**. The annotation
is added only to tenants for whom `eligible_tenants` printed a username.

<!-- e2e: annotate-namespaces -->
```bash
for u in $(eligible_tenants); do
  kubectl --kubeconfig "$KC" annotate namespaces "tenant-$u" --overwrite "krateo.io/tenant-username=$u"
done
```

**Verify:** each eligible namespace shows the annotation, and its RoleBinding subject is the same user:

<!-- e2e: verify-annotated -->
```bash
for u in $(eligible_tenants); do
  a=$(kubectl --kubeconfig "$KC" get namespaces "tenant-$u" -o jsonpath='{.metadata.annotations.krateo\.io/tenant-username}')
  s=$(kubectl --kubeconfig "$KC" -n "tenant-$u" get rolebindings.rbac.authorization.k8s.io tenant-composition-rolebinding -o jsonpath='{.subjects[0].name}')
  echo "tenant-$u annotation=$a binding-subject=$s"
  [ "$a" = "$u" ] && [ "$s" = "$u" ] || { echo "STOP: tenant-$u"; exit 1; }
done
```

**Roll back:** `kubectl annotate namespaces tenant-<u> krateo.io/tenant-username-`.

This step, and its roll back, run before the chart is installed (step 6 of the runbook). Once the chart is installed, the owner's name on an existing namespace is changed only by the onboarding policy: an administrator's own account is refused unless it is listed in `accountMarks.writers` for the length of the step.

## Step 5: delete each eligible tenant's four namespaced objects

Kyverno has no in-place ownership transfer. A GeneratingPolicy skips an existing object it did not
generate, and Kyverno rejects anyone else setting its generate labels. So the Role, RoleBinding, LimitRange
and ResourceQuota are deleted and regenerated by the new policy in step 6. **The namespace is never deleted
and nothing in it is touched.** Prepare the step 6 command first, so the gap below is as short as it can be.

<!-- e2e: delete-objects -->
```bash
for u in $(eligible_tenants); do
  kubectl --kubeconfig "$KC" -n "tenant-$u" delete \
    roles.rbac.authorization.k8s.io/tenant-composition-role \
    rolebindings.rbac.authorization.k8s.io/tenant-composition-rolebinding \
    limitranges/tenant-default-requests \
    resourcequotas/tenant-quota --ignore-not-found
done
```

**Stop point:** none of the four deletes touches a namespace, but from now until step 6 completes the
tenants have no composition Role (the access gap). Go straight on to step 6.

## Step 6: install the tenant-onboarding chart

On the platform this is the installer roll: `features.tenantOnboarding: true` (default off, on purpose). That flag is
the only switch: the chart's `enabled` value is true at its defaults, and setting it to false fails the render. The
chart refuses to render while the legacy policy exists, so it cannot land before step 2.

<!-- not-run -->
```text
Installer CR: features.tenantOnboarding=true.
The installer owner runs the roll. The e2e runs the block below instead: the same chart at its defaults.
```

The chart's `generateExisting` regenerates the four objects of every tenant whose namespace carries
`krateo.io/tenant-username` and whose session Secret matches. If Kyverno rejects the policy because a grant
has not aggregated yet, wait 30 seconds and repeat; the command is idempotent.

<!-- e2e: enable-chart -->
```bash
# CHART_REF: oci://ghcr.io/krateo-blueprints/charts/tenant-onboarding (with CHART_VERSION set to the pinned
# version, 0.2.65 or later), or a local chart directory.
helm --kubeconfig "$KC" upgrade --install tenant-onboarding "$CHART_REF" ${CHART_VERSION:+--version "$CHART_VERSION"} \
  --namespace krateo-system --wait --timeout 3m
```

**Verify:**

<!-- e2e: verify-regenerated -->
```bash
kubectl --kubeconfig "$KC" get generatingpolicies.policies.kyverno.io "$NEWPOL" -o jsonpath='{.status.conditionStatus.ready}{"\n"}'
for u in $(eligible_tenants); do
  # the four objects, now generated by the new policy
  kubectl --kubeconfig "$KC" -n "tenant-$u" get roles.rbac.authorization.k8s.io,rolebindings.rbac.authorization.k8s.io,limitranges,resourcequotas \
    -l "generate.kyverno.io/policy-name=$NEWPOL" -o name
done
kubectl --kubeconfig "$KC" get namespaces -l krateo.io/tenant=true -o custom-columns=NAME:.metadata.name,UID:.metadata.uid --no-headers
```

Each eligible tenant has its four objects with the label `generate.kyverno.io/policy-name=krateo-tenant-onboarding`,
the namespace UIDs match the P3 record, and the policy reports ready. **Stop point:** objects missing after
a few minutes mean the policy skipped the tenant: check the annotation (step 4), the identity keys (step 3), and the
Kyverno background controller log. **Roll back:** never re-apply the legacy policy. Disabling the chart
deletes nothing (synchronize is off, objects are orphaned), and re-enabling re-manages them.

## The quota is raised

The migration changes the size of `tenant-quota`. The legacy policy generated `requests.cpu` 14, `requests.memory` 24Gi, `pods` 100,
`persistentvolumeclaims` 10. The chart generates `requests.cpu` 16, `requests.memory` 24Gi, `pods` 120, `persistentvolumeclaims` 10
(`resourceQuota.hard`; see [Base quota size](./tenant-onboarding.md#base-quota-size)). Because step 5 deletes the old quota and step 6
regenerates it, every migrated tenant ends at the chart's size, and a tenant still on the legacy policy keeps the old one. The e2e reads
the chart's size from its values, asserts the regenerated quota equals it, and asserts a tenant left on the legacy policy still has the
legacy size, so the raise is proven.

## Access gap

Each eligible tenant has no composition Role, RoleBinding, LimitRange or ResourceQuota from the delete in
step 5 until the policy has regenerated them in step 6. The e2e prints the measured gap
(`INFO access gap`): seconds on kind. Pods and compositions that already exist keep running (no namespace
object is touched); a request made by the user in this window is denied, and a new pod would be admitted without
the quota or LimitRange default. Run steps 5 and 6 back to back.

## Not run by the e2e

- Dropping the delete verbs from the hand-applied Kyverno ClusterRoles, once onboarding is confirmed on the live
  cluster (handover step 8 in [tenant-onboarding](./tenant-onboarding.md)).
- Tenants of service identities, or of admins, that the legacy policy created (every login became a tenant). The new
  policy neither regenerates nor removes them. Remove one only after its owner confirms it holds nothing.
- A legacy Secret whose name differs from its username (a dotted username under the old naming): such a tenant
  fails the canonical-name check in `eligible_tenants` and is skipped.
