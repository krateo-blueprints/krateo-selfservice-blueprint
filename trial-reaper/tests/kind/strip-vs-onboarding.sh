#!/usr/bin/env bash
# Live test, throw-away kind cluster, real Kyverno (chart 3.9.2 = v1.19.2) and the tenant-onboarding chart from this repository:
# does the reaper's strip of a person's session Secret (the UPDATE of STEP 4) bring the tenant namespace back after STEP 5 deleted it?
#   A  control: a write to a session Secret WITHOUT the stripped marker, after its namespace is gone, is seen (the namespace returns)
#   B  the reaper's strip (certificate and key gone, marker set), then the namespace is deleted: it must stay gone for HOLD seconds
#   C  the policy is updated (Kyverno's generateExisting re-evaluates existing Secrets): the stripped person's namespace must stay gone
# Never reads a Secret's content (the Secrets hold a placeholder). Env: KIND_NODE_IMAGE, HOLD (default 180).
set -uo pipefail
here="$(cd "$(dirname "$0")/../../.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
HOLD="${HOLD:-180}"
cluster="strip-onb-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
fails=0
ok() { echo "PASS: $1"; }
bad() { echo "FAIL: $1"; fails=$((fails+1)); }
ns_exists() { K get namespace "tenant-$1" >/dev/null 2>&1; }
ns_gone() { ! ns_exists "$1"; }
wait_for() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
claim='["oidc","https://issuer.example/realms/x","00000000-0000-0000-0000-000000000001"]'
signin() {   # the Secret as authn writes it at a sign-in: labels, groups, data
  K apply -f - >/dev/null <<EOT
apiVersion: v1
kind: Secret
metadata:
  name: $1-clientconfig
  namespace: krateo-system
  labels: {authn.krateo.io/principal: human, authn.krateo.io/username-label: $1}
  annotations: {authn.krateo.io/username: $1, authn.krateo.io/claim: '$claim', authn.krateo.io/groups: "/tenants"}
type: Opaque
stringData: {kubeconfig: placeholder-not-a-credential, client-certificate-data: cGxhY2Vob2xkZXI=, client-key-data: cGxhY2Vob2xkZXI=}
EOT
}
# What the reaper's strip writes (trial-teardown.sh): certificate and key removed, the marker set.
strip() { K -n krateo-system patch secret "$1-clientconfig" --type merge -p "{\"metadata\":{\"annotations\":{\"authn.krateo.io/credential-stripped-at\":\"$(date -u +%FT%TZ)\"}},\"data\":{\"client-certificate-data\":null,\"client-key-data\":null}}" >/dev/null; }
drop_ns() { K delete namespace "tenant-$1" --wait=true --timeout=120s >/dev/null 2>&1; wait_for 120 ns_gone "$1"; }

docker pull -q "$node_image" >/dev/null 2>&1 || { for _ in 1 2 3 4 5; do sleep 20; docker pull -q "$node_image" >/dev/null 2>&1 && break; done; }
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s >/dev/null || { echo "FAIL: kind"; exit 1; }
H install kyverno kyverno --repo https://kyverno.github.io/kyverno --version 3.9.2 -n kyverno --create-namespace --wait --timeout 8m \
  --set cleanupController.enabled=false --set reportsController.enabled=false --set admissionController.replicas=1 >/dev/null 2>"$work/k.err" || { cat "$work/k.err"; exit 1; }
# Kyverno serves, not only installed: the admission controller, its Service endpoint and the policy webhook (hack/wait-kyverno-ready.sh)
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/hack/wait-kyverno-ready.sh" kubectl --kubeconfig "$kc" --context "kind-$cluster" || exit 1
K create namespace krateo-system >/dev/null
cp -R "$here/tenant-onboarding" "$work/onb"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/onb/Chart.yaml"; rm -rf "$work/onb/hack" "$work/onb/Chart.yaml.bak"
installed=0; for _ in $(seq 1 12); do
  H upgrade --install tenant-onboarding "$work/onb" -n krateo-system --set-json 'tenantGroups=["/tenants"]' --wait --timeout 5m >"$work/c.log" 2>&1 && { installed=1; break; }; sleep 10; done
[ "$installed" = 1 ] || { tail -20 "$work/c.log"; echo "FAIL: chart install"; exit 1; }
gp() { K get generatingpolicies.policies.kyverno.io krateo-tenant-onboarding -o jsonpath='{.status.conditionStatus.ready}' 2>/dev/null; }
wait_for 240 sh -c "[ \"\$(kubectl --kubeconfig '$kc' --context 'kind-$cluster' get generatingpolicies.policies.kyverno.io krateo-tenant-onboarding -o jsonpath='{.status.conditionStatus.ready}' 2>/dev/null)\" = true ]" || { echo "FAIL: policy not Ready"; exit 1; }
sleep 20

echo "== A control: a write without the marker brings the namespace back"
signin alice; wait_for 120 ns_exists alice && ok "alice's sign-in generated tenant-alice" || bad "no namespace after the sign-in"
drop_ns alice && ok "tenant-alice deleted" || bad "tenant-alice did not go"
K -n krateo-system annotate secret alice-clientconfig --overwrite "e2e.touch=$(date +%s)" >/dev/null
if wait_for 120 ns_exists alice; then ok "control: the write WITHOUT the marker brought tenant-alice back (the test can see a regeneration)"; else bad "control: no regeneration seen, the test is blind"; fi

echo "== B the reaper's order: strip (STEP 4), then delete the namespace (STEP 5), then hold ${HOLD}s"
signin bob; wait_for 120 ns_exists bob && ok "bob's sign-in generated tenant-bob" || bad "no namespace for bob"
sleep 15
strip bob
sleep 2
drop_ns bob && ok "tenant-bob deleted right after the strip" || bad "tenant-bob did not go"
back=0; t0=$SECONDS; while [ $((SECONDS - t0)) -lt "$HOLD" ]; do ns_exists bob && { back=1; break; }; sleep 5; done
if [ "$back" = 0 ]; then ok "tenant-bob stayed gone for ${HOLD}s after the strip"; else bad "tenant-bob CAME BACK $((SECONDS - t0))s after the delete: the strip write regenerated the namespace"; fi

echo "== C the policy changes: generateExisting re-evaluates the stripped Secret"
K annotate generatingpolicies.policies.kyverno.io krateo-tenant-onboarding --overwrite "e2e.touch=$(date +%s)" >/dev/null
back=0; t0=$SECONDS; while [ $((SECONDS - t0)) -lt 120 ]; do ns_exists bob && { back=1; break; }; sleep 5; done
if [ "$back" = 0 ]; then ok "after a policy update tenant-bob is still gone"; else bad "after a policy update tenant-bob CAME BACK $((SECONDS - t0))s later"; fi
[ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; K -n kyverno logs deploy/kyverno-background-controller --tail=40 2>/dev/null | cut -c1-300; exit 1; }
