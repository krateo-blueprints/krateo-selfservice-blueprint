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
#   3b the owner's name (annotation krateo.io/tenant-username): set on create by anybody who may create a namespace; on an existing namespace a
#      change, a removal and a later addition are refused for everybody but the onboarding account; an unrelated annotation stays free; a control with
#      the rule taken out lets the same change through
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
# Kyverno serves, not only installed: the admission controller, its Service endpoint and the policy webhook (hack/wait-kyverno-ready.sh)
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/hack/wait-kyverno-ready.sh" kubectl || exit 1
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

step "3b. the owner's name: set on create by anybody, changed afterwards only by the onboarding account"
NAMEMSG="is changed only by the tenant onboarding policy"; TYPED=typed-value-must-not-be-echoed
k create clusterrole e2e-ns-creator --verb=create --resource=namespaces >/dev/null
k create clusterrolebinding e2e-ns-creator --clusterrole=e2e-ns-creator --user=alice --user=system:serviceaccount:tenant-alice:default >/dev/null
k create clusterrolebinding e2e-ns-writer-onb --clusterrole=e2e-ns-writer --user=system:serviceaccount:kyverno:kyverno-background-controller >/dev/null
sleep 3
for who in "customer:--as=alice" "customer's ServiceAccount:--as=system:serviceaccount:tenant-alice:default" "portal administrator:--as=portal-admin --as-group=admins" "cluster administrator:"; do
  name="${who%%:*}"; asarg="${who#*:}"; as=(); [ -n "$asarg" ] && read -ra as <<<"$asarg"
  slug="$(printf '%s' "$name" | tr -c 'a-z\n' '-' | sed 's/-*$//')"
  if k "${as[@]}" create -f - >"$WORK/p.out" 2>&1 <<EOT; then echo "   ok   $name creates a namespace that carries the owner's name"; else echo "   FAIL $name could not create a namespace with the owner's name: $(head -c 200 "$WORK/p.out")"; FAIL=$((FAIL+1)); fi
apiVersion: v1
kind: Namespace
metadata: {name: tenant-prep-$slug, annotations: {krateo.io/tenant-username: prep-$slug}}
EOT
  expect "$name: the name on the created namespace" "$(ann "prep-$slug" krateo.io/tenant-username 2>/dev/null)" "prep-$slug"
done
k create namespace tenant-late >/dev/null
trynm() { # trynm <label> <as args...> -- <patch json>   (on tenant-alice unless NS is set)
  local label="$1"; shift; local as=(); while [ "$1" != "--" ]; do as+=("$1"); shift; done; shift
  if k "${as[@]}" patch ns "${NS:-tenant-alice}" --type merge -p "$1" >"$WORK/p.out" 2>&1; then echo "   FAIL $label: allowed"; FAIL=$((FAIL+1))
  elif ! grep -q "$NAMEMSG" "$WORK/p.out"; then echo "   FAIL $label: refused for another reason: $(head -c 200 "$WORK/p.out")"; FAIL=$((FAIL+1))
  elif grep -q "$TYPED" "$WORK/p.out"; then echo "   FAIL $label: the refusal repeats the typed value"; FAIL=$((FAIL+1))
  else echo "   ok   $label: refused by the policy, with the owner's-name message"; fi; }
for who in "customer:--as=alice" "customer's ServiceAccount:--as=system:serviceaccount:tenant-alice:default" "portal administrator:--as=portal-admin --as-group=admins" "cluster administrator:"; do
  name="${who%%:*}"; asarg="${who#*:}"; as=(); [ -n "$asarg" ] && read -ra as <<<"$asarg"
  NS=tenant-alice trynm "$name changes the owner's name" "${as[@]}" -- "{\"metadata\":{\"annotations\":{\"krateo.io/tenant-username\":\"$TYPED\"}}}"
  NS=tenant-alice trynm "$name removes the owner's name" "${as[@]}" -- '{"metadata":{"annotations":{"krateo.io/tenant-username":null}}}'
  NS=tenant-late trynm "$name adds the owner's name later" "${as[@]}" -- "{\"metadata\":{\"annotations\":{\"krateo.io/tenant-username\":\"$TYPED\"}}}"
  if k "${as[@]}" annotate ns tenant-late e2e-unrelated=ok --overwrite >"$WORK/p.out" 2>&1; then echo "   ok   $name may change an unrelated annotation on a namespace without an owner's name"; else echo "   FAIL $name could not change an unrelated annotation: $(head -c 200 "$WORK/p.out")"; FAIL=$((FAIL+1)); fi
done
expect "the owner's name is still the first one" "$(ann alice krateo.io/tenant-username)" alice
expect "no owner's name was added to the namespace that had none" "$(k get ns tenant-late -o jsonpath='{.metadata.annotations.krateo\.io/tenant-username}')" ""
ON=(--as=system:serviceaccount:kyverno:kyverno-background-controller)
if k "${ON[@]}" annotate ns tenant-late krateo.io/tenant-username=late-owner >"$WORK/p.out" 2>&1; then echo "   ok   the onboarding account adds the owner's name later"; else echo "   FAIL the onboarding account was refused: $(head -c 200 "$WORK/p.out")"; FAIL=$((FAIL+1)); fi
if k "${ON[@]}" annotate ns tenant-late krateo.io/tenant-username=late-owner-2 --overwrite >"$WORK/p.out" 2>&1; then echo "   ok   the onboarding account changes the owner's name"; else echo "   FAIL the onboarding account was refused: $(head -c 200 "$WORK/p.out")"; FAIL=$((FAIL+1)); fi
if k "${ON[@]}" annotate ns tenant-late krateo.io/tenant-username- >"$WORK/p.out" 2>&1; then echo "   ok   the onboarding account removes the owner's name"; else echo "   FAIL the onboarding account was refused: $(head -c 200 "$WORK/p.out")"; FAIL=$((FAIL+1)); fi
# empty counts as absent: adding an empty value to a namespace without one changes nothing, so it is not refused
if k annotate ns tenant-late krateo.io/tenant-username= --overwrite >"$WORK/p.out" 2>&1; then echo "   ok   an empty owner's name on a namespace without one is not a change"; else echo "   FAIL an empty value was refused: $(head -c 200 "$WORK/p.out")"; FAIL=$((FAIL+1)); fi
# PLANTED CONTROL: the same policy without the rule lets the customer's change through, so the refusals above are the rule's and nothing else
cp -R "$WORK/to" "$WORK/to-old"
python3 - "$WORK/to-old/templates/account-marks.yaml" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p).read()
s2 = re.sub(r"    - expression: '!variables\.nameChanged \|\| variables\.writer'\n      message: [^\n]*\n", "", s)
if s2 == s: sys.exit("control: the owner's-name validation was not found in the template")
open(p, "w").write(s2)
PY
[ $? = 0 ] || { echo "   FAIL control: could not build the policy without the rule"; FAIL=$((FAIL+1)); }
inst tenant-onboarding "$WORK/to-old" -n krateo-system --set-json 'tenantGroups=["/tenants"]' && for _ in $(seq 1 30); do
  k --as=alice patch ns tenant-alice --type merge -p '{"metadata":{"annotations":{"krateo.io/tenant-username":"control-changed"}}}' >"$WORK/p.out" 2>&1 && break; sleep 1; done
expect "CONTROL: with the rule taken out the customer's change goes through" "$(ann alice krateo.io/tenant-username)" control-changed
k annotate ns tenant-alice krateo.io/tenant-username=alice --overwrite >/dev/null 2>&1
inst tenant-onboarding "$WORK/to" -n krateo-system --set-json 'tenantGroups=["/tenants"]' || { echo "FAIL reinstall"; FAIL=$((FAIL+1)); }
# a patch with the value it already holds is no change, so every try carries a new value; the first refusal is the rule coming back
for i in $(seq 1 30); do k --as=alice patch ns tenant-alice --type merge -p "{\"metadata\":{\"annotations\":{\"krateo.io/tenant-username\":\"again-$i\"}}}" >"$WORK/p.out" 2>&1 || break; sleep 1; done
grep -q "$NAMEMSG" "$WORK/p.out" && echo "   ok   the rule is back after the control" || { echo "   FAIL the rule did not come back"; FAIL=$((FAIL+1)); }
k "${ON[@]}" annotate ns tenant-alice krateo.io/tenant-username=alice --overwrite >/dev/null 2>&1
expect "the owner's name is alice again" "$(ann alice krateo.io/tenant-username)" alice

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

step "5. the policy's own writes are never refused: an account on the namespace, then a sign-in that names none; and half a pair"
# The namespace is written first: a refused write would also leave the deleted object away. So its return shows that the write went through.
returns() { # <user>: the policy makes the deleted LimitRange again at the next sign-in
  k -n "tenant-$1" delete limitrange --all >/dev/null; expect "$1: CONTROL, the object is gone" "$(k -n "tenant-$1" get limitrange -o name | wc -l | tr -d ' ')" 0
  signin "$@"; for _ in $(seq 1 90); do [ -n "$(k -n "tenant-$1" get limitrange -o name)" ] && break; sleep 1; done
  expect "$1: the policy wrote the area" "$([ -n "$(k -n "tenant-$1" get limitrange -o name)" ] && echo yes)" yes; }
returns kate basic -
expect "kate: the pair stays after a sign-in with a password" "$(ann kate krateo.io/tenant-account-id)|$(ann kate krateo.io/tenant-account-issuer)" "f:3a1c9d52-0000-4000-8000-00000000abcd:someone|$ISS"
W=system:serviceaccount:kyverno:kyverno-background-controller
k --as="$W" annotate ns tenant-bob "krateo.io/tenant-account-id=$ID1" >/dev/null || { echo "   FAIL half a pair could not be prepared"; FAIL=$((FAIL+1)); }
expect "bob: half a pair is there" "$(ann bob krateo.io/tenant-account-id)|$(ann bob krateo.io/tenant-account-issuer)" "$ID1|"
returns bob - -
OUT="$(k --as="$W" annotate ns tenant-kate krateo.io/tenant-account-id- 2>&1)"; case "$OUT" in *"leave a namespace only together"*) echo "   ok   the writer cannot just remove a whole pair";; *) echo "   FAIL the writer removes a whole pair: ${OUT:0:200}"; FAIL=$((FAIL+1));; esac
echo; [ "$FAIL" = 0 ] && echo "ALL OK" || echo "FAILURES: $FAIL"; exit "$FAIL"
