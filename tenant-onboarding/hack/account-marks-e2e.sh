#!/usr/bin/env bash
# End to end on a DISPOSABLE kind cluster: the owner's membership is bound to the account's id. tenant-onboarding records the account's
# issuer and id (from the session Secret's claim annotation, never its data) on the tenant namespace once, never overwrites a different
# pair, and only Kyverno's background controller may write those marks (a ValidatingAdmissionPolicy).
# Kyverno chart 3.9.2 (v1.19.2) with the platform values from saas. authn is not run: its session Secret is written as authn writes it.
#   KUBECONFIG=<kind kubeconfig> tenant-onboarding/hack/account-marks-e2e.sh
#   1  a sign-in records issuer and id on the namespace
#   2  a later sign-in with another id leaves the pair as it was and marks the namespace krateo.io/tenant-account-conflict; the mark
#      stays through a later sign-in with the first account
#   3  who may write the marks: a customer, a customer's ServiceAccount, a portal administrator and the cluster administrator are refused
#      (set, change, remove), each with RBAC that would otherwise allow the write; the same subjects may still change an unrelated annotation
#   4  a session Secret with no claim, a claim of another strategy, a malformed claim and an empty id record nothing; an id of another form (an external directory's) is recorded as it is
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"; root="$(cd "$here/.." && pwd)"
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
case "$(kubectl config current-context 2>/dev/null)" in kind-*) ;; *) echo "refusing: not a kind cluster"; exit 2;; esac
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
export HELM_CONFIG_HOME="$WORK/helm/config" HELM_CACHE_HOME="$WORK/helm/cache" HELM_DATA_HOME="$WORK/helm/data"
k() { kubectl "$@"; }
FAIL=0; T0=$(date +%s); step() { echo; echo "== [$(( $(date +%s) - T0 ))s] $* =="; }
expect() { if [ "$2" = "$3" ]; then echo "   ok   $1: $2"; else echo "   FAIL $1: got '$2', want '$3'"; FAIL=$((FAIL+1)); fi; }
ISS=https://issuer.example/realms/x; ID1=00000000-0000-4000-8000-000000000001; ID2=00000000-0000-4000-8000-000000000002
signin() { # signin <user> <strategy|-> <claim|->
  local st="" cl=""; [ "$2" != "-" ] && st="authn.krateo.io/strategy: $2"; [ "$3" != "-" ] && cl="authn.krateo.io/claim: '$3'"
  k apply -f - >/dev/null <<EOT
apiVersion: v1
kind: Secret
metadata:
  name: $1-clientconfig
  namespace: krateo-system
  labels: {authn.krateo.io/principal: human, authn.krateo.io/username-label: $1}
  annotations:
    authn.krateo.io/username: $1
    authn.krateo.io/groups: "/tenants"
    $st
    $cl
    e2e.touch: "$(date +%s)-$RANDOM"
type: Opaque
stringData: {kubeconfig: e2e-placeholder-not-a-credential}
EOT
}
ann() { k get ns "tenant-$1" -o jsonpath="{.metadata.annotations.${2//./\\.}}" 2>/dev/null; }
waitNs() { for _ in $(seq 1 120); do k get ns "tenant-$1" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
waitAnn() { for _ in $(seq 1 90); do [ -n "$(ann "$1" "$2")" ] && return 0; sleep 1; done; return 1; }
inst() { for _ in $(seq 1 12); do helm upgrade --install "$@" --wait --timeout 5m >"$WORK/inst.log" 2>&1 && return 0; sleep 10; done; tail -15 "$WORK/inst.log"; return 1; }

step "0. Kyverno 3.9.2 with the platform values from saas, then this checkout's tenant-onboarding"
git clone -q --depth 1 --branch "${SAAS_TAG:-v0.7.18}" https://github.com/krateo-platformops/saas "$WORK/saas" 2>/dev/null || { echo "FAIL clone saas"; exit 2; }
helm upgrade --install kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version 3.9.2 -n kyverno --create-namespace \
  -f "$WORK/saas/policies/kyverno/kyverno-values.yaml" --wait --timeout 10m >"$WORK/kyverno.log" 2>&1 || { tail -20 "$WORK/kyverno.log"; exit 2; }
k create namespace krateo-system >/dev/null
cp -R "$root/tenant-onboarding" "$WORK/to"; rm -rf "$WORK/to/hack" "$WORK/to/tests"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$WORK/to/Chart.yaml"; rm -f "$WORK/to/Chart.yaml.bak"
inst tenant-onboarding "$WORK/to" -n krateo-system --set-json 'tenantGroups=["/tenants"]' || { echo "FAIL install"; exit 2; }
sleep 25

step "1. a sign-in records issuer and id"
signin alice oidc "[\"oidc\",\"$ISS\",\"$ID1\"]"
waitNs alice; waitAnn alice krateo.io/tenant-account-id
expect "issuer" "$(ann alice krateo.io/tenant-account-issuer)" "$ISS"
expect "id" "$(ann alice krateo.io/tenant-account-id)" "$ID1"
expect "no conflict" "$(ann alice krateo.io/tenant-account-conflict)" ""
signin alice oidc "[\"oidc\",\"$ISS\",\"$ID1\"]"; sleep 15
expect "the same sign-in again changes nothing" "$(ann alice krateo.io/tenant-account-id)" "$ID1"

step "2. a sign-in with another id: the pair stays, the conflict is marked"
signin alice oidc "[\"oidc\",\"$ISS\",\"$ID2\"]"
for _ in $(seq 1 60); do [ -n "$(ann alice krateo.io/tenant-account-conflict)" ] && break; sleep 1; done
expect "id kept" "$(ann alice krateo.io/tenant-account-id)" "$ID1"
expect "issuer kept" "$(ann alice krateo.io/tenant-account-issuer)" "$ISS"
expect "conflict marked" "$(ann alice krateo.io/tenant-account-conflict)" true
signin alice oidc "[\"oidc\",\"$ISS\",\"$ID1\"]"; sleep 20
expect "a sign-in with the first account does not clear the conflict mark" "$(ann alice krateo.io/tenant-account-conflict)" true
expect "the pair is still the first one" "$(ann alice krateo.io/tenant-account-id)" "$ID1"

step "3. who may write the marks (each subject is given RBAC that would allow the write, so only the policy can refuse)"
k create clusterrole e2e-ns-writer --verb=get,list,update,patch --resource=namespaces >/dev/null
k create clusterrolebinding e2e-ns-writer --clusterrole=e2e-ns-writer --user=alice --user=system:serviceaccount:tenant-alice:default --user=portal-admin >/dev/null
k create clusterrolebinding e2e-portal-admin --clusterrole=cluster-admin --user=portal-admin >/dev/null
k -n tenant-alice get sa default >/dev/null 2>&1 || sleep 3
try() { # try <label> <as args...> -- <patch json>
  local label="$1"; shift; local as=(); while [ "$1" != "--" ]; do as+=("$1"); shift; done; shift
  if k "${as[@]}" patch ns tenant-alice --type merge -p "$1" >"$WORK/p.out" 2>&1; then echo "   FAIL $label: allowed"; FAIL=$((FAIL+1))
  elif grep -q "written only by the tenant onboarding policy" "$WORK/p.out"; then echo "   ok   $label: refused by the policy"
  else echo "   FAIL $label: refused for another reason: $(head -c 200 "$WORK/p.out")"; FAIL=$((FAIL+1)); fi; }
for who in "customer:--as=alice" "customer's ServiceAccount:--as=system:serviceaccount:tenant-alice:default" "portal administrator:--as=portal-admin --as-group=admins" "cluster administrator:"; do
  name="${who%%:*}"; asarg="${who#*:}"; as=(); [ -n "$asarg" ] && read -ra as <<<"$asarg"
  try "$name changes the id" "${as[@]}" -- '{"metadata":{"annotations":{"krateo.io/tenant-account-id":"00000000-0000-4000-8000-0000000000ff"}}}'
  try "$name changes the issuer" "${as[@]}" -- '{"metadata":{"annotations":{"krateo.io/tenant-account-issuer":"https://elsewhere.example/realms/y"}}}'
  try "$name removes the id" "${as[@]}" -- '{"metadata":{"annotations":{"krateo.io/tenant-account-id":null}}}'
  try "$name removes the conflict mark" "${as[@]}" -- '{"metadata":{"annotations":{"krateo.io/tenant-account-conflict":null}}}'
  if k "${as[@]}" annotate ns tenant-alice e2e-unrelated=ok --overwrite >"$WORK/p.out" 2>&1; then echo "   ok   $name may still change an unrelated annotation"; else echo "   FAIL $name could not change an unrelated annotation: $(head -c 200 "$WORK/p.out")"; FAIL=$((FAIL+1)); fi
done
if k create -f - >"$WORK/p.out" 2>&1 <<EOT; then echo "   FAIL a namespace created with an id was allowed"; FAIL=$((FAIL+1)); else grep -q "written only by the tenant onboarding policy" "$WORK/p.out" && echo "   ok   a namespace created with an id is refused" || { echo "   FAIL create refused for another reason"; FAIL=$((FAIL+1)); }; fi
apiVersion: v1
kind: Namespace
metadata: {name: tenant-forged, annotations: {krateo.io/tenant-account-id: $ID1}}
EOT
expect "the pair is still the first one" "$(ann alice krateo.io/tenant-account-id)" "$ID1"

step "4. what records nothing"
signin bob - -
signin carol ldap "[\"ldap\",\"$ISS\",\"$ID1\"]"
signin dave oidc "[\"oidc\",\"$ISS\"]"
signin erin oidc "not json"
signin frank oidc "[\"oidc\",\"$ISS\",\"\"]"
signin gina oidc "[\"ldap\",\"$ISS\",\"$ID1\"]"
signin kate oidc "[\"oidc\",\"$ISS\",\"f:3a1c9d52-0000-4000-8000-00000000abcd:someone\"]"
waitNs kate; waitAnn kate krateo.io/tenant-account-id
expect "kate: an id of another form is recorded as it is" "$(ann kate krateo.io/tenant-account-id)" "f:3a1c9d52-0000-4000-8000-00000000abcd:someone"
for u in bob carol dave erin frank gina; do
  waitNs "$u" || { echo "   FAIL tenant-$u never appeared"; FAIL=$((FAIL+1)); continue; }
  sleep 3; expect "$u: no id recorded, the tenant exists" "$(ann "$u" krateo.io/tenant-account-id)|$(ann "$u" krateo.io/tenant-username)" "|$u"
done
echo; [ "$FAIL" = 0 ] && echo "ALL OK" || echo "FAILURES: $FAIL"; exit "$FAIL"
