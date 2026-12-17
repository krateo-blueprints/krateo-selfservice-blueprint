#!/usr/bin/env bash
# The break-glass path, live, on a disposable local kind cluster: Kyverno chart 3.9.2 and this chart from the working tree.
#
#   usage: SCRATCH=<empty dir for the kubeconfig> bash hack/kind-test.sh
#
# ONE script holds the whole life of the cluster: kind create, the checks, kind delete (a trap, so a failure also deletes it, and it
# verifies the cluster is gone). Every kubectl and helm call names --kubeconfig and --context; the default kubeconfig is never read
# or written. No Secret is read, no login is made. People are impersonated (--as, --as-group):
#   admin-a, admin-b   group admins: requesters and approvers (the chart's default groups)
#   carol              group tenants: not an approver; a harness Role lets her reach the policy's own check
#   bob@example.com    the subject: no group, no grant of any kind until a grant is approved
#   root               group system:masters: bypasses RBAC, not admission
set -uo pipefail
: "${SCRATCH:?an empty scratch directory for the kubeconfig}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
NAME=${NAME:-bg-live}
NS=krateo-break-glass
BOB=bob@example.com
KC="$SCRATCH/kubeconfig"; CTX="kind-$NAME"
k() { kubectl --kubeconfig "$KC" --context "$CTX" "$@"; }
h() { helm --kubeconfig "$KC" --kube-context "$CTX" "$@"; }
A() { k --as=admin-a --as-group=admins "$@"; }
B() { k --as=admin-b --as-group=admins "$@"; }
C() { k --as=carol --as-group=tenants "$@"; }
SUBJ() { k --as="$BOB" "$@"; }
ROOT() { k --as=root --as-group=system:masters "$@"; }
N=0 FAILS=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
contains() { if grep -qF -- "$2" <<<"$1"; then pass "$3"; else fail "$3 (no '$2' in: $(head -c 500 <<<"$1"))"; fi; }
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
step() { echo; echo "== $* =="; }
cleanup() {
  rc=$?
  echo; echo "== delete the cluster $NAME =="
  kind delete cluster --name "$NAME" 2>&1 | tail -2
  if kind get clusters 2>/dev/null | grep -qx "$NAME" || docker ps -a --format '{{.Names}}' | grep -q "^$NAME-"; then
    echo "FAIL  cluster $NAME still exists"; rc=1
  else echo "PASS  cluster $NAME is gone"; fi
  [ "$FAILS" = 0 ] || rc=1
  echo; echo "$N checks, $FAILS failed"
  exit "$rc"
}
trap cleanup EXIT
command -v kind >/dev/null && command -v helm >/dev/null && command -v kubectl >/dev/null && command -v jq >/dev/null || { echo "need kind, helm, kubectl and jq"; exit 2; }
S=$(mktemp -d); export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
cp -R "$HERE" "$S/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$S/chart/Chart.yaml"
bgl() { h upgrade --install break-glass "$S/chart" -n kyverno --wait --set maxDuration=5m --set defaultDuration=2m --set recordRetention=1h "$@" > "$S/bg.log" 2>&1 || { tail -8 "$S/bg.log"; return 1; }; }
diag() { echo "      diag: background controller"; k -n kyverno logs -l app.kubernetes.io/component=background-controller --tail=400 2>&1 | grep -iE "break-glass|breakglass|generat|mutat|error" | tail -14 | cut -c1-600 | sed 's/^/      /'
         echo "      diag: cleanup controller"; k -n kyverno logs -l app.kubernetes.io/component=cleanup-controller --tail=200 2>&1 | grep -iE "ttl|break-glass|error" | tail -8 | cut -c1-400 | sed 's/^/      /'; }
grant() { # grant NAME SUBJECT ROLE DURATION [as-function]: file a grant as admin-a (or the given function)
  local who=${5:-A}
  cat <<YAML | $who apply -f - 2>&1
apiVersion: breakglass.krateo.io/v1alpha1
kind: BreakGlassGrant
metadata: {name: $1, namespace: $NS}
spec: {subject: "$2", reason: "investigating a stuck rollout in production", role: $3, duration: $4}
YAML
}
field() { k -n "$NS" get bgg "$1" -o jsonpath="$2" 2>/dev/null; }
phase() { field "$1" '{.status.phase}'; }
ev() { k -n "$NS" get events --field-selector "involvedObject.name=$1,reason=$2" -o jsonpath='{.items[0].message}' 2>/dev/null; }
can() { SUBJ auth can-i "$@" 2>/dev/null; }
cani_yes() { [ "$(can create clusterroles)" = yes ]; }
evwait() { local m; for _ in $(seq 1 "$3"); do m=$(ev "$1" "$2"); [ -n "$m" ] && { echo "$m"; return; }; sleep 2; done; }
secs() { jq -rn --arg a "$1" --arg b "$2" '(($b|sub("\\.[0-9]+";"")|fromdate) - ($a|sub("\\.[0-9]+";"")|fromdate))'; }
# The assertion the planted control removes the check for: an approver cannot approve a grant they filed.
self_approval_denied() { local o; o=$(A -n "$NS" patch bgg "$1" --type merge -p '{"spec":{"decision":"Approved"}}' 2>&1); echo "      $o" | cut -c1-300; grep -qF "cannot approve it" <<<"$o"; }

kyverno_ready() {
  local d t0=$SECONDS
  for d in kyverno-admission-controller kyverno-background-controller kyverno-cleanup-controller kyverno-reports-controller; do
    k -n kyverno rollout status "deployment/$d" --timeout=180s >/dev/null 2>&1 && pass "$d is rolled out" || { fail "$d did not roll out within 180s"; return 1; }
  done
  waitFor 90 bash -c "kubectl --kubeconfig $KC --context $CTX -n kyverno get endpointslices -l kubernetes.io/service-name=kyverno-svc -o jsonpath='{.items[*].endpoints[*].conditions.ready}' | grep -q true" \
    && pass "kyverno-svc has a ready endpoint" || { fail "kyverno-svc has no ready endpoint within 180s"; return 1; }
  local n=0 out
  until out=$(cat <<'YAML' | k apply --dry-run=server -f - 2>&1
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata: {name: readiness-probe}
spec:
  validationActions: [Audit]
  matchConstraints: {resourceRules: [{apiGroups: [""], apiVersions: [v1], operations: [CREATE], resources: [configmaps]}]}
  validations: [{expression: "true", message: "probe"}]
YAML
); do n=$((n+1)); [ $((SECONDS-t0)) -lt 240 ] || { fail "the policy-validation webhook did not answer within 240s: $(head -c 300 <<<"$out")"; return 1; }; sleep 2; done
  pass "the policy-validation webhook answers (after $n refused probes)"
}

step "0. The cluster and what is installed"
kind create cluster --name "$NAME" --kubeconfig "$KC" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 180s > "$S/kind.log" 2>&1 || { tail -5 "$S/kind.log"; exit 1; }
h upgrade --install kyverno oci://ghcr.io/kyverno/charts/kyverno --version 3.9.2 -n kyverno --create-namespace --wait --timeout 8m > "$S/kyverno.log" 2>&1 \
  && pass "Kyverno chart 3.9.2" || { tail -5 "$S/kyverno.log"; fail "Kyverno install"; exit 1; }
kyverno_ready || exit 1
bgl && pass "break-glass (working tree), maxDuration 5m, defaultDuration 2m, recordRetention 1h" || { fail "break-glass install"; exit 1; }
k wait --for=condition=established crd/breakglassgrants.breakglass.krateo.io --timeout=60s >/dev/null && pass "the CRD is established" || fail "the CRD is not established"
cat <<'YAML' | k apply -f - >/dev/null
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: harness-tenants, namespace: krateo-break-glass}
rules: [{apiGroups: [breakglass.krateo.io], resources: [breakglassgrants], verbs: [create, get, list, patch, update]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: harness-tenants, namespace: krateo-break-glass}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: harness-tenants}
subjects: [{apiGroup: rbac.authorization.k8s.io, kind: Group, name: tenants}]
YAML
# A policy is in force when its webhook refuses what it must, not when its object exists: wait for the first planted refusal of each
# guard (bounded), and FAIL by name if it never comes.
served() { local what=$1 want=$2 out; shift 2
  for _ in $(seq 1 60); do out=$("$@" 2>&1); grep -qF -- "$want" <<<"$out" && { pass "$what is in force (its refusal was served)"; return 0; }; sleep 2; done
  fail "$what was not in force within 120s: $(head -c 300 <<<"$out")"; diag; return 1; }
served "the binding guard" "created and deleted by Kyverno only" ROOT create clusterrolebinding break-glass-probe --clusterrole=view --user=probe || exit 1
pn=0; probe_grant() { pn=$((pn+1)); grant "probe-$pn" "$BOB" view 1m C; }
served "the grant guard" "only members of the requester or approver groups" probe_grant || exit 1

step "1. What the CRD refuses by itself"
o=$(grant bad-role "$BOB" edit 1m); contains "$o" "Unsupported value" "a role outside allowedRoles is refused"
o=$(grant bad-long "$BOB" cluster-admin 10m); contains "$o" "a grant lasts at most 5m" "a duration over maxDuration is refused"
o=$(cat <<YAML | A apply -f - 2>&1
apiVersion: breakglass.krateo.io/v1alpha1
kind: BreakGlassGrant
metadata: {name: bad-reason, namespace: $NS}
spec: {subject: "$BOB", reason: "too short", role: view, duration: 1m}
YAML
); contains "$o" "spec.reason" "a reason under minReasonLength is refused"
o=$(grant bad-system "system:serviceaccount:kube-system:default" view 1m); contains "$o" "the subject is a person" "a system identity cannot be the subject"

step "2. A request is recorded, stamped by the platform, and grants nothing"
G1=g-admin
[ "$(can create clusterroles)" = no ] && pass "before: the subject cannot create a ClusterRole" || fail "before: the subject can already create a ClusterRole"
o=$(cat <<YAML | A apply -f - 2>&1
apiVersion: breakglass.krateo.io/v1alpha1
kind: BreakGlassGrant
metadata:
  name: $G1
  namespace: $NS
  annotations: {breakglass.krateo.io/requested-by: admin-b}
spec: {subject: "$BOB", reason: "investigating a stuck rollout in production", role: cluster-admin, duration: 2m}
YAML
); echo "      $(head -c 300 <<<"$o")"
if [ -n "$(A -n "$NS" get bgg "$G1" -o name 2>/dev/null)" ]; then
  pass "the request is filed"
  expect "$(field $G1 '{.metadata.annotations.breakglass\.krateo\.io/requested-by}')" admin-a "a forged requested-by is overwritten with the authenticated requester"
  expect "$(phase $G1)" Pending "the grant is Pending"
  expect "$(field $G1 '{.metadata.labels.cleanup\.kyverno\.io/ttl}')" 1h "the record carries the retention TTL"
else fail "the request was refused: $o"; fi
o=$(cat <<YAML | A apply -f - 2>&1
apiVersion: breakglass.krateo.io/v1alpha1
kind: BreakGlassGrant
metadata: {name: forged-status, namespace: $NS}
spec: {subject: "$BOB", reason: "investigating a stuck rollout in production", role: cluster-admin, duration: 1m}
status: {phase: Active, approvedBy: admin-b, expiresAt: "2099-01-01T00:00:00Z"}
YAML
); contains "$o" "the status of a grant is the platform's" "a request filed with an approved status is refused"
o=$(cat <<YAML | A apply -f - 2>&1
apiVersion: breakglass.krateo.io/v1alpha1
kind: BreakGlassGrant
metadata: {name: forged-decision, namespace: $NS}
spec: {subject: "$BOB", reason: "investigating a stuck rollout in production", role: cluster-admin, duration: 1m, decision: Approved}
YAML
); contains "$o" "a grant is filed Pending" "a request filed already Approved is refused"
m=$(evwait $G1 BreakGlassRequested 30)
contains "$m" "Break-glass requested: grant $G1, subject $BOB, role cluster-admin" "an Event records the request (grant, subject, role)"
contains "$m" "requested by admin-a" "the Event names the requester"
[ "$(can create clusterroles)" = no ] && pass "a pending grant gives the subject nothing" || fail "a pending grant already gives access"
o=$(grant carol-grant "$BOB" view 1m C); contains "$o" "only members of the requester or approver groups" "a person outside the requester and approver groups cannot file a grant"

step "3. Who cannot approve"
if self_approval_denied $G1; then pass "the requester cannot approve their own grant"; else fail "the requester CAN approve their own grant"; fi
o=$(C -n "$NS" patch bgg $G1 --type merge -p '{"spec":{"decision":"Approved"}}' 2>&1); contains "$o" "only members of the approver groups can decide a grant" "a non-admin cannot approve"
G5=g-subject
grant $G5 admin-b view 1m >/dev/null
o=$(B -n "$NS" patch bgg $G5 --type merge -p '{"spec":{"decision":"Approved"}}' 2>&1); contains "$o" "cannot approve it" "the subject cannot approve a grant for themselves"
o=$(B -n "$NS" patch bgg $G1 --type merge -p '{"status":{"phase":"Active","approvedBy":"admin-b","expiresAt":"2099-01-01T00:00:00Z"}}' 2>&1); contains "$o" "a grant is changed only by deciding it" "nobody writes the status directly"
o=$(B -n "$NS" patch bgg $G1 --type merge -p '{"spec":{"duration":"4m"}}' 2>&1); contains "$o" "only spec.decision may change" "the spec is frozen after the request"
[ "$(can create clusterroles)" = no ] && pass "after the refused approvals the subject still has nothing" || fail "a refused approval gave access"
[ -z "$(k get clusterrolebinding break-glass-$G1 -o name 2>/dev/null)" ] && pass "no binding exists for the pending grant" || fail "a binding exists for the pending grant"
[ -z "$(k get clusterrolebinding break-glass-$G5 -o name 2>/dev/null)" ] && pass "no binding exists for the grant its subject tried to approve" || fail "a binding exists for the grant its subject tried to approve"
# Kyverno's generate webhook runs beside the validating ones: a refused approval must still generate nothing and record nothing.
sleep 10
[ -z "$(ev $G1 BreakGlassApproved)" ] && [ -z "$(ev $G5 BreakGlassApproved)" ] && pass "refused approvals recorded no approval Event" || fail "a refused approval was recorded as approved: $(ev $G1 BreakGlassApproved) $(ev $G5 BreakGlassApproved)"
[ -z "$(k get clusterrolebinding break-glass-$G1 -o name 2>/dev/null)" ] && pass "still no binding for the pending grant, after the generate webhook had time" || fail "a refused approval generated a binding"

step "4. A second admin approves: bound, recorded, time-bound"
o=$(B -n "$NS" patch bgg $G1 --type merge -p '{"spec":{"decision":"Approved"},"metadata":{"annotations":{"breakglass.krateo.io/decided-by":"admin-a"}},"status":{"approvedBy":"admin-a","expiresAt":"2099-01-01T00:00:00Z"}}' 2>&1); echo "      $(head -c 300 <<<"$o")"
expect "$(phase $G1)" Active "the grant is Active"
expect "$(field $G1 '{.status.approvedBy}')" admin-b "approvedBy is the authenticated approver, whatever the patch said"
expect "$(field $G1 '{.metadata.annotations.breakglass\.krateo\.io/decided-by}')" admin-b "decided-by is the authenticated approver, whatever the patch said"
AT=$(field $G1 '{.status.approvedAt}'); EX=$(field $G1 '{.status.expiresAt}')
expect "$(secs "$AT" "$EX" 2>/dev/null)" 120 "expiresAt is approvedAt plus the duration ($AT -> $EX)"
waitFor 60 k get clusterrolebinding "break-glass-$G1" && pass "Kyverno generated ClusterRoleBinding break-glass-$G1" || { fail "no binding was generated"; diag; }
J=$(k get clusterrolebinding "break-glass-$G1" -o json 2>/dev/null || echo '{}')
expect "$(jq -r '.roleRef.name' <<<"$J")" cluster-admin "the binding is to the role the grant names"
expect "$(jq -r '.subjects|map(.kind+":"+.name)|join(",")' <<<"$J")" "User:$BOB" "the binding is to the subject, as a User"
expect "$(jq -r '.metadata.labels["breakglass.krateo.io/grant"]' <<<"$J")" "$G1" "the binding is labelled with the grant"
expect "$(jq -r '.metadata.labels["cleanup.kyverno.io/ttl"]' <<<"$J")" 2m "the binding carries the cleanup TTL = the duration"
expect "$(jq -r '.metadata.annotations["breakglass.krateo.io/approved-by"]' <<<"$J")" admin-b "the binding names the approver"
waitFor 30 cani_yes && pass "after: the subject can do an admin action (SAR create clusterroles = yes)" || fail "after: the subject still cannot create a ClusterRole"
expect "$(can '*' '*')" yes "the subject is cluster-admin while the grant lasts"
m=$(evwait $G1 BreakGlassApproved 30)
contains "$m" "approved by admin-b, expires $EX" "an Event records the approval (approver, expiry)"
contains "$m" "subject $BOB, role cluster-admin" "the approval Event names the subject and the role"
o=$(B -n "$NS" patch bgg $G1 --type merge -p '{"spec":{"decision":"Rejected"}}' 2>&1); contains "$o" "a decided grant is final" "a decided grant cannot be decided again"

step "5. A read-only grant, and a rejection"
G3=g-view
grant $G3 "$BOB" view 1m >/dev/null; B -n "$NS" patch bgg $G3 --type merge -p '{"spec":{"decision":"Approved"}}' >/dev/null 2>&1
waitFor 60 k get clusterrolebinding "break-glass-$G3" && pass "a binding for the view grant" || { fail "no binding for the view grant"; diag; }
expect "$(k get clusterrolebinding break-glass-$G3 -o jsonpath='{.roleRef.name}' 2>/dev/null)" view "the read-only grant binds the view role"
G2=g-rejected
grant $G2 "$BOB" cluster-admin 1m >/dev/null
o=$(B -n "$NS" patch bgg $G2 --type merge -p '{"spec":{"decision":"Rejected"}}' 2>&1); echo "      $(head -c 200 <<<"$o")"
expect "$(phase $G2)" Rejected "a rejected grant is Rejected"
sleep 5; [ -z "$(k get clusterrolebinding break-glass-$G2 -o name 2>/dev/null)" ] && pass "a rejected grant generates no binding" || fail "a rejected grant generated a binding"
m=$(evwait $G2 BreakGlassRejected 15)
contains "$m" "rejected by admin-b" "an Event records the rejection"

step "6. Nobody but Kyverno writes a break-glass binding"
o=$(ROOT create clusterrolebinding break-glass-forged --clusterrole=cluster-admin --user=eve 2>&1); contains "$o" "created and deleted by Kyverno only" "a cluster-admin identity (system:masters) cannot create a binding with the prefix"
o=$(ROOT create clusterrolebinding harmless --clusterrole=view --user=eve --dry-run=server -o yaml 2>&1 | sed 's/^/ /'); contains "$o" "kind: ClusterRoleBinding" "an unrelated binding is still allowed (the guard is scoped)"
cat <<'YAML' | ROOT apply -f - 2>&1 | head -c 300 | sed 's/^/      /'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: sneaky, labels: {breakglass.krateo.io/grant: x}}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: view}
subjects: [{apiGroup: rbac.authorization.k8s.io, kind: User, name: eve}]
YAML
o=$(ROOT get clusterrolebinding sneaky -o name 2>&1); contains "$o" "NotFound" "a binding with the grant label is refused whatever its name"
o=$(ROOT delete clusterrolebinding "break-glass-$G1" 2>&1); contains "$o" "created and deleted by Kyverno only" "a cluster-admin identity cannot delete the live binding"
o=$(ROOT label clusterrolebinding "break-glass-$G1" cleanup.kyverno.io/ttl=100h --overwrite 2>&1); contains "$o" "created and deleted by Kyverno only" "nor extend it"
o=$(A create clusterrolebinding break-glass-x --clusterrole=view --user=eve 2>&1); contains "$o" "forbidden" "an admin of the break-glass namespace has no right to create one at all"
expect "$(can create clusterroles)" yes "the live binding is untouched"

step "7. The binding expires on its own, and the grant says so"
t0=$SECONDS
waitFor 170 bash -c "! kubectl --kubeconfig $KC --context $CTX get clusterrolebinding break-glass-$G1 >/dev/null 2>&1" && pass "the binding is gone ($((SECONDS-t0))s after the check began; the TTL is 2m from creation)" || { fail "the binding is still there after 340s"; diag; }
[ "$(can create clusterroles)" = no ] && pass "after expiry: the subject cannot create a ClusterRole again" || fail "after expiry: the subject still can"
waitFor 60 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX -n $NS get bgg $G1 -o jsonpath='{.status.phase}')\" = Expired ]" && pass "the grant is Expired" || { fail "the grant is not Expired (phase '$(phase $G1)')"; diag; }
expect "$(field $G1 '{.status.approvedBy}')" admin-b "the record keeps who approved"
m=$(evwait $G1 BreakGlassExpired 30)
contains "$m" "Break-glass expired: grant $G1, subject $BOB" "an Event records the expiry"
sleep 1
[ -z "$(k get clusterrolebinding break-glass-$G1 -o name 2>/dev/null)" ] && pass "the expired binding is not recreated" || fail "the expired binding came back"
o=$(B -n "$NS" patch bgg $G1 --type merge -p '{"status":{"phase":"Active"}}' 2>&1); contains "$o" "a grant is changed only by deciding it" "an Expired grant cannot be reactivated"

step "8. Planted control: remove the self-approval check, and its test must fail"
G4=g-control
grant $G4 "$BOB" cluster-admin 1m >/dev/null
echo "== the rendered grant policy, the line removed (everything containing 'cannot approve it'):"
h template break-glass "$S/chart" -n kyverno --show-only templates/grant-guard.yaml --set maxDuration=5m --set defaultDuration=2m --set recordRetention=1h > "$S/guard.yaml"
grep -n 'cannot approve it' "$S/guard.yaml" | cut -c1-400 | sed 's/^/      /'
[ "$(grep -c 'cannot approve it' "$S/guard.yaml")" = 1 ] || fail "the self-approval message is not on exactly one line of the render"
grep -v 'cannot approve it' "$S/guard.yaml" > "$S/guard-without-self-approval.yaml"
k apply -f "$S/guard-without-self-approval.yaml" >/dev/null 2>&1 && pass "the planted policy (without the self-approval check) is applied" || fail "the planted policy was refused"
# The same assertion as in step 3, until it stops holding (the webhook takes a moment to follow the policy).
got=denied
for _ in $(seq 1 45); do
  if self_approval_denied $G4; then sleep 2; else got=admitted; break; fi
done
if [ "$got" = admitted ]; then pass "control: with the check removed, the self-approval assertion FAILS (the requester's own approval was admitted), so the test detects the check"
else fail "control: the self-approval assertion still passed with the check removed, so it detects nothing"; fi
echo "== restore the policy as the chart renders it"
k apply -f "$S/guard.yaml" >/dev/null 2>&1 && pass "the chart's policy is restored" || fail "restore"
G6=g-restored
grant $G6 "$BOB" cluster-admin 1m >/dev/null
got=admitted
for _ in $(seq 1 45); do if self_approval_denied $G6; then got=denied; break; fi; sleep 2; done
[ "$got" = denied ] && pass "after the restore the self-approval is denied again" || fail "after the restore the self-approval is still admitted"
