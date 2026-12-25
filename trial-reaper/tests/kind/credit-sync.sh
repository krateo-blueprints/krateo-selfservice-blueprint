#!/usr/bin/env bash
# Live test of the per-tenant credit sync (templates/credit-sync-policy.yaml) on a throw-away kind cluster with the real Kyverno the platform
# runs (chart 3.9.2 = v1.19.2). Run by .github/workflows/trial-reaper-credit-sync.yaml; locally inside one heavy slot.
# The cluster's life is inside this script (create, test, delete by exact name, trap); it writes only its own kubeconfig and every
# kubectl/helm call names it. Nothing here reads a Secret. llm-credit-state is written by hand (the reaper's own logic is tested in
# trial-reaper-credits.yaml): this job proves what happens to the tenants' copies when that ConfigMap changes.
#
# Asserts, on the policy AS RENDERED by the chart:
#   1. every tenant namespace gets ConfigMap tenant-credit with ONLY its own entry (two tenants, a tenant with no entry, a prefix-only tenant);
#      a namespace that is not a tenant gets none; a key for a namespace that does not exist creates nothing;
#   2. a change of llm-credit-state updates the copies (suspended, monthly_limit with suspendedUntil), a removed key becomes metered=false/active;
#   3. the selfservice chart's vcluster `sync` section, rendered by helm against this cluster (lookup), has the static fromHost.configMaps
#      mapping and its hash is IDENTICAL before and after every change of llm-credit-state.
# Needs kind, kubectl, helm, docker, python3 with PyYAML on PATH. Env: KIND_NODE_IMAGE (default mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5, pinned by digest).
set -euo pipefail
here="$(cd "$(dirname "$0")/../.." && pwd)"
root="$(cd "$here/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
kyverno_chart=3.9.2
cluster="credit-sync-e2e-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
pass=0
ok() { pass=$((pass + 1)); echo "PASS: $1"; }
die() { echo "FAIL: $1"; K -n kyverno logs deploy/kyverno-background-controller --tail=60 2>/dev/null || true
        K get generatingpolicy trial-reaper-credit-sync -o jsonpath='{.status}{"\n"}' 2>/dev/null || true; K get cm -A -l app.kubernetes.io/component=credit-sync -o yaml 2>/dev/null | head -80 || true; exit 1; }
cmdata() { K -n "$1" get cm tenant-credit -o json 2>/dev/null | python3 -I -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["data"], sort_keys=True, separators=(",", ":")))'; }
field() { K -n "$1" get cm tenant-credit -o jsonpath="{.data.$2}" 2>/dev/null; }
wait_for() { local t=$1; shift; local i; for i in $(seq 1 "$t"); do if eval "$*" >/dev/null 2>&1; then return 0; fi; sleep 2; done; die "timed out: $*"; }

# Render: the policy and its grant (credits on), and nothing with creditSync off.
cp -R "$here" "$work/reaper"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/reaper/Chart.yaml"
cp -R "$root/chart" "$work/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template trial-reaper "$work/reaper" -f "$work/reaper/ci/render-values.yaml" --set credits.enabled=true -s templates/credit-sync-policy.yaml > "$work/sync.yaml"
grep -q 'kind: GeneratingPolicy' "$work/sync.yaml" || die "no GeneratingPolicy rendered"
if helm template trial-reaper "$work/reaper" -f "$work/reaper/ci/render-values.yaml" --set credits.enabled=true --set creditSync.enabled=false -s templates/credit-sync-policy.yaml 2>/dev/null | grep -q 'kind: GeneratingPolicy'; then die "creditSync.enabled=false still renders the policy"; fi
ok "the chart renders the GeneratingPolicy with credits on and none with creditSync off"

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
H install kyverno kyverno --repo https://kyverno.github.io/kyverno --version "$kyverno_chart" -n kyverno --create-namespace --wait --timeout 6m \
  --set cleanupController.enabled=false --set admissionController.replicas=1
# Kyverno serves, not only installed: the admission controller, its Service endpoint and the policy webhook (hack/wait-kyverno-ready.sh)
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/hack/wait-kyverno-ready.sh" kubectl --kubeconfig "$kc" --context "kind-$cluster" || exit 1
ok "Kyverno chart $kyverno_chart installed"

# The selfservice chart's inputs: the CRDs and the platform objects the release image gate renders against.
for f in "$root"/chart/ci/crds/*.yaml; do K apply -f "$f" >/dev/null || die "cannot apply $f"; done
K wait --for=condition=Established crd --all --timeout=120s >/dev/null
K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null || die "cannot apply chart/ci/profile-objects.yaml"

# Tenants: two labelled, one labelled with no entry, one with only the name prefix; a non-tenant. The key of a namespace that does not exist.
for ns in tenant-acme tenant-globex tenant-none; do K create namespace "$ns" >/dev/null; K label namespace "$ns" krateo.io/tenant=true >/dev/null; done
K create namespace tenant-prefixonly >/dev/null
K create namespace other >/dev/null
ACME_V1='{"plan":"trial","state":"suspended","reason":"trial_exhausted","spentUsd":7.6,"allowanceUsd":7.5,"windowEnd":null,"owner":"alice"}'
GLOBEX_V1='{"plan":"standard","state":"active","spentUsd":3,"allowanceUsd":40,"windowEnd":"2026-12-12T09:30:00Z","owner":"bob"}'
GHOST='{"plan":"trial","state":"suspended","reason":"trial_exhausted","allowanceUsd":7.5}'
K -n krateo-system create configmap llm-credit-state --from-literal=tenant-acme="$ACME_V1" --from-literal=tenant-globex="$GLOBEX_V1" --from-literal=tenant-ghost="$GHOST" >/dev/null
K -n krateo-system label configmap llm-credit-state app.kubernetes.io/managed-by=trial-reaper >/dev/null

K apply -f "$work/sync.yaml" >/dev/null || die "cannot apply the rendered policy"
K wait --for=jsonpath='{.status.conditionStatus.ready}'=true generatingpolicy/trial-reaper-credit-sync --timeout=180s \
  || die "the GeneratingPolicy did not become ready"
ok "GeneratingPolicy trial-reaper-credit-sync is ready"

# The vcluster `sync` section the selfservice chart renders for a tenant, against THIS cluster (lookup), as a hash.
syncjson() { # $1 namespace $2 instance
  H template "$2" "$work/chart" --dry-run=server -n "$1" -f "$root/chart/ci/render-values.yaml" --set instanceName="$2" -s templates/vcluster.yaml 2>"$work/render.err" \
    | python3 -I -c '
import sys, yaml, json
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind") == "Vcluster":
        print(json.dumps(d["spec"]["sync"], sort_keys=True)); break
else:
    sys.exit("no Vcluster document rendered")' || { cat "$work/render.err"; die "the selfservice chart did not render a Vcluster for $1"; }; }
hash_of() { printf '%s' "$1" | sha256sum | cut -c1-16; }
SYNC_ACME_0="$(syncjson tenant-acme acme)"; SYNC_GLOBEX_0="$(syncjson tenant-globex globex)"
echo "$SYNC_ACME_0" | python3 -I -c 'import sys,json; c=json.load(sys.stdin)["fromHost"]["configMaps"]; assert c["enabled"] is True and c["mappings"]["byName"].get("/tenant-credit")=="krateo-system/tenant-credit", c' || die "the vcluster sync section lacks the static tenant-credit mapping: $SYNC_ACME_0"
echo "vcluster sync hash before any change: acme=$(hash_of "$SYNC_ACME_0") globex=$(hash_of "$SYNC_GLOBEX_0")"
ok "the rendered vcluster config carries fromHost.configMaps /tenant-credit -> krateo-system/tenant-credit"

echo "== 1 each tenant gets only its own entry"
wait_for 90 '[ "$(field tenant-acme state)" = suspended ] && [ "$(field tenant-globex state)" = active ] && [ "$(field tenant-none metered)" = false ] && [ "$(field tenant-prefixonly metered)" = false ]'
for ns in tenant-acme tenant-globex tenant-none tenant-prefixonly; do echo "  $ns tenant-credit: $(cmdata $ns)"; done
[ "$(cmdata tenant-acme)" = '{"allowanceUsd":"7.5","metered":"true","notice":"","reason":"trial_exhausted","state":"suspended","suspendedUntil":"","usedAt":"","usedUsd":"","windowEnd":""}' ] || die "acme's data is not exactly its own entry: $(cmdata tenant-acme)"
[ "$(cmdata tenant-globex)" = '{"allowanceUsd":"40","metered":"true","notice":"","reason":"","state":"active","suspendedUntil":"","usedAt":"","usedUsd":"","windowEnd":"2026-12-12T09:30:00Z"}' ] || die "globex's data is not exactly its own entry: $(cmdata tenant-globex)"
[ "$(cmdata tenant-none)" = '{"allowanceUsd":"","metered":"false","notice":"","reason":"","state":"active","suspendedUntil":"","usedAt":"","usedUsd":"","windowEnd":""}' ] || die "a tenant with no entry: $(cmdata tenant-none)"
[ "$(cmdata tenant-prefixonly)" = "$(cmdata tenant-none)" ] || die "the prefix-only tenant differs from an unmetered one"
ok "acme (suspended, trial_exhausted, 7.5) and globex (active, 40, window end) hold only their own entry; a tenant without an entry is metered=false, active"
if cmdata tenant-acme | grep -q '2026-12-12\|"40"'; then die "acme's ConfigMap carries globex's values"; fi
if cmdata tenant-globex | grep -q '"trial_exhausted"\|"7.5"\|"suspended"'; then die "globex's ConfigMap carries acme's values"; fi
ok "no tenant's ConfigMap carries another tenant's value"
K -n other get cm tenant-credit >/dev/null 2>&1 && die "a non-tenant namespace got tenant-credit"
K get ns tenant-ghost >/dev/null 2>&1 && die "the key of a namespace that does not exist created a namespace"
[ "$(K get cm -A -l app.kubernetes.io/component=credit-sync -o name | wc -l | tr -d ' ')" = 4 ] || die "expected exactly 4 tenant-credit ConfigMaps: $(K get cm -A -l app.kubernetes.io/component=credit-sync -o name | tr '\n' ' ')"
ok "exactly 4 copies: none in a non-tenant namespace, none for a key without a namespace"

echo "== 2 a change of llm-credit-state updates the copies, and the vcluster config does not change"
H_ACME="$(hash_of "$SYNC_ACME_0")"
K -n krateo-system patch configmap llm-credit-state --type merge -p "{\"data\":{\"tenant-globex\":\"{\\\"plan\\\":\\\"standard\\\",\\\"state\\\":\\\"suspended\\\",\\\"reason\\\":\\\"monthly_limit\\\",\\\"spentUsd\\\":41,\\\"allowanceUsd\\\":40,\\\"windowEnd\\\":\\\"2026-12-12T09:30:00Z\\\",\\\"suspendedUntil\\\":\\\"2026-12-12T09:30:00Z\\\"}\"}}" >/dev/null
wait_for 90 '[ "$(field tenant-globex state)" = suspended ]'
echo "  tenant-globex tenant-credit: $(cmdata tenant-globex)"
[ "$(cmdata tenant-globex)" = '{"allowanceUsd":"40","metered":"true","notice":"","reason":"monthly_limit","state":"suspended","suspendedUntil":"2026-12-12T09:30:00Z","usedAt":"","usedUsd":"","windowEnd":"2026-12-12T09:30:00Z"}' ] || die "globex after the change: $(cmdata tenant-globex)"
[ "$(field tenant-acme state)" = suspended ] && [ "$(field tenant-acme reason)" = trial_exhausted ] || die "acme changed while only globex's entry did"
ok "globex suspended with monthly_limit and suspendedUntil; acme untouched"
[ "$(syncjson tenant-globex globex)" = "$SYNC_GLOBEX_0" ] || die "the vcluster sync section of globex CHANGED with its credit state"
[ "$(syncjson tenant-acme acme)" = "$SYNC_ACME_0" ] || die "the vcluster sync section of acme changed"
echo "vcluster sync hash after the change: acme=$(hash_of "$(syncjson tenant-acme acme)") (was $H_ACME) globex=$(hash_of "$(syncjson tenant-globex globex)") (was $(hash_of "$SYNC_GLOBEX_0"))"
ok "the vcluster sync section hash is identical before and after the credit change"

echo "== 3 a removed entry: back to metered=false, active, with no stale value"
K -n krateo-system patch configmap llm-credit-state --type json -p '[{"op":"remove","path":"/data/tenant-acme"}]' >/dev/null
wait_for 90 '[ "$(field tenant-acme metered)" = false ]'
echo "  tenant-acme tenant-credit: $(cmdata tenant-acme)"
[ "$(cmdata tenant-acme)" = '{"allowanceUsd":"","metered":"false","notice":"","reason":"","state":"active","suspendedUntil":"","usedAt":"","usedUsd":"","windowEnd":""}' ] || die "acme after its entry was removed: $(cmdata tenant-acme)"
[ "$(field tenant-globex reason)" = monthly_limit ] || die "globex changed when acme's entry was removed"
ok "acme's removed entry renders metered=false, state=active, every other key empty; globex untouched"
[ "$(syncjson tenant-acme acme)" = "$SYNC_ACME_0" ] || die "the vcluster sync section of acme changed when its entry was removed"
ok "the vcluster sync section is unchanged after the removal"

echo "== 4 an entry that is not a JSON object is suspended (the consumer rule)"
K -n krateo-system patch configmap llm-credit-state --type merge -p '{"data":{"tenant-acme":"[]"}}' >/dev/null
wait_for 90 '[ "$(field tenant-acme metered)" = true ]'
[ "$(cmdata tenant-acme)" = '{"allowanceUsd":"","metered":"true","notice":"","reason":"","state":"suspended","suspendedUntil":"","usedAt":"","usedUsd":"","windowEnd":""}' ] || die "acme with a non-object entry: $(cmdata tenant-acme)"
ok "a non-object entry renders state=suspended, reason empty"

echo "== 5 the sync never deletes: removing the policy leaves the copies"
K delete generatingpolicy trial-reaper-credit-sync >/dev/null
sleep 10
[ "$(K get cm -A -l app.kubernetes.io/component=credit-sync -o name | wc -l | tr -d ' ')" = 4 ] || die "removing the policy deleted copies"
ok "after the policy is deleted the 4 copies remain"
echo "# $pass passed"
