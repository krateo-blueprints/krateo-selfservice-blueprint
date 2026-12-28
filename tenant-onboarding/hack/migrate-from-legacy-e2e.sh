#!/usr/bin/env bash
# End-to-end proof of the hand-over from the legacy ClusterPolicy tenant-namespace-on-login to the
# tenant-onboarding chart, on a disposable kind cluster with the Kyverno the platform runs
# (chart 3.9.2 = app v1.19.2). The steps are NOT written here: they are the command blocks of
# docs/tenant-onboarding-migration.md (marked <!-- e2e: id -->), extracted and executed verbatim, so the
# runbook and this proof cannot diverge. This script only builds the world around them and asserts.
#
#   MODE=migrate  the whole migration, with data, and every assertion (default)
#   MODE=control  the planted negative control: the same legacy-policy delete WITHOUT the orphan flag, which
#                 must delete the tenant namespaces. It proves the danger is real in this Kyverno version and
#                 that the migrate run's "namespaces survive" can fail. Run it on its own cluster.
#
#   KC=<kubeconfig of a disposable kind cluster> tenant-onboarding/hack/migrate-from-legacy-e2e.sh
#
# Needs kubectl, helm, jq. Refuses any cluster that is not a local kind cluster. Every kubectl and helm call
# names KC. It never reads a Secret's data: the trigger Secrets hold a dummy value, and only metadata is read.
#
# authn is not run. The trigger Secrets are written as authn 0.61.0 writes them with exact naming on
# (authn#140/#144): labels authn.krateo.io/principal and authn.krateo.io/username-label, annotations
# authn.krateo.io/username, authn.krateo.io/groups (one group per line) and authn.krateo.io/strategy.
# Logins from before authn wrote those keys are written bare and stamped in step 3, as authn's startup backfill does.
set -uo pipefail
MODE="${MODE:-migrate}"
KYVERNO_CHART="${KYVERNO_CHART:-3.9.2}"
: "${KC:?KC must point at the kubeconfig of a disposable kind cluster}"
here="$(cd "$(dirname "$0")/.." && pwd)"
RUNBOOK="$here/../docs/tenant-onboarding-migration.md"
FIX="$here/hack/migrate-e2e"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
export KC WORK
export HELM_CONFIG_HOME="$WORK/helm/config" HELM_CACHE_HOME="$WORK/helm/cache" HELM_DATA_HOME="$WORK/helm/data"
k() { kubectl --kubeconfig "$KC" "$@"; }
h() { helm --kubeconfig "$KC" "$@"; }

FAILS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
step() { echo; echo "== $* =="; }
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }

# Refuse anything but a local kind cluster.
ctx="$(k config current-context 2>/dev/null || true)"
server="$(k config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)"
case "$ctx" in kind-*) ;; *) echo "refusing: context '$ctx' is not a kind cluster"; exit 2;; esac
case "$server" in https://127.0.0.1:*|https://localhost:*|https://\[::1\]:*) ;; *) echo "refusing: API server '$server' is not local"; exit 2;; esac

# --- the runbook's blocks -------------------------------------------------------------------------------
block() { awk -v id="$1" '$0 == "<!-- e2e: " id " -->" {f=1; next} f==1 && /^```bash/ {f=2; next} f==2 && /^```/ {exit} f==2 {print}' "$RUNBOOK"; }
# Copy of the chart with its version placeholder filled in; what the runbook's CHART_REF points at here.
cp -R "$here" "$WORK/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$WORK/chart/Chart.yaml"; rm -rf "$WORK/chart/hack"
export CHART_REF="$WORK/chart"; unset CHART_VERSION
run_block() {  # run_block <id>: the runbook's lib + block, in a fresh shell, strict mode
  local code; code="$(block "$1")"
  [ -n "$code" ] || { echo "FAIL  runbook block '$1' not found in $RUNBOOK"; FAILS=$((FAILS+1)); return 99; }
  bash -euo pipefail -c "$(block lib)"$'\n'"$code"
}
run_block_show() { local out rc; out="$(run_block "$1" 2>&1)"; rc=$?; printf '%s\n' "$out" | sed 's/^/      | /'; return $rc; }

# --- the world ------------------------------------------------------------------------------------------
# secret_full <user> <principal> [groups]: a login as authn writes it with exact naming on.
secret_full() {
  local g=""
  [ -n "${3:-}" ] && g="$(printf '    authn.krateo.io/groups: |-\n%s\n' "$(printf '%s\n' "$3" | sed 's/^/      /')")"
  k create -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: $1-clientconfig
  namespace: krateo-system
  labels:
    authn.krateo.io/principal: $2
    authn.krateo.io/username-label: $1
  annotations:
    authn.krateo.io/username: $1
    authn.krateo.io/strategy: basic
$g
stringData:
  kubeconfig: e2e-placeholder-not-a-credential
EOF
}
secret_bare() { k -n krateo-system create secret generic "$1-clientconfig" --from-literal=kubeconfig=e2e-placeholder-not-a-credential >/dev/null; }
# stamp <user> <principal> <groups>: what authn's startup backfill does to an existing Secret.
stamp() {
  k -n krateo-system label secrets "$1-clientconfig" --overwrite "authn.krateo.io/principal=$2" "authn.krateo.io/username-label=$1" >/dev/null
  k -n krateo-system annotate secrets "$1-clientconfig" --overwrite "authn.krateo.io/username=$1" "authn.krateo.io/strategy=${4:-basic}" \
    "authn.krateo.io/groups=$3" >/dev/null
}
# provable <user> <groups>: what a login that authn CAN prove carries before the backfill: groups, a human strategy and the
# certificate annotations, but not the identity keys.
provable() {
  k -n krateo-system annotate secrets "$1-clientconfig" --overwrite "authn.krateo.io/groups=$2" "authn.krateo.io/strategy=basic" \
    "authn.krateo.io/certificate-not-before=2026-01-01T00:00:00Z" "authn.krateo.io/certificate-not-after=2027-01-01T00:00:00Z" >/dev/null
}
touch_login() { k -n krateo-system annotate secrets "$1-clientconfig" --overwrite "e2e.touch=$RANDOM-$(date +%s)" >/dev/null; }
NL=$'\n'
uid() { k get "$@" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
nsuid() { uid namespaces "tenant-$1"; }
four() { k -n "tenant-$1" get roles.rbac.authorization.k8s.io/tenant-composition-role rolebindings.rbac.authorization.k8s.io/tenant-composition-rolebinding \
           limitranges/tenant-default-requests resourcequotas/tenant-quota -o name 2>/dev/null | wc -l | tr -d ' '; }
complete() { [ "$(four "$1")" = 4 ]; }
# What a tenant holds that must never change: namespace, ConfigMap, PVC.
snap() { { echo "Namespace $(nsuid "$1")"; echo "ConfigMap $(uid -n "tenant-$1" configmaps tenant-data)"; echo "PVC $(uid -n "tenant-$1" persistentvolumeclaims tenant-data)"; } ; }
gen() { k -n "tenant-$1" get roles.rbac.authorization.k8s.io,rolebindings.rbac.authorization.k8s.io,limitranges,resourcequotas -o json 2>/dev/null \
          | jq -r '.items[] | select(.metadata.name|test("^tenant-")) | "\(.kind)/\(.metadata.name) \(.metadata.uid)"' | sort; }
dump() {
  echo "---- diagnostics ----"
  k get clusterpolicies.kyverno.io,generatingpolicies.policies.kyverno.io 2>&1 | head -5
  k get generatingpolicies.policies.kyverno.io krateo-tenant-onboarding -o jsonpath='{.status.conditionStatus}{"\n"}' 2>&1 | head -3
  k get namespaces -l krateo.io/tenant=true --no-headers 2>&1 | head -20
  k -n kyverno logs deployments.apps/kyverno-background-controller --tail=40 2>&1 | cut -c1-300
}

step "1. Kyverno chart $KYVERNO_CHART and the legacy-era grants"
h upgrade --install kyverno kyverno --repo https://kyverno.github.io/kyverno --version "$KYVERNO_CHART" -n kyverno \
  --create-namespace --set admissionController.replicas=1 --wait --timeout 10m > "$WORK/kyverno.log" 2>&1 \
  && pass "kyverno chart $KYVERNO_CHART installed" || { fail "kyverno install"; tail -20 "$WORK/kyverno.log"; exit 1; }
# Kyverno serves, not only installed: the admission controller, its Service endpoint and the policy webhook (hack/wait-kyverno-ready.sh)
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/hack/wait-kyverno-ready.sh" kubectl --kubeconfig "$KC" || exit 1
k create namespace krateo-system >/dev/null
k apply -f "$FIX/legacy-rbac.yaml" >/dev/null && pass "hand-applied legacy-era ClusterRoles applied"
waitFor 90 sh -c "[ \"\$(kubectl --kubeconfig '$KC' auth can-i create namespaces --as system:serviceaccount:kyverno:kyverno-background-controller)\" = yes ]" \
  && pass "background controller can create namespaces" || fail "aggregated grants did not reach the background controller"

step "2. The world before the migration: legacy policy, two legacy tenants with data, two logins that predate it"
# Logins from before the legacy policy existed, as an admin and a service identity are on a real platform: the legacy
# policy (generateExisting: false) never onboarded them.
secret_bare zz-admin; secret_bare zz-svc
waitFor 120 sh -c "kubectl --kubeconfig '$KC' apply -f '$FIX/legacy-policy.yaml' >/dev/null 2>&1" && pass "legacy ClusterPolicy accepted" || fail "legacy policy rejected"
waitFor 180 sh -c "[ \"\$(kubectl --kubeconfig '$KC' get clusterpolicies.kyverno.io tenant-namespace-on-login -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' 2>/dev/null)\" = True ]" \
  && pass "legacy policy Ready" || fail "legacy policy not Ready"
# The webhook for a fresh policy is configured asynchronously: create the first login until the policy answers.
secret_bare zz-a; secret_bare zz-b; secret_bare zz-sa; secret_bare zz-up
for u in zz-a zz-b zz-sa zz-up; do
  waitFor 240 complete "$u" || { touch_login "$u"; waitFor 180 complete "$u"; } || fail "legacy policy did not onboard $u"
done
expect "$(four zz-a)/$(four zz-b)/$(four zz-sa)/$(four zz-up)" "4/4/4/4" "legacy policy onboarded zz-a, zz-b, the non-human zz-sa and the unprovable zz-up (namespace + 4 objects each)"
expect "$(k get namespaces tenant-zz-admin tenant-zz-svc -o name 2>/dev/null)" "" "logins older than the legacy policy have no tenant"
for u in zz-a zz-b; do
  k -n "tenant-$u" create configmap tenant-data --from-literal=owner="$u" --from-literal=note=precious >/dev/null
  k -n "tenant-$u" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: tenant-data}
spec: {accessModes: [ReadWriteOnce], resources: {requests: {storage: 1Mi}}}
EOF
done
for u in zz-a zz-b; do snap "$u" > "$WORK/$u.snap"; gen "$u" > "$WORK/$u.gen.before"; done
# zz-sa: a tenant namespace the legacy policy generated for a NON-human login (a service account). Only its namespace UID is tracked.
for u in zz-sa zz-up; do nsuid "$u" > "$WORK/$u.uid"; gen "$u" > "$WORK/$u.gen.before"; [ -n "$(cat "$WORK/$u.uid")" ] || fail "$u has no namespace UID"; done
expect "$(wc -l < "$WORK/zz-a.snap" | tr -d ' ')" "3" "recorded UIDs of namespace, ConfigMap and PVC"
for u in zz-a zz-b; do [ -n "$(sed -n 2p "$WORK/$u.snap" | cut -d' ' -f2)" ] && [ -n "$(sed -n 3p "$WORK/$u.snap" | cut -d' ' -f2)" ] || fail "$u has no ConfigMap/PVC UID"; done

step "2a. Pre-checks, as written in the runbook"
for id in precheck-versions precheck-legacy-policy precheck-legacy-objects precheck-rbac precheck-sessions; do
  echo "   -- $id"; run_block_show "$id" || fail "runbook pre-check $id failed"
done
n="$(k get namespaces,roles.rbac.authorization.k8s.io,rolebindings.rbac.authorization.k8s.io,limitranges,resourcequotas --all-namespaces \
      -l generate.kyverno.io/policy-name=tenant-namespace-on-login -o name | wc -l | tr -d ' ')"
expect "$n" "20" "pre-check P3 lists the legacy-generated objects by Kyverno's labels (4 x (namespace + 4))"
expect "$(k get clusterpolicies.kyverno.io tenant-namespace-on-login -o json | jq '[.spec.rules[].generate.orphanDownstreamOnPolicyDelete // false] | any')" "false" \
  "the legacy rules carry no orphan flag at the start"

if [ "$MODE" = control ]; then
  step "C. Planted negative control: delete the legacy policy WITHOUT the orphan flag"
  # The hazard behind the order of steps 3 and 4: authn's backfill UPDATEs an old login while the legacy policy is live.
  touch_login zz-admin
  waitFor 120 sh -c "kubectl --kubeconfig '$KC' get namespaces tenant-zz-admin" \
    && pass "hazard reproduced: an UPDATE of a pre-policy login mints a tenant while the legacy policy is live" \
    || fail "an UPDATE did not fire the legacy policy (the runbook's step order assumption is wrong)"
  if run_block_show orphan-gate; then fail "the orphan gate passed on a policy with no orphan flag (the gate cannot fail)"
  else pass "the step-1 gate REFUSES a policy without the orphan flag (exit non-zero)"; fi
  echo "   deleting the legacy policy anyway, as the runbook forbids:"
  run_block_show delete-legacy
  gone() { [ "$(nsuid "$1")" != "$(sed -n 1p "$WORK/$1.snap" | cut -d' ' -f2)" ]; }
  for u in zz-a zz-b; do
    waitFor 300 gone "$u" && pass "control: tenant-$u (UID $(sed -n 1p "$WORK/$u.snap" | cut -d' ' -f2)) was DELETED by deleting the policy without the orphan flag: the danger is real in chart $KYVERNO_CHART" \
      || fail "control: tenant-$u survived a policy delete with no orphan flag (the migrate run's survival assertions prove nothing)"
  done
  echo; [ "$FAILS" -gt 0 ] && { dump; echo "$FAILS check(s) failed"; exit 1; }
  echo "control passed"; exit 0
fi

step "3. The refusal guard: the chart will not render while the legacy policy exists"
out="$(run_block enable-chart 2>&1)"; rc=$?
if [ $rc -ne 0 ] && printf '%s' "$out" | grep -q 'tenant-namespace-on-login still exists'; then pass "helm install refused with the named message while the legacy policy exists"
else fail "chart installed or failed for another reason while the legacy policy exists (rc=$rc): $(printf '%s' "$out" | tail -3)"; fi
expect "$(h list -n krateo-system -q | grep -c '^tenant-onboarding$' || true)" "0" "the refused install left no release"

step "4. Step 1 and 2 of the runbook: orphan every legacy rule, gate, delete"
run_block_show orphan-patch && pass "orphanDownstreamOnPolicyDelete accepted on every legacy rule" || fail "orphan patch rejected"
run_block_show orphan-gate && pass "gate: every legacy rule carries the orphan flag" || fail "orphan gate failed after the patch"
sleep 20
for u in zz-a zz-b; do [ "$(snap "$u")" = "$(cat "$WORK/$u.snap")" ] && [ "$(gen "$u")" = "$(cat "$WORK/$u.gen.before")" ] \
  && pass "patching the flag changed nothing in tenant-$u (same UIDs)" || fail "tenant-$u changed when the orphan flag was patched"; done
run_block_show delete-legacy && pass "legacy policy deleted" || fail "legacy policy delete failed"
echo "   waiting 60 s: a deletion would be seen by then"; sleep 60
run_block_show verify-orphaned || true
for u in zz-a zz-b; do
  [ "$(snap "$u")" = "$(cat "$WORK/$u.snap")" ] && pass "tenant-$u namespace, ConfigMap and PVC kept (same UIDs) after the legacy policy was deleted" || fail "tenant-$u lost data when the legacy policy was deleted"
  [ "$(gen "$u")" = "$(cat "$WORK/$u.gen.before")" ] && pass "tenant-$u's four legacy objects kept (same UIDs)" || fail "tenant-$u's legacy objects changed"
  expect "$(k -n "tenant-$u" get configmaps tenant-data -o jsonpath='{.data.owner}/{.data.note}')" "$u/precious" "tenant-$u ConfigMap content intact"
done
echo "   INFO objects still labeled as generated by the legacy policy after the delete: $(k get namespaces,roles.rbac.authorization.k8s.io,rolebindings.rbac.authorization.k8s.io,limitranges,resourcequotas --all-namespaces -l generate.kyverno.io/policy-name=tenant-namespace-on-login -o name | wc -l | tr -d ' ')"

step "5. Step 3: authn's backfill stamps the identity keys, with no policy live"
# Before the backfill: zz-a and zz-b are provable humans (groups, a human strategy, certificate annotations) without the keys.
provable zz-a tenants; provable zz-b tenants
out="$(run_block verify-identity-keys 2>&1)"; rc=$?; printf '%s\n' "$out" | sed 's/^/      | /'
if [ $rc -ne 0 ] && printf '%s' "$out" | grep -q "MISSING identity keys on zz-a-clientconfig"; then pass "identity-keys check REFUSES a provable human whose Secret authn has not stamped yet (MISSING)"; else fail "identity-keys check passed or failed for another reason before the backfill (rc=$rc)"; fi
stamp zz-a human tenants; stamp zz-b human tenants; stamp zz-admin human admins; stamp zz-svc service krateo:services
# Non-human legacy tenant: stamped as a service account, groups without tenants.
stamp zz-sa service krateo:services
# Unprovable legacy tenant: in the tenant group, but authn cannot prove it (strategy unknown, no certificate annotations): no keys.
k -n krateo-system annotate secrets zz-up-clientconfig --overwrite "authn.krateo.io/groups=tenants" "authn.krateo.io/strategy=unknown" >/dev/null
sleep 20
out="$(run_block verify-identity-keys 2>&1)"; rc=$?; printf '%s\n' "$out" | sed 's/^/      | /'
[ $rc = 0 ] && pass "identity keys present on every provable human legacy tenant; the other classes are not failures" || fail "identity-keys check failed after the backfill"
printf '%s' "$out" | grep -qxF "SKIP zz-sa: not a human tenant, stays orphaned" && pass "class SKIP: the non-human tenant zz-sa" || fail "zz-sa was not reported as SKIP"
printf '%s' "$out" | grep -q "^UNPROVABLE zz-up: authn cannot prove this identity; it stays an orphaned legacy tenant" && pass "class UNPROVABLE: zz-up (in the group, strategy unknown, no certificate annotations)" || fail "zz-up was not reported as UNPROVABLE"
printf '%s' "$out" | grep -qE "(SKIP|UNPROVABLE|MISSING|MISMATCH) zz-(a|b)\b" && fail "a provable human tenant was classified as something other than OK" || pass "class OK: zz-a and zz-b print nothing"
# Planted controls (temporary tenant namespaces, no policy live): a provable human with no keys (MISSING), and a stamped human whose
# username-label, taken by authn from the certificate, differs from the legacy tenant-user (MISMATCH). Each must fail the check.
plant() {  # plant <user>: a tenant namespace and a Secret
  k create namespace "tenant-$1" >/dev/null && k label namespace "tenant-$1" krateo.io/tenant=true "krateo.io/tenant-user=$1" >/dev/null
  secret_bare "$1"; provable "$1" tenants
}
unplant() { k delete namespace "tenant-$1" >/dev/null; k -n krateo-system delete secret "$1-clientconfig" >/dev/null; waitFor 90 sh -c "! kubectl --kubeconfig '$KC' get namespace tenant-$1" || fail "planted namespace tenant-$1 did not go"; }
plant zz-nk
out="$(run_block verify-identity-keys 2>&1)"; rc=$?; printf '%s\n' "$out" | sed 's/^/      | /'
if [ $rc -ne 0 ] && printf '%s' "$out" | grep -q "MISSING identity keys on zz-nk-clientconfig"; then pass "control: a provable in-group human with no keys FAILS the check (MISSING)"; else fail "control MISSING: rc=$rc"; fi
unplant zz-nk
plant zz-mm
k -n krateo-system label secrets zz-mm-clientconfig "authn.krateo.io/principal=human" "authn.krateo.io/username-label=other-cn" >/dev/null
k -n krateo-system annotate secrets zz-mm-clientconfig "authn.krateo.io/username=other-cn" >/dev/null
out="$(run_block verify-identity-keys 2>&1)"; rc=$?; printf '%s\n' "$out" | sed 's/^/      | /'
if [ $rc -ne 0 ] && printf '%s' "$out" | grep -q "MISMATCH zz-mm: stamped username-label 'other-cn' differs from the legacy tenant-user 'zz-mm'"; then pass "control: a stamped human whose label differs from the legacy tenant-user FAILS the check (MISMATCH)"; else fail "control MISMATCH: rc=$rc"; fi
unplant zz-mm
expect "$(k get namespaces tenant-zz-admin tenant-zz-svc -o name 2>/dev/null)" "" "the backfill with no policy live creates nothing"
for u in zz-sa zz-up; do expect "$(nsuid "$u")" "$(cat "$WORK/$u.uid")" "tenant-$u namespace is untouched by the backfill (same UID)"; done

step "6. Steps 4 and 5: annotate the legacy tenants, delete their four objects"
expect "$(bash -euo pipefail -c "$(block lib)"$'\n'eligible_tenants 2>/dev/null | tr '\n' ' ')" "zz-a zz-b " "eligible_tenants selects exactly the two legacy human tenants"
run_block_show annotate-namespaces && pass "annotate step ran" || fail "annotate-namespaces failed"
run_block_show verify-annotated && pass "namespaces annotated, bindings name the same user" || fail "verify-annotated failed"
for u in zz-a zz-b; do expect "$(k get namespaces "tenant-$u" -o jsonpath='{.metadata.annotations.krateo\.io/tenant-username}')" "$u" "tenant-$u carries krateo.io/tenant-username"; done
GAP0=$(date +%s)
run_block_show delete-objects && pass "four objects deleted per tenant" || fail "delete-objects failed"
expect "$(four zz-a)/$(four zz-b)" "0/0" "tenants have no composition Role, binding, LimitRange or quota during the gap"
for u in zz-a zz-b; do expect "$(nsuid "$u")" "$(sed -n 1p "$WORK/$u.snap" | cut -d' ' -f2)" "tenant-$u namespace kept (same UID) through the delete"; done
for u in zz-sa zz-up; do
  expect "$(nsuid "$u")/$(four "$u")" "$(cat "$WORK/$u.uid")/4" "tenant-$u (SKIP / UNPROVABLE) keeps its namespace (same UID) and its four legacy objects through steps 4 and 5: never annotated, never deleted"
  expect "$(k get namespaces "tenant-$u" -o jsonpath='{.metadata.annotations.krateo\.io/tenant-username}')" "" "tenant-$u was not annotated by step 4"
done

step "7. Step 6: enable the chart"
enable() { local i out rc
  for i in 1 2 3 4 5 6 7 8; do
    out="$(run_block enable-chart 2>&1)"; rc=$?; printf '%s\n' "$out" | tail -4 | sed 's/^/      | /'
    [ $rc = 0 ] && return 0
    printf '%s' "$out" | grep -qiE 'forbidden|permission|rbac|cannot|missing|not ready|timed out' || return $rc
    echo "   (grants not aggregated yet? retrying in 30 s, attempt $i)"; h uninstall tenant-onboarding -n krateo-system >/dev/null 2>&1 || true; sleep 30
  done; return 1; }
enable && pass "tenant-onboarding chart installed" || { fail "tenant-onboarding chart did not install"; dump; }
waitFor 120 sh -c "[ \"\$(kubectl --kubeconfig '$KC' get generatingpolicies.policies.kyverno.io krateo-tenant-onboarding -o jsonpath='{.status.conditionStatus.ready}')\" = true ]" \
  && pass "GeneratingPolicy krateo-tenant-onboarding ready" || fail "GeneratingPolicy not ready"
for u in zz-a zz-b; do waitFor 240 complete "$u" && pass "tenant-$u: four objects regenerated" || fail "tenant-$u not regenerated"; done
echo "   INFO access gap (delete -> all four objects back, incl. chart install): $(( $(date +%s) - GAP0 )) s"
run_block_show verify-regenerated || true

step "8. What the migrated tenants look like"
for u in zz-a zz-b; do
  expect "$(nsuid "$u")" "$(sed -n 1p "$WORK/$u.snap" | cut -d' ' -f2)" "tenant-$u namespace kept (same UID)"
  expect "$(uid -n "tenant-$u" configmaps tenant-data)" "$(sed -n 2p "$WORK/$u.snap" | cut -d' ' -f2)" "tenant-$u ConfigMap kept (same UID)"
  expect "$(uid -n "tenant-$u" persistentvolumeclaims tenant-data)" "$(sed -n 3p "$WORK/$u.snap" | cut -d' ' -f2)" "tenant-$u PVC kept (same UID)"
  expect "$(k -n "tenant-$u" get configmaps tenant-data -o jsonpath='{.data.owner}/{.data.note}')" "$u/precious" "tenant-$u ConfigMap content intact"
  expect "$(k -n "tenant-$u" get roles.rbac.authorization.k8s.io,rolebindings.rbac.authorization.k8s.io,limitranges,resourcequotas -l generate.kyverno.io/policy-name=krateo-tenant-onboarding -o name | wc -l | tr -d ' ')" "4" \
    "tenant-$u's four objects are now managed by krateo-tenant-onboarding"
  expect "$(gen "$u" | cut -d' ' -f2 | sort | comm -12 - <(cut -d' ' -f2 "$WORK/$u.gen.before" | sort) | wc -l | tr -d ' ')" "0" "tenant-$u's four objects are new objects (regenerated, none kept)"
  expect "$(k get namespaces "tenant-$u" -o jsonpath='{.metadata.labels.krateo\.io/tenant}/{.metadata.labels.krateo\.io/tenant-user}')" "true/$u" "tenant-$u keeps its legacy labels"
  expect "$(k -n "tenant-$u" get rolebindings.rbac.authorization.k8s.io tenant-composition-rolebinding -o jsonpath='{.subjects[0].kind}:{.subjects[0].name}')" "User:$u" "tenant-$u binding is for User:$u"
done
quota() { k -n "$1" get resourcequotas tenant-quota -o jsonpath='{.spec.hard.requests\.cpu}/{.spec.hard.requests\.memory}/{.spec.hard.pods}/{.spec.hard.persistentvolumeclaims}'; }
# The chart's size is read from the chart's own values, not written here. tenant-zz-sa is still on the legacy policy, so its quota is the legacy size.
chart_quota="$(helm show values "$WORK/chart" | python3 -c 'import sys,yaml; v=yaml.safe_load(sys.stdin)["resourceQuota"]; h=v["hard"]; r=v["etcdSurge"]["reserve"]; u={"Ki":1024,"Mi":1024**2,"Gi":1024**3}; b=lambda q: int(q[:-2])*u[q[-2:]]; m=lambda q: int(q[:-1]) if q.endswith("m") else int(q)*1000; print("/".join([str(m(h["requests.cpu"])+m(r["cpu"]))+"m", str(b(h["requests.memory"])+b(r["memory"])), str(int(h["pods"])+1), str(h["persistentvolumeclaims"])]))')"
expect "$(quota tenant-zz-a)" "$chart_quota" "regenerated quota is the chart's values ($chart_quota)"
expect "$(quota tenant-zz-sa)" "14/24Gi/100/10" "control: a tenant still on the legacy policy keeps the legacy quota"
[ "$(quota tenant-zz-a)" != "$(quota tenant-zz-sa)" ] && pass "the migration RAISED the quota: legacy $(quota tenant-zz-sa) -> chart $(quota tenant-zz-a)" || fail "the regenerated quota is not different from the legacy one"
expect "$(k -n tenant-zz-a get limitranges tenant-default-requests -o jsonpath='{.spec.limits[0].defaultRequest.cpu}/{.spec.limits[0].defaultRequest.memory}')" "50m/64Mi" "regenerated LimitRange default request"
echo "   INFO Role rules, legacy -> chart: $(jq '.rules|length' < <(k -n tenant-zz-a get roles.rbac.authorization.k8s.io tenant-composition-role -o json)) rules now (the chart adds the service-desk rules)"

for u in zz-sa zz-up; do
  expect "$(nsuid "$u")" "$(cat "$WORK/$u.uid")" "tenant-$u namespace kept (same UID) after the chart is enabled"
  [ "$(gen "$u")" = "$(cat "$WORK/$u.gen.before")" ] && pass "tenant-$u's four objects are the legacy ones (same UIDs): the new policy did not regenerate them" || fail "the new policy touched tenant-$u"
done

step "9. Who gets onboarded now"
secret_full zz-c human "Sales, EMEA${NL}tenants"
secret_full zz-d human "tenants"
secret_full zz-admin2 human "admins"
secret_full zz-svc2 service "krateo:services"
secret_full zz-both human "admins${NL}krateo:services"
secret_full zz-nogroups human ""
waitFor 240 complete zz-c && pass "NEW login with groups 'Sales, EMEA' + tenants is onboarded (newline split)" || fail "zz-c not onboarded"
waitFor 240 complete zz-d && pass "NEW login with group tenants is onboarded" || fail "zz-d not onboarded"
expect "$(k get namespaces tenant-zz-c -o jsonpath='{.metadata.annotations.krateo\.io/tenant-username}/{.metadata.labels.krateo\.io/tenant}')" "zz-c/true" "new tenant carries krateo.io/tenant-username and krateo.io/tenant"
sleep 30
for u in zz-admin2 zz-svc2 zz-both zz-nogroups zz-admin zz-svc; do
  expect "$(k get namespaces "tenant-$u" -o name 2>/dev/null)" "" "no tenant for $u (admin / service / no groups)"
done

step "9b. Composition kinds: a tenant writes the allow-list only, and an existing tenant's Role is updated in place"
# Two fixture composition CRDs in composition.krateo.io: selfservicekrateoes (on the chart's default allow-list, the one
# kind tenants create on the parent) and fixturewidgets (a kind an admin registers that is NOT on it). Real API
# requests as the tenant user (impersonation), not only access reviews: the second must be refused by RBAC.
for spec in "selfservicekrateoes:SelfserviceKrateo:selfservicekrateo" "fixturewidgets:FixtureWidget:fixturewidget"; do
  IFS=: read -r plural kind singular <<<"$spec"
  k apply -f - >/dev/null <<EOF2
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: $plural.composition.krateo.io
spec:
  group: composition.krateo.io
  scope: Namespaced
  names: {plural: $plural, singular: $singular, kind: $kind, listKind: ${kind}List}
  versions:
    - name: v1
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          x-kubernetes-preserve-unknown-fields: true
EOF2
done
waitFor 60 sh -c "kubectl --kubeconfig '$KC' get crd selfservicekrateoes.composition.krateo.io fixturewidgets.composition.krateo.io -o jsonpath='{.items[*].status.conditions[?(@.type==\"Established\")].status}' | grep -q 'True True'" \
  && pass "fixture composition CRDs established" || fail "fixture composition CRDs not established"
cr() { printf 'apiVersion: composition.krateo.io/v1\nkind: %s\nmetadata:\n  name: %s\n  namespace: tenant-zz-c\nspec: {}\n' "$1" "$2"; }
can() { k auth can-i "$1" "$2.composition.krateo.io" -n tenant-zz-c --as zz-c 2>/dev/null; }
for v in create update patch delete; do expect "$(can $v selfservicekrateoes)" "yes" "tenant zz-c may $v selfservicekrateoes (the default allow-list)"; done
for v in create update patch delete deletecollection; do expect "$(can $v fixturewidgets)" "no" "tenant zz-c may NOT $v fixturewidgets (not on the allow-list)"; done
for v in get list watch; do expect "$(can $v fixturewidgets)" "yes" "tenant zz-c may still $v any composition kind"; done
cr SelfserviceKrateo mine | k --as zz-c create -f - >/dev/null 2>"$WORK/c1.err" \
  && pass "tenant zz-c created a SelfserviceKrateo in its namespace" || { fail "tenant zz-c could not create a SelfserviceKrateo"; cat "$WORK/c1.err"; }
cr FixtureWidget other | k --as zz-c create -f - >/dev/null 2>"$WORK/c2.err" \
  && fail "tenant zz-c created a FixtureWidget: the allow-list did not hold" \
  || { grep -q "forbidden" "$WORK/c2.err" && pass "tenant zz-c is FORBIDDEN to create a FixtureWidget" || { fail "FixtureWidget create failed, but not as forbidden"; cat "$WORK/c2.err"; }; }
# An existing tenant on the old wildcard Role: put it back by hand, sign in again, and the same Role object is rewritten.
role_uid="$(uid -n tenant-zz-c roles.rbac.authorization.k8s.io tenant-composition-role)"
k -n tenant-zz-c patch roles.rbac.authorization.k8s.io tenant-composition-role --type=json \
  -p '[{"op":"replace","path":"/rules/0/verbs","value":["create","get","list","watch","delete","update","patch"]}]' >/dev/null
expect "$(can create fixturewidgets)" "yes" "control: with the old wildcard Role a tenant CAN create a FixtureWidget (the test can fail)"
touch_login zz-c
waitFor 180 sh -c "[ \"\$(kubectl --kubeconfig '$KC' auth can-i create fixturewidgets.composition.krateo.io -n tenant-zz-c --as zz-c)\" = no ]" \
  && pass "an existing tenant's wildcard Role was narrowed on its next sign-in" || fail "the wildcard Role was not narrowed"
expect "$(uid -n tenant-zz-c roles.rbac.authorization.k8s.io tenant-composition-role)" "$role_uid" "the Role was updated in place (same UID), not recreated"
expect "$(can create selfservicekrateoes)" "yes" "after the update the tenant still creates selfservicekrateoes"

step "9c. Audit records: a tenant reads its own namespace's audit rows, and no other namespace's"
# The platform's audit views include a namespace's rows only if the caller may list auditrecords.audit.krateo.io there
# (one access review per caller). A fixture CRD stands in for the audit store's, so the check is a real API object.
k apply -f - >/dev/null <<'EOF2'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: auditrecords.audit.krateo.io
spec:
  group: audit.krateo.io
  scope: Namespaced
  names: {plural: auditrecords, singular: auditrecord, kind: AuditRecord, listKind: AuditRecordList}
  versions:
    - name: v1
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          x-kubernetes-preserve-unknown-fields: true
EOF2
waitFor 60 sh -c "kubectl --kubeconfig '$KC' get crd auditrecords.audit.krateo.io -o jsonpath='{.status.conditions[?(@.type==\"Established\")].status}' | grep -q True" \
  && pass "fixture auditrecords CRD established" || fail "fixture auditrecords CRD not established"
audit() { k auth can-i "$1" auditrecords.audit.krateo.io -n "$2" --as zz-c 2>/dev/null; }
for v in get list; do expect "$(audit $v tenant-zz-c)" "yes" "tenant zz-c may $v auditrecords in its own namespace"; done
for ns in tenant-zz-d krateo-system; do
  for v in get list; do expect "$(audit $v $ns)" "no" "tenant zz-c may NOT $v auditrecords in $ns"; done
done
for v in watch create update patch delete; do expect "$(audit $v tenant-zz-c)" "no" "tenant zz-c may NOT $v auditrecords in its own namespace (read-only: get, list)"; done

step "10. Self-heal"
# synchronize is off by design: a deleted object comes back on the user's next sign-in (an UPDATE of the session
# Secret) or the next background scan, not instantly. The sign-in is what this asserts.
for u in zz-a zz-c; do
  k -n "tenant-$u" delete roles.rbac.authorization.k8s.io tenant-composition-role >/dev/null
  touch_login "$u"
  waitFor 180 sh -c "kubectl --kubeconfig '$KC' -n tenant-$u get roles.rbac.authorization.k8s.io tenant-composition-role" \
    && pass "tenant-$u: a deleted Role comes back on the next sign-in" || fail "tenant-$u: deleted Role not recreated"
done
expect "$(k -n tenant-zz-a get roles.rbac.authorization.k8s.io tenant-composition-role -o jsonpath='{.metadata.labels.generate\.kyverno\.io/policy-name}')" "krateo-tenant-onboarding" "the recreated Role is managed by the new policy"
k -n tenant-zz-b delete resourcequotas tenant-quota >/dev/null; touch_login zz-b
waitFor 180 sh -c "kubectl --kubeconfig '$KC' -n tenant-zz-b get resourcequotas tenant-quota" && pass "a migrated tenant's deleted quota comes back" || fail "migrated tenant's quota not recreated"

step "11. Deleting the new policy keeps every tenant"
for u in zz-a zz-b zz-c zz-d; do { snap "$u"; gen "$u"; } > "$WORK/$u.pre"; done
for u in zz-sa zz-up; do nsuid "$u" > "$WORK/$u.pre"; done
k delete generatingpolicies.policies.kyverno.io krateo-tenant-onboarding >/dev/null
sleep 45
ok=1; for u in zz-a zz-b zz-c zz-d; do [ "$({ snap "$u"; gen "$u"; })" = "$(cat "$WORK/$u.pre")" ] || ok=0; done
for u in zz-sa zz-up; do [ "$(nsuid "$u")" = "$(cat "$WORK/$u.pre")" ] || ok=0; done
[ $ok = 1 ] && pass "policy deleted: four tenants and the non-human one intact (namespaces, data, objects), same UIDs" || fail "a tenant changed after the new policy was deleted"

echo
[ "$FAILS" -gt 0 ] && { dump; echo "$FAILS check(s) failed"; exit 1; }
echo "all tenant-onboarding migration checks passed"
