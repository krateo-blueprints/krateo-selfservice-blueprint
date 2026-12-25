#!/usr/bin/env bash
# End to end on a DISPOSABLE kind cluster: the tenant namespace names the account request it came from (values acceptedRequest).
# Kyverno chart 3.9.2 (v1.19.2) with the platform values from saas. authn is not run: its session Secret is written as authn writes it.
# The account requests and memberships are made by hand from the identity CRDs (IDENTITY_TAG, default 0.24.0; or a folder IDENTITY_CRDS).
# Never reads a Secret's data.   KUBECONFIG=<kind kubeconfig> tenant-onboarding/hack/request-name-e2e.sh
#   1  the whole chain: a person with a membership that names a request that agrees: the new namespace carries the request's uid
#   2  nothing is copied, and the namespace is still made: no annotation on the membership, no request, another uid, another user
#      name, another group, two memberships of the person
#   3  an existing namespace is untouched (no stamp is added, its uid is the same), also by a later sign-in
#   4  the stamp stays across later sign-ins and when the membership and the request are deleted
#   5  nobody but Kyverno's background controller may set, change or remove it
#   6  the reads are lost (the Role removed): what happens to a new person is printed; with the Role back the next sign-in stamps
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"; root="$(cd "$here/.." && pwd)"
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
case "$(kubectl config current-context 2>/dev/null)" in kind-*) ;; *) echo "refusing: not a kind cluster"; exit 2;; esac
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
export HELM_CONFIG_HOME="$WORK/helm/config" HELM_CACHE_HOME="$WORK/helm/cache" HELM_DATA_HOME="$WORK/helm/data"
k() { kubectl "$@"; }
T0=$(date +%s); step() { echo; echo "== [$(( $(date +%s) - T0 ))s] $* =="; }
FAIL=0; RNS=krateo-access-requests; KEY=krateo.io/tenant-request-uid; BG=system:serviceaccount:kyverno:kyverno-background-controller
claim='["oidc","https://issuer.example/realms/x","00000000-0000-0000-0000-000000000001"]'
signin() { k apply -f - >/dev/null <<EOT
apiVersion: v1
kind: Secret
metadata:
  name: $1-clientconfig
  namespace: krateo-system
  labels: {authn.krateo.io/principal: human, authn.krateo.io/username-label: $1}
  annotations:
    authn.krateo.io/username: $1
    authn.krateo.io/strategy: oidc
    authn.krateo.io/claim: '$claim'
    authn.krateo.io/groups: "/tenants"
    e2e.touch: "$(date +%s)-$RANDOM"
type: Opaque
stringData: {kubeconfig: e2e-placeholder-not-a-credential}
EOT
}
nsUid() { k get ns "tenant-$1" -o jsonpath='{.metadata.uid}' 2>/dev/null | cut -c1-8; }
stamp() { k get ns "tenant-$1" -o jsonpath='{.metadata.annotations.krateo\.io/tenant-request-uid}' 2>/dev/null; }
pairId() { k get ns "tenant-$1" -o jsonpath='{.metadata.annotations.krateo\.io/tenant-account-id}' 2>/dev/null; }
waitFor() { local s=$(date +%s); for _ in $(seq 1 "$1"); do [ -n "$(eval "echo $2")" ] && { echo "$(( $(date +%s) - s ))s"; return; }; sleep 1; done; echo ">$1 s"; }
expect() { if [ "$2" = "$3" ]; then echo "   ok   $1: ${2:-<empty>}"; else echo "   FAIL $1: got '$2', want '$3'"; FAIL=$((FAIL+1)); fi; }
inst() { for _ in $(seq 1 12); do helm upgrade --install "$@" --wait --timeout 5m >"$WORK/inst.log" 2>&1 && return 0; sleep 10; done; tail -15 "$WORK/inst.log"; return 1; }
# request <name> <username> [group]: an AccessRequest at status group, prints its uid
request() {
  k apply -f - >/dev/null <<EOT
apiVersion: identity.krateo.io/v1alpha1
kind: AccessRequest
metadata: {name: $1, namespace: $RNS}
spec: {company: made-up, consentProcessing: true, country: IT, decision: Approved, email: "$2@example.invalid", firstName: Made, lastName: Up, source: portal, useCase: test, username: $2}
EOT
  k -n $RNS patch accessrequests.identity.krateo.io "$1" --subresource=status --type merge -p "{\"status\":{\"group\":\"${3:-/tenants}\",\"keycloakUserId\":\"00000000-0000-0000-0000-000000000001\"}}" >/dev/null
  local u; u=$(k -n $RNS get accessrequests.identity.krateo.io "$1" -o jsonpath='{.metadata.uid}' 2>/dev/null)
  [ -n "$u" ] || { echo "FATAL the test could not make the request $1" >&2; exit 2; }
  echo "$u"
}
# membership <name> <username> <request name> <uid annotation or ""> [group]
membership() {
  local ann=""; [ -n "$4" ] && ann="access.krateo.io/access-request-uid: \"$4\""
  k apply -f - >/dev/null <<EOT
apiVersion: identity.krateo.io/v1alpha1
kind: GroupMembership
metadata:
  name: $1
  namespace: $RNS
  labels: {identity.krateo.io/user: $2}
  annotations:
    identity.krateo.io/username: $2
    access.krateo.io/access-request: "$3"
    $ann
spec: {username: $2, group: "${5:-/tenants}", identityProvider: {realm: made-up}, expectedUserId: "00000000-0000-0000-0000-000000000001"}
EOT
}

step "0. Kyverno 3.9.2 with the platform values from saas, the identity CRDs, the chart with acceptedRequest on"
git clone -q --depth 1 --branch "${SAAS_TAG:-v0.7.18}" https://github.com/krateo-platformops/saas "$WORK/saas" 2>/dev/null || { echo "FAIL clone saas"; exit 2; }
helm upgrade --install kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version 3.9.2 -n kyverno --create-namespace \
  -f "$WORK/saas/policies/kyverno/kyverno-values.yaml" --wait --timeout 10m >"$WORK/kyverno.log" 2>&1 || { tail -20 "$WORK/kyverno.log"; exit 2; }
# Kyverno serves, not only installed: the admission controller, its Service endpoint and the policy webhook (hack/wait-kyverno-ready.sh)
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/hack/wait-kyverno-ready.sh" kubectl || exit 1
k create namespace krateo-system >/dev/null; k create namespace $RNS >/dev/null
for c in accessrequests groupmemberships; do
  if [ -n "${IDENTITY_CRDS:-}" ]; then k apply -f "$IDENTITY_CRDS/identity.krateo.io_$c.yaml" >/dev/null || exit 2
  else curl -fsSL "https://raw.githubusercontent.com/krateo-platformops/identity-lifecycle/${IDENTITY_TAG:-0.24.0}/crds/identity.krateo.io_$c.yaml" | k apply -f - >/dev/null || { echo "FAIL identity CRD $c"; exit 2; }; fi
done
k wait --for=condition=Established crd/accessrequests.identity.krateo.io crd/groupmemberships.identity.krateo.io --timeout=60s >/dev/null
mkdir -p "$WORK/new"; cp -R "$root/tenant-onboarding" "$WORK/new/tenant-onboarding"; rm -rf "$WORK/new/tenant-onboarding/hack" "$WORK/new/tenant-onboarding/tests"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$WORK/new/tenant-onboarding/Chart.yaml"; rm -f "$WORK/new/tenant-onboarding/Chart.yaml.bak"
inst tenant-onboarding "$WORK/new/tenant-onboarding" -n krateo-system --set-json 'tenantGroups=["/tenants"]' --set acceptedRequest.enabled=true || exit 2
k -n $RNS get role krateo-tenant-onboarding:kyverno-background-requests -o name; sleep 20
echo "   the controller may list memberships / get requests in $RNS: $(k auth can-i list groupmemberships.identity.krateo.io -n $RNS --as=$BG) / $(k auth can-i get accessrequests.identity.krateo.io -n $RNS --as=$BG); in krateo-system: $(k auth can-i list groupmemberships.identity.krateo.io -n krateo-system --as=$BG); cluster-wide: $(k auth can-i list groupmemberships.identity.krateo.io -A --as=$BG)"
expect "the grant is in the requests' namespace only (list in krateo-system)" "$(k auth can-i list groupmemberships.identity.krateo.io -n krateo-system --as=$BG)" no

step "1. the whole chain"
U1=$(request req-ada ada); membership req-ada-join ada req-ada "$U1"
signin ada; echo "   ada namespace after $(waitFor 90 "\$(nsUid ada)")"
expect "ada: the namespace carries the request's uid" "$(stamp ada)" "$U1"
expect "ada: the account marks are there too (the first write passes the marks rule)" "$(pairId ada)" 00000000-0000-0000-0000-000000000001
expect "ada: the Role binding of the tenant exists" "$([ -n "$(k -n tenant-ada get rolebinding tenant-composition-rolebinding -o name 2>/dev/null)" ] && echo yes)" yes
A_NS=$(nsUid ada)

step "2. nothing is copied, the namespace is still made"
membership req-bob-join bob req-bob ""; request req-bob bob >/dev/null
U=$(request req-cyn cyn); membership req-cyn-join cyn req-cyn "$U"; k -n $RNS delete accessrequests.identity.krateo.io req-cyn >/dev/null
U=$(request req-dia dia); membership req-dia-join dia req-dia "00000000-aaaa-bbbb-cccc-000000000000"
U=$(request req-eddy other); membership req-eddy-join eddy req-eddy "$U"
U=$(request req-foxy foxy /another); membership req-foxy-join foxy req-foxy "$U"
U=$(request req-gina gina); membership req-gina-join gina req-gina "$U"; membership req-gina2-join gina req-gina "$U"
for u in bob cyn dia eddy foxy gina; do signin $u; done
for u in bob cyn dia eddy foxy gina; do echo "   $u namespace after $(waitFor 90 "\$(nsUid $u)")"; done
expect "no annotation on the membership: tenant made, no stamp" "$([ -n "$(nsUid bob)" ] && echo made):$(stamp bob)" "made:"
expect "the request is gone: tenant made, no stamp" "$([ -n "$(nsUid cyn)" ] && echo made):$(stamp cyn)" "made:"
expect "another uid: tenant made, no stamp" "$([ -n "$(nsUid dia)" ] && echo made):$(stamp dia)" "made:"
expect "another user name in the request: tenant made, no stamp" "$([ -n "$(nsUid eddy)" ] && echo made):$(stamp eddy)" "made:"
expect "another group in the request: tenant made, no stamp" "$([ -n "$(nsUid foxy)" ] && echo made):$(stamp foxy)" "made:"
expect "two memberships of the person: tenant made, no stamp" "$([ -n "$(nsUid gina)" ] && echo made):$(stamp gina)" "made:"

step "3. an existing namespace is untouched"
k apply -f - >/dev/null <<EOT
apiVersion: v1
kind: Namespace
metadata: {name: tenant-hal, labels: {krateo.io/tenant: "true", krateo.io/tenant-user: hal}, annotations: {krateo.io/tenant-username: hal}}
EOT
H_NS=$(nsUid hal); U=$(request req-hal hal); membership req-hal-join hal req-hal "$U"
signin hal; sleep 30; signin hal; sleep 20
expect "hal: no stamp is added" "$(stamp hal)" ""
expect "hal: the namespace is the same one" "$(nsUid hal)" "$H_NS"
expect "hal: the owner's mark is still there" "$(k get ns tenant-hal -o jsonpath='{.metadata.annotations.krateo\.io/tenant-username}')" hal

step "4. the stamp stays"
signin ada; sleep 25
k -n $RNS delete groupmemberships.identity.krateo.io req-ada-join >/dev/null; k -n $RNS delete accessrequests.identity.krateo.io req-ada >/dev/null
signin ada; sleep 25; signin ada; sleep 15
expect "ada: the stamp is the same after later sign-ins and after the request and membership are deleted" "$(stamp ada)" "$U1"
expect "ada: the namespace is the same one" "$(nsUid ada)" "$A_NS"
expect "ada: the account marks are still there" "$(pairId ada)" 00000000-0000-0000-0000-000000000001

step "5. nobody else may change it"
mine() { k --as=alice --as-group=system:masters "$@" 2>&1; }
r=$(mine annotate ns tenant-ada "$KEY=changed" --overwrite); echo "   change: $(echo "$r" | head -1 | cut -c1-150)"; expect "an administrator cannot change it" "$(stamp ada)" "$U1"
r=$(mine annotate ns tenant-ada "$KEY-"); expect "an administrator cannot remove it" "$(stamp ada)" "$U1"
r=$(mine annotate ns tenant-hal "$KEY=made-up"); expect "an administrator cannot add it to an existing namespace" "$(stamp hal)" ""
r=$(mine create namespace tenant-zed); r=$(mine annotate ns tenant-zed "$KEY=made-up"); expect "nor on a namespace of their own making" "$(stamp zed)" ""

step "6. the reads are lost (the Role removed), then back"
k -n $RNS get role krateo-tenant-onboarding:kyverno-background-requests -o yaml > "$WORK/role.yaml"
k -n $RNS delete role krateo-tenant-onboarding:kyverno-background-requests >/dev/null; sleep 5
echo "   the controller may list memberships now: $(k auth can-i list groupmemberships.identity.krateo.io -n $RNS --as=$BG)"
U=$(request req-ivy ivy); membership req-ivy-join ivy req-ivy "$U"; signin ivy; sleep 40
echo "   OBSERVED with the Role removed: ivy namespace='$(nsUid ivy)' stamp='$(stamp ivy)'"
python3 - "$WORK/role.yaml" <<'PY'
import sys,yaml
d=yaml.safe_load(open(sys.argv[1]))
for f in ("resourceVersion","uid","creationTimestamp","managedFields"): d["metadata"].pop(f,None)
yaml.safe_dump(d,open(sys.argv[1],"w"))
PY
k apply -f "$WORK/role.yaml" >/dev/null; sleep 5
expect "the Role is back" "$(k auth can-i list groupmemberships.identity.krateo.io -n $RNS --as=$BG)" yes
U=$(request req-joan joan); membership req-joan-join joan req-joan "$U"; signin joan; signin ivy
echo "   joan namespace after $(waitFor 90 "\$(nsUid joan)"); ivy namespace after $(waitFor 90 "\$(nsUid ivy)")"
expect "with the Role back the next new person is stamped" "$(stamp joan)" "$U"
echo "   OBSERVED ivy after the Role is back: namespace='$(nsUid ivy)' stamp='$(stamp ivy)' (ivy's own request is req-ivy)"

echo; [ "$FAIL" = 0 ] && echo "REQUEST-NAME E2E: ALL EXPECTATIONS HELD" || echo "REQUEST-NAME E2E: $FAIL FAILED"
exit $FAIL
