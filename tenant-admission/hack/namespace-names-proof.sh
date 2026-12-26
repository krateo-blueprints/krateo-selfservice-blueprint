#!/usr/bin/env bash
# Proves templates/namespaces.yaml against a real kube-apiserver (>= 1.30). helm-unittest cannot run CEL.
# Needs: kubectl with an admin kubeconfig (KUBECONFIG), helm. Installs the policy and binding rendered from this checkout and creates throwaway namespaces
# (dry-run where possible); everything it creates is deleted on exit.
#   refused: a-x-b, x-a, tenant-x-a, tenant-a-x-b-x-c, x-x, a-x-x-b
#   admitted: ax-b, x, xa, tenant-a, a-xb, ax-, tenant-ax, a-x (ends with -x), tenant-xa
#   control: the same refused names are admitted while the rule is not installed (the proof can fail)
#   an existing namespace whose name the rule refuses (created before the rule) is not touched: a label on it is admitted
#   by every requester: the same names are refused for an administrator and for an impersonated plain user with rights to create namespaces
# NEGATIVE_CONTROL=1 weakens the expression (only "-x-" is checked); the run must then FAIL (exit 1).
# NEGATIVE_CONTROL=off removes the binding: every refusal line of the run must then FAIL.
# Usage: tenant-admission/hack/namespace-names-proof.sh
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
MSG="This namespace name isn't available on this platform. Choose another one."
K=(kubectl --request-timeout=60s); fail=0; P=/tmp/nn-policy.yaml; EARLY=nn-proof-early-x-old
ok(){ echo "PASS $*"; }; bad(){ echo "FAIL $*"; fail=1; }
cleanup(){ "${K[@]}" delete -f "$P" --ignore-not-found >/dev/null 2>&1; "${K[@]}" delete clusterrolebinding nn-proof-plain --ignore-not-found >/dev/null 2>&1; "${K[@]}" delete clusterrole nn-proof-plain --ignore-not-found >/dev/null 2>&1; "${K[@]}" delete ns "$EARLY" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT
stamped="$(mktemp -d)"; cp -R "$here" "$stamped/ta"; sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" "$stamped/ta/Chart.yaml"; rm -f "$stamped/ta/Chart.yaml.bak"   # the chart in the checkout carries the placeholder
helm template ta "$stamped/ta" --show-only templates/namespaces.yaml > "$P" || { echo "FAIL: render"; exit 1; }
if [ "${NEGATIVE_CONTROL:-}" = 1 ]; then sed -i.b "s/ \&\& !object.metadata.name.startsWith('x-')//" "$P"; echo "negative control: the rule checks only -x-"; fi
try(){ # name extra-args -> output of a server-side dry-run create
  "${K[@]}" create namespace "$1" --dry-run=server "${@:2}" 2>&1 || true; }
NAMES_REFUSED=(a-x-b x-a tenant-x-a tenant-a-x-b-x-c x-x a-x-x-b)
NAMES_ADMITTED=(ax-b x xa tenant-a a-xb ax tenant-ax a-x tenant-xa)
# control, rule not yet installed: every name is admitted
for n in "${NAMES_REFUSED[@]}"; do out=$(try "$n"); if grep -q "created (server dry run)" <<<"$out"; then ok "control, no rule: $n admitted"; else bad "control, no rule: $n: $out"; fi; done
# a namespace made before the rule
"${K[@]}" create namespace "$EARLY" >/dev/null || bad "could not create the early namespace"
"${K[@]}" apply -f "$P" >/dev/null || { echo "FAIL: apply"; exit 1; }
sleep 8   # the policy is compiled and bound
if [ "${NEGATIVE_CONTROL:-}" = off ]; then "${K[@]}" delete validatingadmissionpolicybinding krateo-namespace-names >/dev/null; sleep 5; echo "negative control: the binding is removed, the rule is off"; fi
"${K[@]}" create clusterrole nn-proof-plain --verb=create,get --resource=namespaces >/dev/null
"${K[@]}" create clusterrolebinding nn-proof-plain --clusterrole=nn-proof-plain --user=nn-plain-user >/dev/null
for n in "${NAMES_REFUSED[@]}"; do
  for who in "" "--as=nn-plain-user"; do
    out=$(try "$n" $who)
    if grep -qF "$MSG" <<<"$out" && ! grep -q "created" <<<"$out"; then ok "$n refused ${who:-as administrator}"; else bad "$n was not refused ${who:-as administrator}: $out"; fi
  done
done
for n in "${NAMES_ADMITTED[@]}"; do out=$(try "$n"); if grep -q "created (server dry run)" <<<"$out" && ! grep -qF "$MSG" <<<"$out"; then ok "$n admitted"; else bad "$n was refused or failed: $out"; fi; done
# the refusal text is the fixed sentence
out=$(try a-x-b); if grep -qF "$MSG" <<<"$out" && ! grep -q "contains(\|startsWith\|reserved\|-x-\(and\|or\)" <<<"$out"; then ok "the refusal text is the fixed sentence"; else bad "the refusal text: $out"; fi
# a namespace that exists already is not touched
out=$("${K[@]}" label namespace "$EARLY" nn-proof=1 --overwrite 2>&1 || true); if grep -q "labeled" <<<"$out"; then ok "an existing namespace with a refused name can still be labelled"; else bad "existing namespace: $out"; fi
exit "$fail"
