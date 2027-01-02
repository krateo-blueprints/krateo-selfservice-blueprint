#!/usr/bin/env bash
# Live test of the trial rules ConfigMap (templates/onboarding.yaml) on a throw-away kind cluster. Run by
# .github/workflows/trial-reaper-onboarding.yaml. The cluster lives and dies inside this script (create, test, delete by exact name, trap);
# it writes only its own kubeconfig, every kubectl/helm call names it, and it never reads a Secret's content (it reads metadata only).
# Needs kind, kubectl, helm, docker, python3 on PATH. Env: KIND_NODE_IMAGE (default pinned by digest).
#
# Real here: Helm's lookup against the API server, the chart's guard, the reaper Deployment running the chart's own scripts, a real
# namespace deletion, and the selfservice-krateo chart rendered with helm's server-side lookup (what a composition's reconcile does).
# A stand-in: the SelfserviceKrateo CRD (an empty schema), because the reaper lists it.
#
#   1  fresh install on an empty platform, no consent needed: the ConfigMap holds the two values and survives an uninstall
#   2  a trial tenant and a standard tenant: selfservice-krateo shows the SAME plan and end the reaper enforces
#   3  the trial tenant expires after the short length and goes; the standard tenant stays; the ledger records the user
#   4  preview: the reaper's read-only pass names the tenant that a shorter length would end, and every object keeps its resourceVersion
#   5  the guard on a live cluster: a shorter length is refused without consent, with a stale consent, and applied with its own consent
#   6  a ConfigMap Helm did not make: other values refused and untouched; the same values left alone; deleted, the next render creates ours
set -euo pipefail
here="$(cd "$(dirname "$0")/../.." && pwd)"
root="$(cd "$here/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
cluster="onboarding-e2e-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
NS=krateo-system
dump() { echo "::group::reaper log"; K -n "$NS" logs deploy/trial-reaper --tail=120 2>&1 || true; echo "::endgroup::"
         echo "::group::tenant-onboarding"; K -n "$NS" get cm tenant-onboarding -o yaml 2>&1 || true; echo "::endgroup::"; }
cleanup() { rc=$?; [ "$rc" = 0 ] || dump; kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; exit "$rc"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
fail() { echo "FAIL: $*"; exit 1; }
pass() { echo "PASS: $*"; }
wait_for() { local t=$1; shift; local i; for i in $(seq 1 "$t"); do if eval "$*" >/dev/null 2>&1; then return 0; fi; sleep 2; done; fail "timed out: $*"; }
cmdata() { K -n "$NS" get cm tenant-onboarding -o jsonpath="{.data['$1']}"; }
rv() { K -n "$NS" get cm tenant-onboarding -o jsonpath='{.metadata.resourceVersion}'; }
# every object the reaper could write: namespaces, and the ConfigMaps and Secrets of the platform namespace. Names and resourceVersions only.
snapshot() { { K get ns -o jsonpath='{range .items[*]}ns/{.metadata.name}={.metadata.resourceVersion}{"\n"}{end}'
               K -n "$NS" get cm -o jsonpath='{range .items[*]}cm/{.metadata.name}={.metadata.resourceVersion}{"\n"}{end}'
               K -n "$NS" get secret -o jsonpath='{range .items[*]}secret/{.metadata.name}={.metadata.resourceVersion}{"\n"}{end}'; } | sort; }

cp -R "$here" "$work/reaper"; cp -R "$root/chart" "$work/chart"; cp -R "$root/child-platform-profile" "$work/profile"; cp -R "$root/child-platform-profile-crd" "$work/profile-crd"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/reaper/Chart.yaml" "$work/chart/Chart.yaml" "$work/profile/Chart.yaml" "$work/profile-crd/Chart.yaml"
RV="$work/reaper/ci/render-values.yaml"
REAPER=(--set reloginPolicy.enabled=false --set creditSync.enabled=false --set intervalSeconds=10)
install() { H upgrade --install trial-reaper "$work/reaper" -n "$NS" -f "$RV" "${REAPER[@]}" "$@"; }

# offline: the two values are required
if H template trial-reaper "$work/reaper" "${REAPER[@]}" >/dev/null 2>"$work/err"; then fail "the chart rendered without trial.defaultPlan and trial.durationHours"; fi
grep -q "defaultPlan" "$work/err" || fail "the refusal does not name defaultPlan: $(head -c 300 "$work/err")"
pass "offline: no default for the trial rules, the render refuses and names them"

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
K create namespace "$NS" >/dev/null
K apply -f - >/dev/null <<'YAML'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: selfservicekrateoes.composition.krateo.io}
spec:
  group: composition.krateo.io
  names: {kind: SelfserviceKrateo, plural: selfservicekrateoes, singular: selfservicekrateo}
  scope: Namespaced
  versions:
    - name: v1
      served: true
      storage: true
      schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}
YAML
# the selfservice chart reads platform-wide settings from the default ChildPlatformProfile (a lookup)
H template profile-crd "$work/profile-crd" | K apply -f - >/dev/null
K wait --for=condition=Established crd/childplatformprofiles.selfservice.krateo.io --timeout=60s >/dev/null
H template profile "$work/profile" -s templates/profile.yaml | K apply -f - >/dev/null

echo "== 1 fresh install on an empty platform (no tenant namespace): no consent needed"
install --set dryRun=false --set-json trial.durationHours=0.05 --set trial.defaultPlan=trial --wait --timeout 5m >/dev/null || fail "the fresh install on an empty platform was refused"
[ "$(cmdata default-llm-plan)" = trial ] && [ "$(cmdata trial-duration-hours)" = 0.05 ] || fail "the ConfigMap data is $(K -n $NS get cm tenant-onboarding -o jsonpath='{.data}')"
[ "$(K -n $NS get cm tenant-onboarding -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}')" = trial-reaper ] || fail "the ConfigMap is not owned by the release"
pass "1: the ConfigMap holds default-llm-plan=trial and trial-duration-hours=0.05, owned by the release"

echo "== 2 a trial tenant and a standard tenant: both charts see the same values"
K create namespace tenant-trial-x >/dev/null; K label namespace tenant-trial-x krateo.io/tenant=true krateo.io/tenant-user=trialx >/dev/null
# their sessions, as authn records them (no data): only a user proven to be a person is torn down
person() { K -n "$NS" create secret generic "$1-clientconfig" >/dev/null; K -n "$NS" annotate secret "$1-clientconfig" authn.krateo.io/strategy=oidc authn.krateo.io/username="$1" authn.krateo.io/groups=tenants authn.krateo.io/claim="[\"oidc\",\"https://idp\",\"$1\"]" >/dev/null; }
person trialx; person stdx; person trialy
K create namespace tenant-std-x >/dev/null; K label namespace tenant-std-x krateo.io/tenant=true krateo.io/tenant-user=stdx >/dev/null
K annotate namespace tenant-std-x llm.krateo.io/plan=standard >/dev/null
render() { H template "$1" "$work/chart" --dry-run=server -n "tenant-$2" --set instanceName="$1" --set childAdmin.username=a; }
created="$(K get ns tenant-trial-x -o jsonpath='{.metadata.creationTimestamp}')"
want="$(python3 -I -c 'import sys,datetime as d; t=d.datetime.strptime(sys.argv[1],"%Y-%m-%dT%H:%M:%SZ"); print((t+d.timedelta(hours=float(sys.argv[2]))).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$created" 0.05)"
render trialx trial-x > "$work/trialx.yaml" || fail "the selfservice chart did not render against the live cluster"
got="$(python3 -I -c 'import sys,yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d.get("kind")=="ConfigMap" and d["metadata"]["name"]=="trialx-trial-info": print(d["data"]["expiresAt"],d["data"]["plan"])' "$work/trialx.yaml")"
[ "$got" = "$want trial" ] || fail "selfservice-krateo shows '$got', the rules say '$want trial'"
render stdx std-x > "$work/stdx.yaml" || fail "the selfservice chart did not render the standard tenant"
if grep -q 'name: stdx-trial-info' "$work/stdx.yaml"; then fail "a standard tenant got a trial countdown"; fi
pass "2: selfservice-krateo shows the trial end $want and plan trial for the trial tenant, and no countdown for the standard tenant"

echo "== 3 the trial tenant expires after its short length, the standard tenant stays"
wait_for 150 '! K get ns tenant-trial-x'
K get ns tenant-std-x >/dev/null || fail "the standard tenant was torn down"
[ -n "$(K -n $NS get cm trial-ledger -o jsonpath='{.data.trialx}' 2>/dev/null)" ] || fail "the expired user is not in the ledger"
[ -z "$(K -n $NS get cm trial-ledger -o jsonpath='{.data.stdx}' 2>/dev/null)" ] || fail "the standard user is in the ledger"
pass "3: tenant-trial-x was torn down and ledgered; tenant-std-x stayed"

echo "== 4 preview: read-only, names who a shorter length would end"
K create namespace tenant-trial-y >/dev/null; K label namespace tenant-trial-y krateo.io/tenant=true krateo.io/tenant-user=trialy >/dev/null
# a machine identity's tenant namespace: the chart's count includes it (the guard stays on whatever the trial timing is), the reaper never ends it
K create namespace tenant-machine-z >/dev/null; K label namespace tenant-machine-z krateo.io/tenant=true krateo.io/tenant-user=machinez >/dev/null
K -n "$NS" create secret generic machinez-clientconfig >/dev/null; K -n "$NS" annotate secret machinez-clientconfig authn.krateo.io/strategy=serviceaccount >/dev/null
sleep 12
before="$(snapshot)"
K -n "$NS" exec deploy/trial-reaper -- env ONESHOT=1 DRY_RUN=1 TRIAL_PREVIEW_HOURS=0.0001 bash /scripts/trial-reaper.sh >"$work/preview.out" 2>&1 || { cat "$work/preview.out"; fail "the preview failed"; }
grep -q 'PREVIEW: tenant-onboarding is replaced' "$work/preview.out" || fail "no preview header"
grep -q 'ns/tenant-trial-y: EXPIRED .*DRY_RUN (would tear down)' "$work/preview.out" || { cat "$work/preview.out"; fail "the preview does not name tenant-trial-y"; }
if grep -q 'ns/tenant-std-x: EXPIRED' "$work/preview.out"; then fail "the preview would end the standard tenant"; fi
if grep -q 'ns/tenant-machine-z: EXPIRED' "$work/preview.out"; then fail "the preview would end a machine's tenant"; fi
[ "$(snapshot)" = "$before" ] || { diff <(echo "$before") <(snapshot) || true; fail "the preview changed an object (a resourceVersion differs)"; }
K get ns tenant-trial-y >/dev/null || fail "the preview tore a tenant down"
pass "4: the preview names tenant-trial-y, and every namespace, ConfigMap and Secret kept its resourceVersion"

echo "== 5 the guard: a shorter length ends tenants, so it needs its own consent"
rv0="$(rv)"
if install --set dryRun=false --set-json trial.durationHours=0.01 --set trial.defaultPlan=trial >"$work/up.out" 2>&1; then fail "a shorter length with tenants present was applied without consent"; fi
grep -q 'would start to end trial tenants' "$work/up.out" || { cat "$work/up.out"; fail "the refusal is not the guard's"; }
grep -q 'TRIAL_PREVIEW_HOURS=<trial.durationHours>' "$work/up.out" || fail "the refusal does not carry the preview command"
[ "$(rv)" = "$rv0" ] && [ "$(cmdata trial-duration-hours)" = 0.05 ] || fail "the refused upgrade changed the ConfigMap"
if install --set dryRun=false --set-json trial.durationHours=0.01 --set trial.defaultPlan=trial --set-json trial.acceptEndingAtHours=0.05 >/dev/null 2>&1; then fail "a consent for another length was accepted"; fi
[ "$(rv)" = "$rv0" ] || fail "the stale-consent upgrade changed the ConfigMap"
install --set dryRun=false --set-json trial.durationHours=0.01 --set trial.defaultPlan=trial --set-json trial.acceptEndingAtHours=0.01 >/dev/null || fail "the upgrade with its own consent was refused"
[ "$(cmdata trial-duration-hours)" = 0.01 ] || fail "the consented length was not written"
wait_for 60 '! K get ns tenant-trial-y'
K get ns tenant-machine-z >/dev/null || fail "the machine's tenant was torn down"
pass "5: refused without consent and with a consent for another length (ConfigMap untouched); applied with its own; tenant-trial-y then ended"

echo "== 6a a release upgraded without the two values keeps running as it was"
rv1="$(rv)"; gen="$(K -n $NS get deploy trial-reaper -o jsonpath='{.metadata.generation}')"
if H upgrade trial-reaper "$work/reaper" -n "$NS" "${REAPER[@]}" >"$work/novals.out" 2>&1; then fail "an upgrade without the trial values was applied"; fi
grep -q 'trial.defaultPlan is required' "$work/novals.out" || { cat "$work/novals.out"; fail "the refusal does not name the missing value"; }
[ "$(H status trial-reaper -n $NS -o json | python3 -I -c 'import sys,json; print(json.load(sys.stdin)["info"]["status"])')" = deployed ] || fail "the release is not deployed after the refused upgrade"
[ "$(K -n $NS get deploy trial-reaper -o jsonpath='{.metadata.generation}')" = "$gen" ] && [ "$(rv)" = "$rv1" ] || fail "the refused upgrade changed the Deployment or the ConfigMap"
K -n "$NS" rollout status deploy/trial-reaper --timeout=120s >/dev/null || fail "the reaper does not run after the refused upgrade"
pass "6a: an upgrade without the values is refused at render, the release stays deployed, the Deployment and the ConfigMap are untouched"

echo "== 6b the ConfigMap stays at uninstall and is ours when the chart comes back; foreign under another release name"
H uninstall trial-reaper -n "$NS" >/dev/null
K -n "$NS" get cm tenant-onboarding >/dev/null || fail "the ConfigMap did not survive the uninstall"
if H install trial-reaper "$work/reaper" -n "$NS" -f "$RV" "${REAPER[@]}" --set dryRun=false --set-json trial.durationHours=0.001 >"$work/back.out" 2>&1; then fail "a shorter length was applied silently on a reinstall"; fi
grep -q 'would start to end trial tenants' "$work/back.out" || { cat "$work/back.out"; fail "the reinstall was not judged as ours (the guard's message is expected, not the foreign refusal)"; }
if H install other-reaper "$work/reaper" -n "$NS" -f "$RV" "${REAPER[@]}" --set dryRun=true >"$work/other.out" 2>&1; then fail "another release name took over the kept ConfigMap"; fi
grep -q 'already exists and was not made by this release' "$work/other.out" || { cat "$work/other.out"; fail "another release name was not refused as foreign"; }
pass "6b: the kept ConfigMap is ours for the same release (the guard speaks), foreign for another release name"
echo "== 6 a ConfigMap Helm did not make"
K -n "$NS" delete cm tenant-onboarding >/dev/null
K -n "$NS" create cm tenant-onboarding --from-literal=default-llm-plan=standard --from-literal=trial-duration-hours=999 >/dev/null
rvf="$(rv)"
if install --set dryRun=true --set-json trial.durationHours=0.01 --set trial.defaultPlan=trial >"$work/foreign.out" 2>&1; then fail "a foreign ConfigMap with other values was overwritten"; fi
grep -q 'already exists and was not made by this release' "$work/foreign.out" || { cat "$work/foreign.out"; fail "the refusal does not say the ConfigMap is foreign"; }
grep -q 'kubectl get configmap tenant-onboarding' "$work/foreign.out" || fail "the refusal does not say how to read the existing ConfigMap"
[ "$(rv)" = "$rvf" ] || fail "the refused install touched the foreign ConfigMap"
install --set dryRun=true --set-json trial.durationHours=999 --set trial.defaultPlan=standard --wait --timeout 5m >/dev/null || fail "the same values as the foreign ConfigMap were refused"
[ "$(rv)" = "$rvf" ] || fail "the install changed a foreign ConfigMap with the same values"
[ -z "$(K -n $NS get cm tenant-onboarding -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}')" ] || fail "the foreign ConfigMap was adopted"
K -n "$NS" delete cm tenant-onboarding >/dev/null
install --set dryRun=true --set-json trial.durationHours=999 --set trial.defaultPlan=standard >/dev/null || fail "the next render after the deletion failed"
[ "$(K -n $NS get cm tenant-onboarding -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}')" = trial-reaper ] || fail "the next render did not create our ConfigMap"
pass "6: other values refused and untouched; the same values left alone, not adopted; deleted, the next render created ours"
echo "all passed"
