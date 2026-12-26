#!/usr/bin/env bash
# Proves templates/compositions.yaml against a real kube-apiserver (>= 1.30). Needs kubectl (admin) and helm. Creates a throwaway CRD of the group
# composition.krateo.io, a tenant namespace, a plain namespace and a platform namespace, and impersonates a tenant, a tenant ServiceAccount, the
# platform's ServiceAccount and an administrator. Everything it creates is deleted on exit.
# NEGATIVE_CONTROL=1 weakens the rule (it then guards fewer labels); NEGATIVE_CONTROL=ns makes every account of the platform namespace count as the platform. Each run must FAIL (exit 1).
#   refused for a tenant: create with any of the six labels; update that adds, changes or removes one
#   allowed: create without them; update of other labels and fields; the platform's ServiceAccount and an administrator write them;
#            control: a namespace without the tenant label
# Usage: tenant-admission/hack/composition-labels-proof.sh
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
T=cl-proof-tenant; U=cl-proof-plain; P=cl-proof-platform; MSG="this label is set by the platform"
K=(kubectl --request-timeout=60s); fail=0
ok() { echo "PASS $*"; }
bad() { echo "FAIL $*"; fail=1; }
cleanup() {
  "${K[@]}" delete -f /tmp/cl-policy.yaml --ignore-not-found >/dev/null 2>&1
  "${K[@]}" delete crd widgets.composition.krateo.io --ignore-not-found >/dev/null 2>&1
  "${K[@]}" delete ns "$T" "$U" "$P" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  "${K[@]}" delete clusterrolebinding cl-proof-writer --ignore-not-found >/dev/null 2>&1
  "${K[@]}" delete clusterrole cl-proof-writer --ignore-not-found >/dev/null 2>&1
}
trap cleanup EXIT
stamped="$(mktemp -d)"; cp -R "$here" "$stamped/ta"; sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" "$stamped/ta/Chart.yaml"; rm -f "$stamped/ta/Chart.yaml.bak"   # the chart in the checkout carries the placeholder
helm template ta "$stamped/ta" --show-only templates/compositions.yaml --set "platformWriters.serviceAccountNamespaces={$P}" --set "platformWriters.accounts={system:serviceaccount:$P:installer-core-provider}" > /tmp/cl-policy.yaml || { echo "FAIL: render"; exit 1; }
if [ "${NEGATIVE_CONTROL:-}" = ns ]; then
  python3 -I - <<'Y'
s = open('/tmp/cl-policy.yaml').read()
n = s.replace("|[a-z0-9]([-a-z0-9]*[a-z0-9])?-v[0-9][-a-z0-9]*)$", "|.*)$")
assert n != s, "the controller pattern was not found"
open('/tmp/cl-policy.yaml', 'w').write(n)
print("negative control: every account of the platform namespace counts as the platform")
Y
fi
if [ "${NEGATIVE_CONTROL:-}" = 1 ]; then
  python3 -I - <<'Y'
s = open('/tmp/cl-policy.yaml').read()
s = s.replace("'krateo.io/composition-definition-name', ", "").replace("'krateo.io/composition-definition-version',", "")
open('/tmp/cl-policy.yaml', 'w').write(s)
print("negative control: the rule guards fewer labels")
Y
fi
"${K[@]}" apply -f - >/dev/null <<'Y'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: widgets.composition.krateo.io}
spec:
  group: composition.krateo.io
  names: {kind: Widget, plural: widgets, singular: widget}
  scope: Namespaced
  versions:
    - name: v1
      served: true
      storage: true
      schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}
Y
"${K[@]}" apply -f /tmp/cl-policy.yaml >/dev/null || { echo "FAIL: apply"; exit 1; }
for n in "$T" "$U" "$P"; do "${K[@]}" create ns "$n" >/dev/null; done
"${K[@]}" label ns "$T" krateo.io/tenant=true >/dev/null
"${K[@]}" create clusterrole cl-proof-writer --verb='*' --resource=widgets.composition.krateo.io >/dev/null
"${K[@]}" create clusterrolebinding cl-proof-writer --clusterrole=cl-proof-writer --group=system:authenticated >/dev/null
sleep 10
TEN=(--as=tenant-alice)
TSA=("--as=system:serviceaccount:$T:app")
PSA=("--as=system:serviceaccount:$P:widgets-v1-2-3")
POOL=("--as=system:serviceaccount:$P:cdc-pool-pages")
CP=("--as=system:serviceaccount:$P:installer-core-provider")
OTHER=("--as=system:serviceaccount:$P:portal-backend")
OTHER2=("--as=system:serviceaccount:$P:widgets")
ADM=(--as=admin-bob --as-group=system:masters --as-group=system:authenticated)
ADMINS=(--as=admin-bob --as-group=admins --as-group=system:authenticated)
w() { printf 'apiVersion: composition.krateo.io/v1\nkind: Widget\nmetadata: {name: %s, labels: {%s}}\nspec: {x: %s}\n' "$1" "$2" "${3:-1}"; }
apply() { # ns name labels x as-flags... -> output
  local ns=$1 name=$2 labels=$3 x=$4; shift 4
  w "$name" "$labels" "$x" | "${K[@]}" -n "$ns" apply --server-side --force-conflicts "$@" -f - 2>&1 || true
}
refused() { # what ns name labels x flags...
  local what=$1; shift; local out; out=$(apply "$@")
  if grep -qF "$MSG" <<<"$out"; then ok "$what refused"; else bad "$what was not refused: $out"; fi
}
allowed() {
  local what=$1; shift; local out; out=$(apply "$@")
  if grep -qE "created|serverside-applied" <<<"$out" && ! grep -qF "$MSG" <<<"$out"; then ok "$what allowed"; else bad "$what was refused or failed: $out"; fi
}
i=0
for l in krateo.io/release-name krateo.io/composition-definition-group krateo.io/composition-definition-version krateo.io/composition-definition-resource krateo.io/composition-definition-name krateo.io/composition-definition-namespace; do
  i=$((i + 1)); refused "tenant creates with $l" "$T" "c$i" "\"$l\": x" 1 --field-manager=t "${TEN[@]}"
done
refused "a ServiceAccount of the tenant's own namespace creates with a label" "$T" c7 '"krateo.io/release-name": x' 1 --field-manager=t "${TSA[@]}"
allowed "tenant creates without them" "$T" ok1 '"app": web' 1 --field-manager=t "${TEN[@]}"
allowed "tenant updates another label and a field" "$T" ok1 '"app": web2' 2 --field-manager=t "${TEN[@]}"
allowed "the platform's ServiceAccount creates with them" "$T" pl1 '"krateo.io/release-name": pl1, "krateo.io/composition-definition-name": shop, "app": web' 1 --field-manager=p "${PSA[@]}"
allowed "a composition controller pool's account creates with them" "$T" pool1 '"krateo.io/release-name": pool1' 1 --field-manager=p "${POOL[@]}"
allowed "core-provider's own account creates with them" "$T" cp1 '"krateo.io/release-name": cp1' 1 --field-manager=p "${CP[@]}"
refused "another account of the platform namespace (portal-backend) creates with a label" "$T" o1 '"krateo.io/release-name": o1' 1 --field-manager=p "${OTHER[@]}"
refused "an account named like a plural without a version creates with a label" "$T" o2 '"krateo.io/release-name": o2' 1 --field-manager=p "${OTHER2[@]}"
refused "an account named core-provider (not the release's name, installer-core-provider) creates with a label" "$T" o3 '"krateo.io/release-name": o3' 1 --field-manager=p "--as=system:serviceaccount:$P:core-provider"
refused "a group named admins (not system: or krateo:) creates with a label" "$T" o3 '"krateo.io/release-name": o3' 1 --field-manager=a "${ADMINS[@]}"
allowed "an administrator (system:masters) creates with them" "$T" ad1 '"krateo.io/release-name": ad1' 1 --field-manager=a "${ADM[@]}"
allowed "the tenant updates a field of the same object when the labels stay" "$T" pl1 '"krateo.io/release-name": pl1, "krateo.io/composition-definition-name": shop, "app": web3' 2 --field-manager=t "${TEN[@]}"
# a plain client-side kubectl apply of the whole manifest, with the platform's labels unchanged, passes (the edit a person makes)
out=$(w pl1 '"krateo.io/release-name": pl1, "krateo.io/composition-definition-name": shop, "app": web4' 3 | "${K[@]}" -n "$T" apply "${TEN[@]}" -f - 2>&1 || true)
if grep -qE "configured|unchanged" <<<"$out" && ! grep -qF "$MSG" <<<"$out"; then ok "a full-manifest kubectl apply with the labels unchanged passes"; else bad "full-manifest apply was refused or failed: $out"; fi
out=$("${K[@]}" -n "$T" label widgets.composition.krateo.io pl1 krateo.io/release-name=other --overwrite "${TEN[@]}" 2>&1 || true)
if grep -qF "$MSG" <<<"$out"; then ok "tenant changes release-name: refused"; else bad "change not refused: $out"; fi
out=$("${K[@]}" -n "$T" label widgets.composition.krateo.io pl1 krateo.io/composition-definition-name- "${TEN[@]}" 2>&1 || true)
if grep -qF "$MSG" <<<"$out"; then ok "tenant removes composition-definition-name: refused"; else bad "removal not refused: $out"; fi
out=$("${K[@]}" -n "$T" label widgets.composition.krateo.io ok1 krateo.io/composition-definition-group=g "${TEN[@]}" 2>&1 || true)
if grep -qF "$MSG" <<<"$out"; then ok "tenant adds composition-definition-group: refused"; else bad "add not refused: $out"; fi
allowed "control: a namespace without the tenant label" "$U" ctl1 '"krateo.io/release-name": x' 1 --field-manager=t "${TEN[@]}"
exit "$fail"
