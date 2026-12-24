#!/usr/bin/env bash
# The break-glass path, live, on a disposable local kind cluster: this chart from the working tree. No Kyverno, no webhook: the
# policies are ValidatingAdmissionPolicies in the API server.
#
#   usage: SCRATCH=<empty dir for the kubeconfig> bash hack/kind-test.sh
#
# ONE script holds the whole life of the cluster: kind create, the checks, kind delete (a trap, so a failure also deletes it, and it
# verifies the cluster is gone). Every kubectl and helm call names --kubeconfig and --context; the default kubeconfig is never read or
# written. No Secret is read and no login is made: the only Secrets are dummies the test plants and checks the NAMES of. People are
# impersonated (--as, --as-group):
#   admin-a            group admins: files grants, revokes
#   admin-b            groups admins + krateo:loa:2: the second person, step-up done
#   admin-c            group admins: no step-up
#   admin-d            group /admins (10c only: the full-path spelling of the admin group)
#   admin-a + krateo:principal:delegated (DA), admin-b + loa + delegated (DB): an admin's delegated credential: decides nothing
#   mallory            group harness: may WRITE grants by RBAC (a harness binding) but is not an admin: the policy must refuse her
#   pam-user           the identity of a gateway-forwarded request: no group of its own; the test adds krateo:pam:<grant>:<uid>
#   root               group system:masters: bypasses RBAC, not admission
set -uo pipefail
: "${SCRATCH:?an empty scratch directory for the kubeconfig}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
NAME=${NAME:-bg-live}
CRED=krateo-pam-credentials
REL_NS=krateo-system
KC="$SCRATCH/kubeconfig"; CTX="kind-$NAME"
k() { kubectl --kubeconfig "$KC" --context "$CTX" "$@"; }
h() { helm --kubeconfig "$KC" --kube-context "$CTX" "$@"; }
A() { k --as=admin-a --as-group=admins "$@"; }
B() { k --as=admin-b --as-group=admins --as-group=krateo:loa:2 "$@"; }
C() { k --as=admin-c --as-group=admins "$@"; }
M() { k --as=mallory --as-group=harness "$@"; }
DA() { k --as=admin-a --as-group=admins --as-group=krateo:principal:delegated "$@"; }
DB() { k --as=admin-b --as-group=admins --as-group=krateo:loa:2 --as-group=krateo:principal:delegated "$@"; }
ROOT() { k --as=root --as-group=system:masters "$@"; }
gid() { k get grants "$1" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
grp() { echo "krateo:pam:$1:$(gid "$1")"; }   # the group of the LIVE grant: krateo:pam:<name>:<uid>
PAMG() { local grp=$1; shift; k --as=pam-user --as-group="$grp" "$@"; }
PAM() { local g=$1; shift; PAMG "$(grp "$g")" "$@"; }
N=0 FAILS=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
ev() { echo "      evidence: $(echo "$*" | tr '\n' ' ' | cut -c1-420)"; }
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
command -v kind >/dev/null && command -v helm >/dev/null && command -v kubectl >/dev/null && command -v jq >/dev/null && command -v openssl >/dev/null && command -v yq >/dev/null || { echo "need kind, helm, kubectl, jq, yq and openssl"; exit 2; }
S=$(mktemp -d); export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
cp -R "$HERE" "$S/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$S/chart/Chart.yaml"
HSET=(--set pamHop.serviceAccount.name=gw-pam-hop --set testing.allowShortDurations=true --set controller.intervalSeconds=3)
install() { h upgrade --install break-glass "$S/chart" -n "$REL_NS" --create-namespace --wait --timeout 5m "${HSET[@]}" "$@" > "$S/bg.log" 2>&1 || { tail -8 "$S/bg.log"; return 1; }; }

# expect_refused <label> <needle> <cmd...>: the command fails and its message carries the needle.
expect_refused() { local label=$1 needle=$2 out; shift 2
  out=$("$@" 2>&1); local rc=$?
  if [ $rc -ne 0 ] && grep -qF -- "$needle" <<<"$out"; then pass "$label"; ev "$out"; else fail "$label (rc=$rc, no '$needle' in: $(head -c 400 <<<"$out"))"; fi; }
# expect_ok <label> <cmd...>
expect_ok() { local label=$1 out; shift
  if out=$("$@" 2>&1); then pass "$label"; ev "$out"; else fail "$label ($(head -c 400 <<<"$out"))"; fi; }
# until_refused <what> <needle> <cmd...>: a policy is in force when its refusal is SERVED; poll (bounded) for it.
until_refused() { local what=$1 needle=$2 out; shift 2
  for _ in $(seq 1 60); do out=$("$@" 2>&1); grep -qF -- "$needle" <<<"$out" && { pass "$what is in force (its refusal was served)"; return 0; }; sleep 2; done
  fail "$what was not in force within 120s: $(head -c 300 <<<"$out")"; return 1; }
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
phase() { k get grants "$1" -o jsonpath='{.status.phase}' 2>/dev/null; }
has_secret() { k -n "$CRED" get secrets -o name 2>/dev/null | grep -qx "secret/pam-$1"; }   # names only
has_crb() { [ -n "$(k get clusterrolebinding -l "breakglass.krateo.io/grant=$1" -o name 2>/dev/null)" ]; }
grant_yaml() { # name requester scope duration
cat <<Y
apiVersion: breakglass.krateo.io/v1alpha1
kind: Grant
metadata: {name: $1}
spec: {requester: $2, reason: "investigating a stuck rollout in production", scope: $3, duration: $4}
Y
}
approve_patch() { echo "{\"status\":{\"phase\":\"Approved\",\"approvedBy\":\"$1\"}}"; }
status_patch() { local who=$1 g=$2 p=$3; "$who" patch grants "$g" --subresource=status --type=merge -p "$p"; }
plant_secret() { ROOT -n "$CRED" create secret generic "pam-$1" --from-literal=planted=dummy >/dev/null 2>&1; }
logs() { k -n "$REL_NS" logs deploy/break-glass-controller --tail=30 2>&1 | cut -c1-240 | sed 's/^/      controller: /'; }

step "0. The cluster and the chart"
kind create cluster --name "$NAME" --kubeconfig "$KC" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 180s > "$S/kind.log" 2>&1 || { tail -5 "$S/kind.log"; exit 1; }
install && pass "break-glass installed (testing.allowShortDurations=true, controller interval 3s)" || { fail "break-glass install"; exit 1; }
k wait --for=condition=established crd/grants.breakglass.krateo.io --timeout=60s >/dev/null && pass "the CRD is established" || fail "the CRD is not established"
k -n "$REL_NS" rollout status deploy/break-glass-controller --timeout=240s >/dev/null 2>&1 && pass "the controller is rolled out" || { fail "the controller did not roll out"; logs; exit 1; }
cat <<'Y' | k apply -f - >/dev/null
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: harness-grant-writers}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: krateo-break-glass-grants}
subjects: [{apiGroup: rbac.authorization.k8s.io, kind: Group, name: harness}]
Y
grant_yaml probe admin-b cluster-admin 40s > "$S/probe.yaml"
until_refused "the grant policy" "spec.requester must be the authenticated user" A create --dry-run=server -f "$S/probe.yaml" || exit 1

step "1. Everyday admins hold nothing privileged"
out=$(A get nodes 2>&1); echo "$out" | grep -q Forbidden && { pass "admin-a (group admins) cannot read nodes"; ev "$out"; } || fail "admin-a can read nodes: $out"
out=$(B get nodes 2>&1); echo "$out" | grep -q Forbidden && { pass "admin-b (admins + krateo:loa:2) cannot read nodes"; ev "$out"; } || fail "admin-b can read nodes: $out"
n=$(k get clusterrolebindings,rolebindings -A -o json | jq '[.items[] | select(.subjects // [] | any(.name | test("^admins$|^admin-[abc]$")))] | map(select(.roleRef.name | test("^(cluster-admin|admin|edit|view)$"))) | length')
[ "$n" = 0 ] && { pass "no binding gives the admin group or an admin a privileged role (found $n)"; } || fail "$n privileged binding(s) name the admin identities"

step "2. What the CRD refuses by itself"
expect_refused "a name with a dot is refused (a DNS-1123 label, not a subdomain)" "DNS-1123 label" A create -f <(grant_yaml has.dot admin-a view 1m)
expect_refused "an upper-case name is refused" "1123" A create -f <(grant_yaml Bad-Name admin-a view 1m)
expect_refused "a 64-character name is refused" "at most 63" A create -f <(grant_yaml "a$(printf 'b%.0s' $(seq 1 63))" admin-a view 1m)
expect_refused "a blank reason is refused" "spec.reason" A create -f - <<'Y'
apiVersion: breakglass.krateo.io/v1alpha1
kind: Grant
metadata: {name: blank}
spec: {requester: admin-a, reason: "   ", scope: view, duration: 1m}
Y
expect_refused "no reason is refused" "reason" A create -f - <<'Y'
apiVersion: breakglass.krateo.io/v1alpha1
kind: Grant
metadata: {name: noreason}
spec: {requester: admin-a, scope: view, duration: 1m}
Y
expect_refused "5h is refused (the ceiling is 4h)" "lasts from" A create -f <(grant_yaml toolong admin-a view 5h)
expect_refused "5s is refused (the floor is 10s with the test override, 1m without)" "lasts from" A create -f <(grant_yaml tooshort admin-a view 5s)
expect_refused "a scope that is not declared is refused" "Unsupported value" A create -f <(grant_yaml noscope admin-a root 1m)

step "3. Who may file (the policy)"
expect_refused "filing for someone else is refused" "spec.requester must be the authenticated user" A create -f <(grant_yaml forged admin-b cluster-admin 40s)
expect_refused "a non-admin with the RBAC to write grants is refused" "only a member of the group admins" M create -f <(grant_yaml m1 mallory cluster-admin 40s)
expect_refused "a delegated credential of an admin is refused to file a grant (agents prepare, a person decides)" "only a member of the group admins" DA create -f <(grant_yaml d1 admin-a cluster-admin 40s)

step "4. (a)-(c) Four eyes"
G1=g1
expect_ok "admin-a files grant $G1 (requester admin-a, cluster-admin, 45s)" A create -f <(grant_yaml $G1 admin-a cluster-admin 45s)
waitFor 30 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants $G1 -o jsonpath='{.status.phase}')\" = Requested ]" && pass "the controller stamped $G1 Requested" || fail "$G1 was not stamped Requested"
expect_refused "the spec is immutable (even for system:masters)" "immutable" ROOT patch grants $G1 --type=merge -p '{"spec":{"scope":"view"}}'
# (a) the requester, even WITH the step-up group, cannot approve: the only thing that stops it is the rule.
expect_refused "(a) the requester's self-approval is refused (even with the step-up group)" "a requester can never approve their own grant" \
  k --as=admin-a --as-group=admins --as-group=krateo:loa:2 patch grants $G1 --subresource=status --type=merge -p "$(approve_patch admin-a)"
# (b) a second admin without the step-up group
expect_refused "(b) a second admin WITHOUT krateo:loa:2 is refused" "approving needs the step-up group krateo:loa:2" status_patch C $G1 "$(approve_patch admin-c)"
expect_refused "a non-admin cannot approve" "approving needs membership of the group admins" status_patch M $G1 "$(approve_patch mallory)"
expect_refused "a delegated credential cannot approve, even of a second admin WITH the step-up group" "approving needs membership of the group admins" status_patch DB $G1 "$(approve_patch admin-b)"
expect_refused "an approver cannot record someone else as approvedBy" "approvedBy must be the approver's own username" status_patch B $G1 "$(approve_patch admin-a)"
expect_refused "an approver cannot set Active" "only the break-glass controller may set a grant's phase to Active or Expired" status_patch B $G1 '{"status":{"phase":"Active","approvedBy":"admin-b"}}'
expect_refused "an approver cannot set the expiry" "an approval sets only phase and approvedBy" status_patch B $G1 '{"status":{"phase":"Approved","approvedBy":"admin-b","expiresAt":"2099-01-01T00:00:00Z"}}'
[ "$(phase $G1)" = Requested ] && pass "$G1 is still Requested after the refusals" || fail "$G1 is $(phase $G1) after refusals"
has_crb $G1 && fail "a binding exists for $G1 before approval" || pass "no binding exists for $G1 before approval"
# (d) planted control, part 1: before approval the pam group does nothing.
out=$(PAM $G1 get nodes 2>&1); echo "$out" | grep -q Forbidden && { pass "(d, control) the pam group of a not-yet-approved grant is forbidden"; ev "$out"; } || fail "(d, control) $out"
plant_secret $G1; has_secret $G1 && pass "a dummy Secret pam-$G1 is planted in $CRED (name check only)" || fail "could not plant Secret pam-$G1"
# (c)
expect_ok "(c) a second admin WITH krateo:loa:2 (admin-b) approves $G1" status_patch B $G1 "$(approve_patch admin-b)"
waitFor 30 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants $G1 -o jsonpath='{.status.phase}')\" = Active ]" && pass "(c) $G1 is Active" || { fail "(c) $G1 did not become Active"; logs; }
ev "$(k get grants $G1 -o jsonpath='phase={.status.phase} approvedBy={.status.approvedBy} approvedAt={.status.approvedAt} expiresAt={.status.expiresAt}')"
UID1=$(gid $G1)
waitFor 30 bash -c "kubectl --kubeconfig $KC --context $CTX get clusterrolebinding pam-$G1-$UID1" || { fail "(c) no binding pam-$G1-$UID1 appeared"; logs; }
out=$(k get clusterrolebinding pam-$G1-$UID1 -o json 2>&1)
case "$UID1" in ????????-????-????-????-????????????) pass "(c) the grant's uid is a lower-case UUID: $UID1";; *) fail "(c) uid shape: $UID1";; esac
subj=$(jq -c '.subjects' <<<"$out" 2>/dev/null)
[ "$subj" = '[{"apiGroup":"rbac.authorization.k8s.io","kind":"Group","name":"krateo:pam:'$G1:$UID1'"}]' ] && pass "(c) the binding's ONLY subject is Group krateo:pam:$G1:$UID1" || fail "(c) subjects: $subj"
ev "$(jq -c '{name:.metadata.name,roleRef,subjects}' <<<"$out")"
# (d)
out=$(PAM $G1 get nodes 2>&1); rc=$?
[ $rc = 0 ] && pass "(d) pam-user presenting group krateo:pam:$G1:<uid> can read nodes" || fail "(d) $out"; ev "$out"
out=$(k --as=pam-user get nodes 2>&1); echo "$out" | grep -q Forbidden && { pass "(d, planted control) the same request WITHOUT the group is forbidden"; ev "$out"; } || fail "(d, control) $out"
out=$(k --as=pam-user --as-group=krateo:pam:other get nodes 2>&1); echo "$out" | grep -q Forbidden && pass "(d, control) another grant's group is forbidden" || fail "(d, control) $out"
out=$(k --as=pam-user --as-group="krateo:pam:$G1" get nodes 2>&1); echo "$out" | grep -q Forbidden && pass "(d, control) the OLD group shape krateo:pam:$G1 (no uid) is forbidden" || fail "(d, control) old shape: $out"
out=$(A get nodes 2>&1); echo "$out" | grep -q Forbidden && pass "admin-a, the requester, still holds nothing while $G1 is active" || fail "admin-a can read nodes: $out"
# (e) expiry
step "5. (e) Expiry"
t0=$SECONDS
waitFor 90 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants $G1 -o jsonpath='{.status.phase}')\" = Expired ]" && pass "(e) $G1 is Expired (after $((SECONDS-t0))s more)" || { fail "(e) $G1 is $(phase $G1)"; logs; }
has_crb $G1 && fail "(e) the binding pam-$G1 is still there" || pass "(e) the binding pam-$G1 is gone"
waitFor 15 bash -c "! kubectl --kubeconfig $KC --context $CTX -n $CRED get secrets -o name | grep -qx secret/pam-$G1"; has_secret $G1 && fail "(e) Secret pam-$G1 is still there" || pass "(e) Secret pam-$G1 is gone"
out=$(PAM $G1 get nodes 2>&1); echo "$out" | grep -q Forbidden && { pass "(e) the elevated action is forbidden again"; ev "$out"; } || fail "(e) $out"
expect_refused "an expired grant cannot be brought back" "only a Requested grant is approved" status_patch B $G1 '{"status":{"phase":"Approved","approvedBy":"admin-b"}}'
ev "$(k get grants $G1 -o jsonpath='phase={.status.phase} expiresAt={.status.expiresAt}')"

step "6. (f) Revoke"
G2=g2
A create -f <(grant_yaml $G2 admin-a cluster-admin 4m) >/dev/null 2>&1 || fail "could not file $G2"
B patch grants $G2 --subresource=status --type=merge -p "$(approve_patch admin-b)" >/dev/null 2>&1 || fail "could not approve $G2"
waitFor 30 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants $G2 -o jsonpath='{.status.phase}')\" = Active ]" && pass "$G2 is Active" || { fail "$G2 did not become Active"; logs; }
plant_secret $G2
waitFor 30 bash -c "kubectl --kubeconfig $KC --context $CTX get clusterrolebinding pam-$G2-$(gid $G2)" || { fail "no binding pam-$G2 appeared"; logs; }
PAM $G2 get nodes >/dev/null 2>&1 && pass "(f) the elevated action works while $G2 is Active" || fail "(f) the elevated action does not work while Active"
expect_refused "a revoker cannot record someone else as revokedBy" "revokedBy must be the revoker's own username" status_patch A $G2 '{"status":{"phase":"Revoked","revokedBy":"admin-b"}}'
expect_refused "a non-admin cannot revoke" "revoking needs membership of the group admins" status_patch M $G2 '{"status":{"phase":"Revoked","revokedBy":"mallory"}}'
expect_ok "(f) admin-a revokes $G2" status_patch A $G2 '{"status":{"phase":"Revoked","revokedBy":"admin-a"}}'
waitFor 30 bash -c "! kubectl --kubeconfig $KC --context $CTX get clusterrolebinding pam-$G2-$(gid $G2)" && pass "(f) the binding pam-$G2 is gone" || { fail "(f) the binding pam-$G2 is still there"; logs; }
waitFor 15 bash -c "! kubectl --kubeconfig $KC --context $CTX -n $CRED get secrets -o name | grep -qx secret/pam-$G2"; has_secret $G2 && fail "(f) Secret pam-$G2 is still there" || pass "(f) Secret pam-$G2 is gone"
out=$(PAM $G2 get nodes 2>&1); echo "$out" | grep -q Forbidden && { pass "(f) the elevated action is forbidden again"; ev "$out"; } || fail "(f) $out"
# A credential written AFTER the revoke (authn issuing late) is swept on the next pass.
plant_secret $G2; waitFor 30 bash -c "! kubectl --kubeconfig $KC --context $CTX -n $CRED get secrets -o name | grep -qx secret/pam-$G2" && pass "a Secret written after the revoke is removed" || fail "a late Secret survived the revoke"
ev "$(k get grants $G2 -o jsonpath='phase={.status.phase} revokedBy={.status.revokedBy}')"

step "6b. A re-created grant is another group (the certificate of the first one is dead)"
# G1 is Expired; its object, its uid and its group G1grp are what a copied certificate would present.
G1grp="krateo:pam:$G1:$UID1"
ROOT delete grants $G1 --wait=true >/dev/null 2>&1 && pass "grant $G1 deleted" || fail "could not delete $G1"
# Plant a STALE binding of the old uid under the grant's label, as if the garbage collector had not run: the sweep must remove it.
ROOT create clusterrolebinding pam-$G1-$UID1 --clusterrole=cluster-admin --group="$G1grp" >/dev/null 2>&1 || fail "could not plant the stale binding"
ROOT label clusterrolebinding pam-$G1-$UID1 breakglass.krateo.io/grant=$G1 breakglass.krateo.io/grant-uid=$UID1 >/dev/null 2>&1
waitFor 30 bash -c "! kubectl --kubeconfig $KC --context $CTX get clusterrolebinding pam-$G1-$UID1" && pass "the orphan binding of the deleted grant is removed (no grant object needed)" || { fail "orphan binding pam-$G1-$UID1 survived"; logs; }
A create -f <(grant_yaml $G1 admin-a cluster-admin 2m) >/dev/null 2>&1 || fail "could not re-create $G1"
B patch grants $G1 --subresource=status --type=merge -p "$(approve_patch admin-b)" >/dev/null 2>&1 || fail "could not approve the re-created $G1"
waitFor 30 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants $G1 -o jsonpath='{.status.phase}')\" = Active ]" && pass "the re-created $G1 is Active" || { fail "the re-created $G1 did not become Active"; logs; }
UID1B=$(gid $G1); G1bgrp="krateo:pam:$G1:$UID1B"
[ -n "$UID1B" ] && [ "$UID1B" != "$UID1" ] && [ "$G1bgrp" != "$G1grp" ] && pass "the re-created grant has a new uid, so a different group (G1 != G2)" || fail "uid/group unchanged: $UID1 -> $UID1B"
waitFor 30 bash -c "kubectl --kubeconfig $KC --context $CTX get clusterrolebinding pam-$G1-$UID1B" || { fail "no binding pam-$G1-$UID1B"; logs; }
out=$(PAMG "$G1bgrp" get nodes 2>&1); [ $? = 0 ] && pass "(control) the NEW group $G1bgrp can read nodes" || fail "(control) new group: $out"
out=$(PAMG "$G1grp" get nodes 2>&1); echo "$out" | grep -q Forbidden && { pass "the OLD group of the first grant is DENIED, though the grant name is the same"; ev "$out"; } || fail "old group works: $out"
out=$(k --as=pam-user --as-group="$G1grp" auth can-i get nodes 2>/dev/null); [ "$out" = no ] && pass "SubjectAccessReview for the old group: no" || fail "can-i old group: $out"
out=$(k --as=pam-user --as-group="$G1bgrp" auth can-i get nodes 2>/dev/null); [ "$out" = yes ] && pass "(control) SubjectAccessReview for the new group: yes" || fail "can-i new group: $out"
n=$(k get clusterrolebindings -o json | jq --arg g "$G1grp" '[.items[]|select(.subjects//[]|any(.name==$g))]|length')
[ "$n" = 0 ] && pass "no binding names the old group any more" || fail "$n binding(s) still name the old group"
n=$(k get clusterrolebindings -o json | jq '[.items[]|select(.subjects//[]|any(.name|test("^krateo:pam:[^:]+$")))]|length')
[ "$n" = 0 ] && pass "no binding names the old shape krateo:pam:<name>" || fail "$n binding(s) use the old shape"
ROOT delete grants $G1 --wait=true >/dev/null 2>&1; waitFor 30 bash -c "! kubectl --kubeconfig $KC --context $CTX get clusterrolebinding pam-$G1-$UID1B" && pass "deleting the grant while Active removes its binding" || fail "binding of the deleted active grant survived"

step "6c. The group prefix is a chart value (certGroupPrefix)"
G7=g7; PFX="krateo:pam:prod:"
A create -f <(grant_yaml $G7 admin-a cluster-admin 4m) >/dev/null 2>&1 || fail "could not file $G7"
B patch grants $G7 --subresource=status --type=merge -p "$(approve_patch admin-b)" >/dev/null 2>&1 || fail "could not approve $G7"
waitFor 30 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants $G7 -o jsonpath='{.status.phase}')\" = Active ]" && pass "$G7 is Active" || { fail "$G7 did not become Active"; logs; }
UID7=$(gid $G7); DEF="krateo:pam:$G7:$UID7"; PROD="${PFX}$G7:$UID7"
waitFor 30 bash -c "kubectl --kubeconfig $KC --context $CTX get clusterrolebinding pam-$G7-$UID7" || fail "no binding for $G7"
PAMG "$DEF" get nodes >/dev/null 2>&1 && pass "(default prefix) $DEF can read nodes" || fail "default group does not work"
install --set certGroupPrefix=$PFX && pass "helm upgrade with certGroupPrefix=$PFX" || fail "upgrade with a prefix"
waitFor 40 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get clusterrolebinding pam-$G7-$UID7 -o jsonpath='{.subjects[0].name}')\" = '$PROD' ]" && pass "the binding's subject is now $PROD" || { fail "subject did not change to $PROD"; logs; }
PAMG "$PROD" get nodes >/dev/null 2>&1 && pass "the prefixed group $PROD can read nodes" || fail "prefixed group does not work"
out=$(PAMG "$DEF" get nodes 2>&1); echo "$out" | grep -q Forbidden && pass "(control) the DEFAULT-prefix group is forbidden under the configured prefix" || fail "default group still works: $out"
install && pass "helm upgrade back to the default prefix" || fail "upgrade back"
waitFor 40 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get clusterrolebinding pam-$G7-$UID7 -o jsonpath='{.subjects[0].name}')\" = '$DEF' ]" && pass "the binding is back on $DEF" || { fail "subject did not return"; logs; }
out=$(PAMG "$PROD" get nodes 2>&1); echo "$out" | grep -q Forbidden && pass "(control) the prefixed group is forbidden again" || fail "prefixed group still works: $out"
A patch grants $G7 --subresource=status --type=merge -p '{"status":{"phase":"Revoked","revokedBy":"admin-a"}}' >/dev/null 2>&1 || true

step "7. Deny"
G3=g3; A create -f <(grant_yaml $G3 admin-a view 1m) >/dev/null 2>&1
expect_refused "denying needs the step-up group" "denying needs the step-up group krateo:loa:2" status_patch C $G3 '{"status":{"phase":"Denied","deniedBy":"admin-c"}}'
expect_ok "admin-b denies $G3" status_patch B $G3 '{"status":{"phase":"Denied","deniedBy":"admin-b"}}'
sleep 5; has_crb $G3 && fail "a denied grant has a binding" || pass "a denied grant has no binding"

step "7b. The step-up refusals carry the marker the portal reads"
# The frontend's own grammar (ui/src/stepup/stepUpGate.ts parseStepUpRequired): `krateo:step-up-required acr=<acr> capability=<cap>;`
# preceded by whitespace or the start of the message, then the text shown to the person.
MARK='(^|[[:space:]])krateo:step-up-required acr=[^[:space:]]+ capability=[^[:space:];]+[[:space:]]*;'
G6=g6; A create -f <(grant_yaml $G6 admin-a view 1m) >/dev/null 2>&1
out=$(status_patch C $G6 "$(approve_patch admin-c)" 2>&1); grep -qE -- "$MARK" <<<"$out" && grep -qF "acr=gold capability=break-glass-approve;" <<<"$out" && pass "the approve refusal for a missing step-up group carries the marker (acr=gold, capability=break-glass-approve)" || fail "approve refusal has no marker: $out"; ev "$out"
out=$(status_patch C $G6 '{"status":{"phase":"Denied","deniedBy":"admin-c"}}' 2>&1); grep -qE -- "$MARK" <<<"$out" && grep -qF "acr=gold capability=break-glass-deny;" <<<"$out" && pass "the deny refusal for a missing step-up group carries the marker (capability=break-glass-deny)" || fail "deny refusal has no marker: $out"; ev "$out"
out=$(k --as=admin-a --as-group=admins --as-group=krateo:loa:2 patch grants $G6 --subresource=status --type=merge -p "$(approve_patch admin-a)" 2>&1); grep -qE -- "$MARK" <<<"$out" && fail "a refusal that is NOT about step-up carries the marker: $out" || pass "the requester's self-approval refusal carries no step-up marker (the marker means only 'step up')"
# Planted control: with stepUpAcr empty the policy has no marker, so the assertion above fails on it; then the chart's render is restored.
h template break-glass "$S/chart" -n "$REL_NS" "${HSET[@]}" --set stepUpAcr= -s templates/grant-policy.yaml | k replace -f - >/dev/null 2>&1 && pass "(control) the policy is re-applied with stepUpAcr empty" || fail "could not plant the control"
nomark=no; for _ in $(seq 1 60); do
  out=$(status_patch C $G6 "$(approve_patch admin-c)" 2>&1); grep -qF "approving needs the step-up group" <<<"$out" && ! grep -qE -- "$MARK" <<<"$out" && { nomark=yes; break; }; sleep 2; done
[ $nomark = yes ] && pass "(control) without stepUpAcr the refusal has NO marker, so the marker assertion has teeth" || fail "(control) the marker survived stepUpAcr empty: $out"
h template break-glass "$S/chart" -n "$REL_NS" "${HSET[@]}" -s templates/grant-policy.yaml | k replace -f - >/dev/null 2>&1 && pass "the policy is restored from the chart's render" || fail "restore"
for _ in $(seq 1 60); do out=$(status_patch C $G6 "$(approve_patch admin-c)" 2>&1); grep -qE -- "$MARK" <<<"$out" && break; sleep 2; done
grep -qE -- "$MARK" <<<"$out" && pass "the marker is served again after the restore" || fail "the marker did not come back: $out"
A patch grants $G6 --type=merge -p '{}' >/dev/null 2>&1

step "7c. The refusal's HTTP status: an authorization denial is 403 (the portal reads the step-up marker only there), a shape denial is 422"
# kubectl -v=6 logs the response status of the request; the error line names the reason. Both must agree with the policy's `reason`.
expect_http() { local label=$1 code=$2 reason=$3 needle=$4 out; shift 4
  out=$("$@" -v=6 2>&1)
  # An Invalid refusal from the CRD's own validation (the spec's immutability is also a CRD rule) prints as `The Grant "x" is invalid: ...`, not as
  # `Error from server (Invalid)`; a policy's Invalid denial prints the latter. Either way the HTTP status line above is what is asserted.
  local errre="Error from server \($reason\)"; [ "$reason" = Invalid ] && errre="Error from server \(Invalid\)|is invalid:"
  if grep -qE "status=\"$code |(PATCH|POST|PUT) [^ ]+ $code " <<<"$out" && grep -qE "$errre" <<<"$out" && grep -qF -- "$needle" <<<"$out"; then pass "$label"; ev "$(grep -E 'Error from server|is invalid:' <<<"$out")"
  else fail "$label (want $code $reason with '$needle'; got: $(grep -E 'status=|Error from server| [0-9]{3} ' <<<"$out" | head -c 500))"; fi; }
G8=g8; A create -f <(grant_yaml $G8 admin-a view 1m) >/dev/null 2>&1
waitFor 30 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants $G8 -o jsonpath='{.status.phase}')\" = Requested ]" || fail "$G8 was not stamped Requested"
expect_http "an admin WITHOUT the step-up group approving is a 403 Forbidden carrying the step-up marker" 403 Forbidden "krateo:step-up-required acr=gold capability=break-glass-approve;" \
  C patch grants $G8 --subresource=status --type=merge -p "$(approve_patch admin-c)"
expect_http "an admin WITHOUT the step-up group denying is a 403 Forbidden carrying the step-up marker" 403 Forbidden "krateo:step-up-required acr=gold capability=break-glass-deny;" \
  C patch grants $G8 --subresource=status --type=merge -p '{"status":{"phase":"Denied","deniedBy":"admin-c"}}'
expect_http "the requester approving their own grant (with the step-up group) is a 403 Forbidden" 403 Forbidden "a requester can never approve their own grant" \
  k --as=admin-a --as-group=admins --as-group=krateo:loa:2 patch grants $G8 --subresource=status --type=merge -p "$(approve_patch admin-a)"
expect_http "a non-admin approving is a 403 Forbidden" 403 Forbidden "approving needs membership of the group admins" \
  M patch grants $G8 --subresource=status --type=merge -p "$(approve_patch mallory)"
expect_http "a spec change is a 422 Invalid" 422 Invalid "immutable" \
  ROOT patch grants $G8 --type=merge -p '{"spec":{"scope":"view","duration":"2m"}}'
A patch grants $G8 --type=merge -p '{}' >/dev/null 2>&1
ROOT delete grants $G8 --wait=false >/dev/null 2>&1

step "8. The credential namespace"
sa() { echo "system:serviceaccount:$1:$2"; }
can() { k auth can-i "$@" 2>/dev/null; }
for spec in "gw-pam-hop get yes" "gw-pam-hop list no" "gw-pam-hop watch no" "gw-pam-hop create no" "gw-pam-hop delete no"; do set -- $spec
  r=$(can "$2" secrets -n $CRED --as="$(sa $REL_NS $1)"); [ "$r" = "$3" ] && pass "pam-hop $2 secrets in $CRED: $r" || fail "pam-hop $2 secrets: got $r want $3"; done
for spec in "get yes" "create yes" "delete no" "list no" "watch no" "update no"; do set -- $spec
  r=$(can "$1" secrets -n $CRED --as="$(sa $REL_NS authn)"); [ "$r" = "$2" ] && pass "authn $1 secrets in $CRED: $r" || fail "authn $1 secrets: got $r want $2"; done
for spec in "get no" "list no" "delete yes"; do set -- $spec
  r=$(can "$1" secrets -n $CRED --as="$(sa $REL_NS break-glass-controller)"); [ "$r" = "$2" ] && pass "controller $1 secrets in $CRED: $r" || fail "controller $1 secrets: got $r want $2"; done
# The gateway's read of a grant: get only. SubjectAccessReviews as the gateway's ServiceAccount.
for spec in "get grants yes" "list grants no" "watch grants no" "update grants no" "patch grants no" "create grants no" "delete grants no" "get grants:status no" "update grants:status no" "patch grants:status no"; do set -- $spec
  # grants:status means the status SUBRESOURCE (kubectl reads "grants/status" as the object named status of grants).
  res=${2%%:*}; sub=; [ "$res" != "$2" ] && sub="--subresource=${2##*:}"
  r=$(can "$1" "$res" $sub --as="$(sa $REL_NS gw-pam-hop)"); [ "$r" = "$3" ] && pass "pam-hop $1 $2: $r" || fail "pam-hop $1 $2: got $r want $3"; done
# Control for the subresource form: the admin group does hold patch on grants/status, so a "no" above is not a malformed question.
r=$(can patch grants --subresource=status --as=admin-a --as-group=admins); [ "$r" = yes ] && pass "(control) the admin group may patch grants/status, so the subresource check can answer yes" || fail "(control) subresource check: $r"
# The approver's status right is get and patch: not patch or update of the grant itself (so no spec), and not update (PUT) of the subresource.
for spec in "patch grants" "update grants" "update grants:status"; do set -- $spec; res=${2%%:*}; sub=; [ "$res" != "$2" ] && sub="--subresource=${2##*:}"
  r=$(can "$1" "$res" $sub --as=admin-a --as-group=admins); [ "$r" = no ] && pass "the admin group may not $1 $2: no" || fail "the admin group $1 $2: got $r want no"; done
# Planted control: without the binding the gateway cannot get a grant, so the "yes" above is the binding's doing.
k delete clusterrolebinding krateo-break-glass-pam-hop-grants >/dev/null 2>&1; sleep 2
r=$(can get grants --as="$(sa $REL_NS gw-pam-hop)"); [ "$r" = no ] && pass "(control) with the binding removed the gateway cannot get grants" || fail "(control) the gateway still gets grants: $r"
h template break-glass "$S/chart" -n "$REL_NS" "${HSET[@]}" -s templates/rbac.yaml | k apply -f - >/dev/null 2>&1; sleep 2
r=$(can get grants --as="$(sa $REL_NS gw-pam-hop)"); [ "$r" = yes ] && pass "the binding is restored from the render and the gateway gets grants again" || fail "restore: $r"
for who in "admin-a --as-group=admins" "admin-b --as-group=admins --as-group=krateo:loa:2" "pam-user --as-group=krateo:pam:g1"; do
  r=$(can get secrets -n $CRED --as=$who); [ "$r" = no ] && pass "$who get secrets in $CRED: no" || fail "$who can read secrets in $CRED"; done

step "9. (g) The CSR policy"
mkcsr() { openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout /dev/null -subj "$1" 2>/dev/null | base64 | tr -d '\n'; }
csr() { # name subject signer
cat <<Y | ROOT create -f - >/dev/null
apiVersion: certificates.k8s.io/v1
kind: CertificateSigningRequest
metadata: {name: $1}
spec: {request: $(mkcsr "$2"), signerName: $3, usages: [client auth], expirationSeconds: 600}
Y
}
csr pam-evil "/CN=krateo:pam:user:mallory/O=krateo:pam:g1:00000000-0000-0000-0000-000000000000" kubernetes.io/kube-apiserver-client && pass "a CSR with subject CN=krateo:pam:user:mallory O=krateo:pam:g1:<uid> exists (creating it is not what is refused)" || fail "could not create the CSR"
expect_refused "(g) approval of the krateo:pam: CSR by a non-authn requester (even system:masters) is refused" "approved by authn only" ROOT certificate approve pam-evil
csr plain "/CN=ordinary" kubernetes.io/kube-apiserver-client
expect_refused "(g, consequence) any kube-apiserver-client approval by non-authn is refused, the subject is not what is checked" "approved by authn only" ROOT certificate approve plain
csr other "/CN=other" example.com/other-signer
expect_ok "(g, scope) approval for another signer is not touched" ROOT certificate approve other
expect_ok "(g, control) authn's ServiceAccount approves the krateo:pam: CSR" k --as="$(sa $REL_NS authn)" --as-group=system:masters certificate approve pam-evil
ev "$(ROOT get csr pam-evil -o jsonpath='conditions={.status.conditions[*].type}')"

step "9b. The controller's binding writes are limited to its own (krateo-break-glass-bindings)"
CTRL() { k --as="$(sa $REL_NS break-glass-controller)" "$@"; }
LBL_OK='{"breakglass.krateo.io/grant":"probe","breakglass.krateo.io/grant-uid":"u1"}'
bind_yaml() { # <name> <roleKind> <roleName> <subjects json> [labels json]: a ClusterRoleBinding; the controller's own shape with the defaults
cat <<Y
{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRoleBinding","metadata":{"name":"$1","labels":${5-$LBL_OK}},
 "roleRef":{"apiGroup":"rbac.authorization.k8s.io","kind":"$2","name":"$3"},"subjects":$4}
Y
}
GOODSUBJ='[{"apiGroup":"rbac.authorization.k8s.io","kind":"Group","name":"krateo:pam:probe:u1"}]'
k get validatingadmissionpolicy krateo-break-glass-bindings >/dev/null 2>&1 && pass "the binding policy is installed" || fail "the binding policy is not installed"
# A ClusterRole with no rules: bindable by anyone, so the refusal below is the policy's and not RBAC's escalation check.
printf '%s\n' '{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"empty-probe"},"rules":[]}' | k apply -f - >/dev/null 2>&1 || fail "could not create the empty ClusterRole"
bind_yaml pam-probe-u1 ClusterRole empty-probe "$GOODSUBJ" > "$S/bind-outside.yaml"
until_refused "the binding policy" "the break-glass controller may bind only the roles" CTRL create --dry-run=server -f "$S/bind-outside.yaml"
# Create and delete straight away: the controller's own orphan sweep would remove a binding whose grant does not exist within one pass.
create_then_delete() { local out
  for _ in 1 2 3; do
    out=$(CTRL create -f <(bind_yaml pam-probe-u1 ClusterRole krateo-break-glass-view "$GOODSUBJ") 2>&1) || { echo "create: $out"; return 1; }
    out="$out; $(CTRL delete clusterrolebinding pam-probe-u1 2>&1)" && { echo "$out"; return 0; }
  done; echo "$out"; return 1; }
expect_ok "(a) the controller creates a correctly shaped binding (named pam-<grant>-<uid>, both labels, a declared role, the one matching group) and deletes it" create_then_delete
# (b) what it must not do. The throwaway belongs to the test's admin, not to the controller.
ROOT create clusterrolebinding throwaway-probe --clusterrole=empty-probe --group=probe-nobody >/dev/null 2>&1 && pass "(setup) the test's admin creates a throwaway ClusterRoleBinding" || fail "could not create the throwaway"
expect_refused "(b) the controller cannot delete a ClusterRoleBinding it does not own" "may delete only a binding it made" CTRL delete clusterrolebinding throwaway-probe
k get clusterrolebinding throwaway-probe >/dev/null 2>&1 && pass "(b) the throwaway ClusterRoleBinding is still there" || fail "(b) the throwaway is gone"
expect_refused "(b) the controller cannot delete a cluster-admin binding" "may delete only a binding it made" CTRL delete clusterrolebinding cluster-admin --dry-run=server
ROOT label clusterrolebinding throwaway-probe breakglass.krateo.io/grant=probe >/dev/null 2>&1
expect_refused "(b) a grant label alone is not enough: the name must start with pam-" "may delete only a binding it made" CTRL delete clusterrolebinding throwaway-probe
# DELETE mirrors CREATE: the name must be pam-<grant>-<uid> from the binding's own labels, both labels present. throwaway-probe is
# labelled grant=probe above; each case below relabels or renames it so only ONE of the three conditions fails.
ROOT label clusterrolebinding throwaway-probe breakglass.krateo.io/grant-uid=u1 >/dev/null 2>&1
expect_refused "(b) a name that does not match its labels is refused (both labels set, name throwaway-probe)" "may delete only a binding it made" CTRL delete clusterrolebinding throwaway-probe
ROOT create clusterrolebinding pam-probe-nouid --clusterrole=empty-probe --group=probe-nobody >/dev/null 2>&1 && ROOT label clusterrolebinding pam-probe-nouid breakglass.krateo.io/grant=probe >/dev/null 2>&1 && pass "(setup) pam-probe-nouid: pam-* name, grant label, NO grant-uid label" || fail "could not create pam-probe-nouid"
expect_refused "(b) a pam-* binding without the grant-uid label is refused" "may delete only a binding it made" CTRL delete clusterrolebinding pam-probe-nouid
ROOT create clusterrolebinding pam-probe-u9 --clusterrole=empty-probe --group=probe-nobody >/dev/null 2>&1 && ROOT label clusterrolebinding pam-probe-u9 breakglass.krateo.io/grant=probe breakglass.krateo.io/grant-uid=u1 >/dev/null 2>&1 && pass "(setup) pam-probe-u9: both labels, but the name is not pam-probe-u1" || fail "could not create pam-probe-u9"
expect_refused "(b) a pam-* binding whose name differs from pam-<grant>-<uid> of its labels is refused" "may delete only a binding it made" CTRL delete clusterrolebinding pam-probe-u9
for b in pam-probe-nouid pam-probe-u9; do k get clusterrolebinding $b >/dev/null 2>&1 && pass "(b) $b is still there" || fail "(b) $b is gone"; done
expect_refused "(b) a roleRef outside the declared scopes is refused" "may bind only the roles" CTRL create --dry-run=server -f "$S/bind-outside.yaml"
expect_refused "(b) a second subject is refused" "may bind only one Group" CTRL create --dry-run=server -f <(bind_yaml pam-probe-u1 ClusterRole krateo-break-glass-view '[{"apiGroup":"rbac.authorization.k8s.io","kind":"Group","name":"krateo:pam:probe:u1"},{"apiGroup":"rbac.authorization.k8s.io","kind":"Group","name":"extra"}]')
expect_refused "(b) a group that does not match the labels is refused" "may bind only one Group" CTRL create --dry-run=server -f <(bind_yaml pam-probe-u1 ClusterRole krateo-break-glass-view '[{"apiGroup":"rbac.authorization.k8s.io","kind":"Group","name":"krateo:pam:probe:other"}]')
expect_refused "(b) a User subject is refused" "may bind only one Group" CTRL create --dry-run=server -f <(bind_yaml pam-probe-u1 ClusterRole krateo-break-glass-view '[{"apiGroup":"rbac.authorization.k8s.io","kind":"User","name":"krateo:pam:probe:u1"}]')
expect_refused "(b) a binding whose name is not pam-<grant>-<uid> is refused" "may create only a binding named" CTRL create --dry-run=server -f <(bind_yaml other-name ClusterRole krateo-break-glass-view "$GOODSUBJ")
expect_refused "(b) a binding without the labels is refused" "may create only a binding named" CTRL create --dry-run=server -f <(bind_yaml pam-probe-u1 ClusterRole krateo-break-glass-view "$GOODSUBJ" '{}')
# The controller also holds delete on RoleBindings in every namespace (so a moved or removed scope cannot leave an access with no end): only this
# policy limits it there, so a foreign RoleBinding in ANOTHER namespace must be refused too, with no scope naming a Role (the default values).
ROOT create rolebinding foreign-rb -n kube-public --clusterrole=empty-probe --group=probe-nobody >/dev/null 2>&1 && pass "(setup) a foreign RoleBinding in kube-public" || fail "could not create the foreign RoleBinding"
expect_refused "(b) the controller cannot delete a RoleBinding in another namespace (no scope names a Role)" "may delete only a binding it made" CTRL delete rolebinding foreign-rb -n kube-public
k -n kube-public get rolebinding foreign-rb >/dev/null 2>&1 && pass "(b) the foreign RoleBinding is still there" || fail "(b) the foreign RoleBinding is gone"
expect_refused "(b) the controller cannot create a RoleBinding to the cluster's view either" "" CTRL create -n kube-public -f <(printf '%s\n' '{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"RoleBinding","metadata":{"name":"pam-probe-u1","namespace":"kube-public","labels":{"breakglass.krateo.io/grant":"probe","breakglass.krateo.io/grant-uid":"u1"}},"roleRef":{"apiGroup":"rbac.authorization.k8s.io","kind":"ClusterRole","name":"krateo-break-glass-view"},"subjects":[{"apiGroup":"rbac.authorization.k8s.io","kind":"Group","name":"krateo:pam:probe:u1"}]}')
expect_refused "(b) a binding to the cluster's own ClusterRole view is refused (RBAC or the policy)" "" CTRL create --dry-run=server -f <(bind_yaml pam-probe-u1 ClusterRole view "$GOODSUBJ")
# (c) nobody else is touched by the policy.
expect_ok "(c) a non-controller identity (system:masters) creates a binding of the same unshaped kind" ROOT create clusterrolebinding unshaped-probe --clusterrole=empty-probe --user=probe-nobody
expect_ok "(c) the same identity deletes a ClusterRoleBinding that is not pam-* and has no label" ROOT delete clusterrolebinding unshaped-probe
expect_ok "(c) and deletes the throwaway the controller was refused" ROOT delete clusterrolebinding throwaway-probe
expect_ok "(c) the same identity deletes the foreign RoleBinding the controller was refused" ROOT delete rolebinding foreign-rb -n kube-public
k delete clusterrole empty-probe >/dev/null 2>&1

step "9c. Admin groups are a list: both spellings of a group are accepted"
# Step 7b replaced the grant policy by hand (kubectl replace), so helm's server-side apply meets that manager: take the fields back.
install --force-conflicts --set 'adminGroups={admins,/admins}' && pass "helm upgrade with adminGroups=[admins, /admins]" || fail "upgrade with two admin groups"
admin_d() { k --as=admin-d --as-group=/admins "$@"; }
grant_yaml probe-m mallory view 1m > "$S/probe-m.yaml"
until_refused "the grant policy under two admin groups" "only a member of one of the groups admins, /admins" M create --dry-run=server -f "$S/probe-m.yaml"
expect_ok "a member of the full-path group files a grant (dry run)" admin_d create --dry-run=server -f <(grant_yaml probe-d admin-d view 1m)
expect_ok "(control) a member of the bare group still files one" A create --dry-run=server -f <(grant_yaml probe-a admin-a view 1m)
expect_refused "(control) a member of neither is refused by the policy" "only a member of one of the groups admins, /admins" M create --dry-run=server -f "$S/probe-m.yaml"
install --force-conflicts && pass "helm upgrade back to the default admin group" || fail "upgrade back"
until_refused "the single-group wording" "only a member of the group admins" M create --dry-run=server -f "$S/probe-m.yaml"

step "10. Planted control: remove the self-approval rule and the test must fail"
G4=g4; A create -f <(grant_yaml $G4 admin-a view 60s) >/dev/null 2>&1
k get validatingadmissionpolicy krateo-break-glass-grants -o json \
  | jq '.spec.validations |= map(select(.message != "a requester can never approve their own grant")) | del(.metadata.managedFields)' | k replace -f - >/dev/null 2>&1 && pass "the self-approval rule is removed from the live policy" || fail "could not remove the rule"
adm=no; for _ in $(seq 1 60); do
  out=$(k --as=admin-a --as-group=admins --as-group=krateo:loa:2 patch grants $G4 --subresource=status --type=merge -p "$(approve_patch admin-a)" 2>&1) && { adm=yes; break; }; sleep 2; done
[ $adm = yes ] && { pass "(control) without the rule the requester's self-approval is ADMITTED, so assertion (a) has teeth"; ev "$out"; } || fail "(control) self-approval was still refused with the rule removed: $out"
A patch grants $G4 --subresource=status --type=merge -p '{"status":{"phase":"Revoked","revokedBy":"admin-a"}}' >/dev/null 2>&1
# helm does not repair drift inside an unchanged manifest, so the policy is re-applied from the chart's own render.
h template break-glass "$S/chart" -n "$REL_NS" "${HSET[@]}" -s templates/grant-policy.yaml | k replace -f - >/dev/null 2>&1 && pass "the policy is re-applied from the chart's render, restoring the rule" || fail "re-apply"
G5=g5; A create -f <(grant_yaml $G5 admin-a view 60s) >/dev/null 2>&1
until_refused "the restored self-approval rule" "a requester can never approve their own grant" \
  k --as=admin-a --as-group=admins --as-group=krateo:loa:2 patch grants $G5 --subresource=status --type=merge -p "$(approve_patch admin-a)"
step "11. The admin page: who can read it, and what its request form writes"
# The portal's widget kinds and snowplow's RESTAction kind are stand-in CRDs here (the real ones belong to the frontend and snowplow);
# what is real is this chart's Role and RoleBinding, and the API server's own answers to impersonated people.
standin() { # <Kind> <plural> <group> <version>
  cat <<Y | ROOT apply -f - >/dev/null
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: $2.$3}
spec:
  group: $3
  scope: Namespaced
  names: {kind: $1, listKind: $1List, plural: $2, singular: $(echo "$1" | tr 'A-Z' 'a-z')}
  versions:
    - name: $4
      served: true
      storage: true
      schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}
Y
  k wait --for=condition=Established "crd/$2.$3" --timeout=60s >/dev/null
}
for kp in Flex:flexes PageHeader:pageheaders Button:buttons Table:tables Form:forms; do standin "${kp%%:*}" "${kp##*:}" widgets.templates.krateo.io v1beta1; done
standin RESTAction restactions templates.krateo.io v1
install --set portal.enabled=true && pass "break-glass upgraded with portal.enabled=true (the page objects are accepted)" || fail "upgrade with the page failed"
ALICE() { k --as=alice --as-group=tenants --as-group=system:authenticated "$@"; }
CAROL() { k --as=carol --as-group=system:authenticated "$@"; }
ADMIN() { k --as=admin-a --as-group=admins --as-group=system:authenticated "$@"; }
can_() { local who=$1; shift; "$who" auth can-i "$@" 2>/dev/null; }
WG=widgets.templates.krateo.io
objs=(flexes.$WG/page-break-glass pageheaders.$WG/breakglass-header buttons.$WG/breakglass-new tables.$WG/breakglass-table forms.$WG/breakglass-request-form restactions.templates.krateo.io/breakglass-admin-list restactions.templates.krateo.io/breakglass-admin-form)
want_all() { local who=$1 want=$2 label=$3 bad=0 o r
  for o in "${objs[@]}"; do
    r=$(can_ "$who" get "$o" -n "$REL_NS"); [ "$r" = "$want" ] || { bad=1; echo "      $label get $o: got '$r' want '$want'"; }
  done
  [ $bad = 0 ] && pass "$label: every page object and RESTAction answers $want" || fail "$label: a page object answered otherwise"; }
want_all ADMIN yes "an admin"
[ "$(can_ ADMIN list flexes.widgets.templates.krateo.io -n $REL_NS)" = yes ] && pass "an admin may list flexes (the sidebar's discovery)" || fail "an admin cannot list flexes"
want_all ALICE no "a tenant (alice)"
want_all CAROL no "a signed-in user with no tenant (carol)"
[ "$(can_ ALICE list flexes.widgets.templates.krateo.io -n $REL_NS)" = no ] && pass "a tenant cannot list flexes, so no menu entry" || fail "a tenant can list flexes"
[ "$(can_ CAROL list flexes.widgets.templates.krateo.io -n $REL_NS)" = no ] && pass "a signed-in user cannot list flexes" || fail "a signed-in user can list flexes"
[ "$(can_ ADMIN get restactions.templates.krateo.io/other -n $REL_NS)" = no ] && pass "the page's Role is by name: an admin cannot get another RESTAction through it" || fail "the page's Role is not by name"
for v in create update patch delete; do
  [ "$(can_ ADMIN $v flexes.widgets.templates.krateo.io -n $REL_NS)" = no ] && pass "the page's Role grants no $v on widgets" || fail "an admin may $v widgets"
done
[ "$(can_ ADMIN get secrets -n $REL_NS)" = no ] && pass "the page's Role reads no Secret" || fail "an admin can read Secrets in $REL_NS"
# Planted control: bind the page Role to system:authenticated and the tenant check must FAIL, then restore.
k -n $REL_NS create rolebinding planted-page-readers --role krateo-break-glass-page-reader --group system:authenticated >/dev/null 2>&1 && pass "(control) the page Role is bound to system:authenticated" || fail "could not plant the binding"
sleep 3
[ "$(can_ ALICE get flexes.widgets.templates.krateo.io/page-break-glass -n $REL_NS)" = yes ] && pass "(control) with the planted binding the tenant CAN read the page, so the tenant check has teeth" || fail "(control) the tenant check cannot fail"
k -n $REL_NS delete rolebinding planted-page-readers >/dev/null 2>&1; sleep 3
[ "$(can_ ALICE get flexes.widgets.templates.krateo.io/page-break-glass -n $REL_NS)" = no ] && pass "the planted binding is removed and the tenant is refused again" || fail "the tenant can still read the page"

# What the request form writes: the field names come from the RENDERED form, then become a real Grant filed by an admin.
h template break-glass "$S/chart" -n "$REL_NS" "${HSET[@]}" --set portal.enabled=true -s templates/portal/widgets.yaml > "$S/widgets.yaml"
names=$(yq 'select(.kind == "Form") | .spec.widgetData.actions.rest[0].payloadToOverride[].name' "$S/widgets.yaml" | sort | tr '\n' ' ')
[ "$names" = "metadata.name spec.duration spec.reason spec.requester spec.scope " ] && pass "the form overrides exactly metadata.name, spec.requester, spec.scope, spec.reason, spec.duration" || fail "the form's overrides are: $names"
form_grant() { # <name> <requester> : the object the form's POST builds, with scope/reason/duration as the form's fields
  cat <<Y
apiVersion: breakglass.krateo.io/v1alpha1
kind: Grant
metadata: {name: $1}
spec: {requester: $2, scope: view, reason: "from the request form", duration: 1m}
Y
}
expect_ok "an admin files the form's grant as herself (requester = signed-in user)" A create -f <(form_grant bg-admin-a-1 admin-a)
expect_refused "the form's grant with a different requester is refused by the policy" "spec.requester must be the authenticated user" A create -f <(form_grant bg-forged-1 admin-b)
expect_refused "a tenant cannot file the form's grant at all" "forbidden" ALICE create -f <(form_grant bg-alice-1 alice)
k delete grants bg-admin-a-1 --ignore-not-found >/dev/null 2>&1

step "12. The controller is never silent: a view grant on a loaded cluster, the heartbeat, the liveness probe"
# The demo condition (a view-only scope, many CRDs and ClusterRoleBindings, a blackholed aggregated API): the binding must appear on the
# first Active pass and the controller must say so.
{ for i in $(seq 1 150); do cat <<Y
---
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: t${i}s.g$((i % 20)).example.io}
spec: {group: g$((i % 20)).example.io, scope: Namespaced, names: {plural: t${i}s, singular: t${i}, kind: T${i}}, versions: [{name: v1, served: true, storage: true, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: load-$i}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: view}
subjects: [{kind: Group, name: load-$i, apiGroup: rbac.authorization.k8s.io}]
Y
done; cat <<'Y'
---
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: clusterrolebindings.shadow.example.io}
spec: {group: shadow.example.io, scope: Cluster, names: {plural: clusterrolebindings, singular: clusterrolebinding, kind: ClusterRoleBinding, shortNames: [crb], categories: [all]}, versions: [{name: v1, served: true, storage: true, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}]}
---
apiVersion: v1
kind: Service
metadata: {name: blackhole, namespace: default}
spec: {type: ExternalName, externalName: 10.255.255.1}
---
apiVersion: apiregistration.k8s.io/v1
kind: APIService
metadata: {name: v1.blackhole.example.io}
spec: {group: blackhole.example.io, version: v1, groupPriorityMinimum: 100, versionPriority: 10, insecureSkipTLSVerify: true, service: {name: blackhole, namespace: default, port: 443}}
Y
} | ROOT apply -f - >/dev/null 2>&1 && pass "the cluster is loaded (150 CRDs, 150 bindings, a CRD shadowing clusterrolebindings, an unreachable aggregated API)" || fail "could not load the cluster"
G12=g12
A create -f <(grant_yaml $G12 admin-a view 3m) >/dev/null 2>&1 || fail "could not file $G12"
B patch grants $G12 --subresource=status --type=merge -p "$(approve_patch admin-b)" >/dev/null 2>&1 || fail "could not approve $G12"
waitFor 60 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants $G12 -o jsonpath='{.status.phase}')\" = Active ]" && pass "$G12 (scope view) is Active" || { fail "$G12 did not become Active"; logs; }
UID12=$(gid $G12)
waitFor 15 bash -c "kubectl --kubeconfig $KC --context $CTX get clusterrolebinding pam-$G12-$UID12" && pass "the binding appears within 30s of Active, on the loaded cluster" || { fail "no binding pam-$G12-$UID12 within 30s of Active"; logs; }
log12=$(k -n "$REL_NS" logs deploy/break-glass-controller --tail=200 2>&1)
grep -q "grant $G12: bound group" <<<"$log12" && pass "the controller logged the binding" || fail "no 'bound group' line for $G12"
grep -Eq "pass [0-9]+: [0-9]+ grants, [0-9]+ active, [0-9]+ bound, [0-9]+ errors" <<<"$log12" && pass "the controller logs a pass summary" || fail "no pass summary in the log"
ev "$(grep 'pass [0-9]' <<<"$log12" | tail -2)"
PROBE='[ $(( $(date +%s) - $(stat -c %Y /tmp/heartbeat) )) -lt 300 ]'
k -n "$REL_NS" exec deploy/break-glass-controller -- sh -c "$PROBE" && pass "the liveness probe command passes while the loop runs" || fail "the liveness probe command fails on a healthy loop"
# Planted control: a stale heartbeat (a stalled loop) must fail the probe command. The command is run on a COPY of the file whose time is moved back, so the
# running loop (which touches /tmp/heartbeat every pass) cannot refresh it between the change and the probe.
STALE=${PROBE//\/tmp\/heartbeat/\/tmp\/heartbeat-stale}
k -n "$REL_NS" exec deploy/break-glass-controller -- sh -c 'cp /tmp/heartbeat /tmp/heartbeat-stale && touch -d "@$(( $(date +%s) - 3600 ))" /tmp/heartbeat-stale' >/dev/null 2>&1 \
  && pass "a copy of the heartbeat file was made stale" || fail "could not make a stale copy of the heartbeat file"
k -n "$REL_NS" exec deploy/break-glass-controller -- sh -c "$STALE" >/dev/null 2>&1 && fail "(control) a stale heartbeat passed the probe" || pass "(control) a stale heartbeat fails the probe command"
k -n "$REL_NS" exec deploy/break-glass-controller -- sh -c 'rm -f /tmp/heartbeat-stale' >/dev/null 2>&1 || true
waitFor 15 k -n "$REL_NS" exec deploy/break-glass-controller -- sh -c "$PROBE" && pass "the next pass refreshes the heartbeat" || fail "the heartbeat was not refreshed"
A patch grants $G12 --subresource=status --type=merge -p '{"status":{"phase":"Revoked","revokedBy":"admin-a"}}' >/dev/null 2>&1 || true

step "13. The view scope never reaches Secrets, even where the cluster's own view does"
# Some managed Kubernetes services label a wide ClusterRole aggregate-to-view; the cluster's `view` then reads everything. Plant exactly that.
ROOT apply -f - >/dev/null 2>&1 <<'Y'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: provider-wide-view, labels: {rbac.authorization.k8s.io/aggregate-to-view: "true"}}
rules: [{apiGroups: ["*"], resources: ["*"], verbs: [get, list, watch]}]
Y
waitFor 60 bash -c "kubectl --kubeconfig $KC --context $CTX get clusterrole view -o json | jq -e '[.rules[] | select(.resources == [\"*\"])] | length > 0' >/dev/null" \
  && pass "the cluster's own view now carries the planted wide rule (aggregated)" || fail "the aggregation did not reach the cluster's view"
ROOT -n default create secret generic probe-secret --from-literal=planted=dummy >/dev/null 2>&1
ROOT -n default create deployment probe-dep --image=registry.k8s.io/pause:3.10 >/dev/null 2>&1
ROOT create clusterrolebinding control-view --clusterrole=view --user=ctl-user >/dev/null 2>&1
waitFor 30 k --as=ctl-user -n default get secret probe-secret -o name \
  && pass "(control) binding the cluster's own view WOULD read a Secret (its name is listed)" || fail "(control) the cluster's view did not read the planted Secret: the test has no teeth"
G13=g13; A create -f <(grant_yaml $G13 admin-a view 3m) >/dev/null 2>&1 || fail "could not file $G13"
B patch grants $G13 --subresource=status --type=merge -p "$(approve_patch admin-b)" >/dev/null 2>&1 || fail "could not approve $G13"
waitFor 60 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants $G13 -o jsonpath='{.status.phase}')\" = Active ]" && pass "$G13 (scope view) is Active" || fail "$G13 did not become Active: $(logs)"
[ "$(k get clusterrolebinding "pam-$G13-$(gid $G13)" -o jsonpath='{.roleRef.name}' 2>/dev/null)" = krateo-break-glass-view ] && pass "the binding of the scope view names krateo-break-glass-view, not the cluster's view" || fail "the binding names another role"
expect_refused "a grant for view can NOT read a Secret on this cluster" "forbidden" PAM $G13 -n default get secret probe-secret -o name
expect_ok "a grant for view can read a Deployment" PAM $G13 -n default get deployment probe-dep -o name
[ "$(PAM $G13 auth can-i get secrets -n default 2>/dev/null)" = no ] && pass "can-i get secrets (scope view): no" || fail "can-i get secrets (scope view) is not no"
[ "$(PAM $G13 auth can-i create pods/exec -n default 2>/dev/null)" = no ] && pass "can-i create pods/exec (scope view): no" || fail "can-i create pods/exec (scope view) is not no"
A patch grants $G13 --subresource=status --type=merge -p '{"status":{"phase":"Revoked","revokedBy":"admin-a"}}' >/dev/null 2>&1 || true

step "13b. The render guard on a live cluster, and the run-time check"
cat > "$S/wide-scope.yaml" <<'Y'
scopes:
  - {name: wide, clusterRole: provider-wide-view}
Y
expect_refused "the render refuses a scope whose live role reads Secrets (a lookup against this cluster)" "reaches Secrets" h upgrade --install break-glass "$S/chart" -n "$REL_NS" --dry-run=server "${HSET[@]}" -f "$S/wide-scope.yaml"
cat > "$S/agg-scope.yaml" <<'Y'
scopes:
  - {name: view, clusterRole: view}
Y
expect_refused "the render refuses the cluster's aggregated view (static, naming the way out)" "krateo-break-glass-view" h upgrade --install break-glass "$S/chart" -n "$REL_NS" --dry-run=server "${HSET[@]}" -f "$S/agg-scope.yaml"
cat > "$S/ok-scope.yaml" <<'Y'
scopes:
  - {name: view, clusterRole: view, readsSecrets: true}
Y
expect_ok "(control) the same scope renders once it declares readsSecrets: true" h upgrade --install break-glass "$S/chart" -n "$REL_NS" --dry-run=server "${HSET[@]}" -f "$S/ok-scope.yaml"
ROOT apply -f - >/dev/null 2>&1 <<'Y'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: bg-narrow}
rules: [{apiGroups: [""], resources: [pods], verbs: [get, list, watch]}]
Y
cat > "$S/narrow-scope.yaml" <<'Y'
scopes:
  - {name: cluster-admin, clusterRole: cluster-admin, readsSecrets: true}
  - {name: view, clusterRole: krateo-break-glass-view}
  - {name: narrow, clusterRole: bg-narrow}
Y
install -f "$S/narrow-scope.yaml" && pass "a scope whose role reads no Secret installs" || fail "the narrow scope did not install"
k -n "$REL_NS" rollout status deploy/break-glass-controller --timeout=240s >/dev/null 2>&1 || fail "the controller did not roll out with the new scopes"
G14=g14; A create -f <(grant_yaml $G14 admin-a narrow 4m) >/dev/null 2>&1 || fail "could not file $G14"
B patch grants $G14 --subresource=status --type=merge -p "$(approve_patch admin-b)" >/dev/null 2>&1 || fail "could not approve $G14"
waitFor 60 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants $G14 -o jsonpath='{.status.phase}')\" = Active ]" && pass "$G14 (scope narrow) is Active" || fail "$G14 did not become Active: $(logs)"
UID14=$(gid $G14); has_crb $G14 && pass "$G14 has its binding" || fail "$G14 has no binding"
# The role widens after the grant started, as an aggregated role does when a provider adds a rule.
ROOT patch clusterrole bg-narrow --type=json -p '[{"op":"add","path":"/rules/-","value":{"apiGroups":[""],"resources":["secrets"],"verbs":["get"]}}]' >/dev/null 2>&1 || fail "could not widen bg-narrow"
waitFor 30 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants $G14 -o jsonpath='{.status.phase}')\" = Expired ]" && pass "$G14 ended at once when its role began to reach Secrets (phase Expired)" || { fail "$G14 did not end: $(logs)"; }
has_crb $G14 && fail "$G14 still has its binding" || pass "$G14's binding is gone"
r14=$(k get grants $G14 -o jsonpath='{.status.reason}' 2>/dev/null); grep -q "ScopeReadsSecrets" <<<"$r14" && grep -q "reads Secrets" <<<"$r14" && pass "the reason is in the grant's status" || fail "no reason in the status: $r14"
ev "$r14"
G15=g15; A create -f <(grant_yaml $G15 admin-a narrow 4m) >/dev/null 2>&1 || fail "could not file $G15"
B patch grants $G15 --subresource=status --type=merge -p "$(approve_patch admin-b)" >/dev/null 2>&1 || fail "could not approve $G15"
sleep 12
[ "$(phase $G15)" = Approved ] && pass "$G15 (role now reaches Secrets) stays Approved" || fail "$G15 is $(phase $G15)"
has_crb $G15 && fail "$G15 got a binding to a role that reaches Secrets" || pass "$G15 has no binding"
r15=$(k get grants $G15 -o jsonpath='{.status.reason}' 2>/dev/null); grep -q "reaches Secrets" <<<"$r15" && pass "the status says why it did not start" || fail "no reason on $G15: $r15"
# restoring the narrow role lets the pending grant start: the check is on every pass, the grant retries
ROOT apply -f - >/dev/null 2>&1 <<'Y'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: bg-narrow}
rules: [{apiGroups: [""], resources: [pods], verbs: [get, list, watch]}]
Y
waitFor 40 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants $G15 -o jsonpath='{.status.phase}')\" = Active ]" && pass "(control) with the role narrow again $G15 starts" || fail "$G15 did not start once the role was narrow: $(logs)"
A patch grants $G15 --subresource=status --type=merge -p '{"status":{"phase":"Revoked","revokedBy":"admin-a"}}' >/dev/null 2>&1 || true

step "13c. status.reason and status.scopeReadsSecrets are the controller's: nobody else writes them, alone or with an allowed change"
G16=g16; A create -f <(grant_yaml $G16 admin-a cluster-admin 3m) >/dev/null 2>&1 || fail "could not file $G16"
waitFor 30 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants $G16 -o jsonpath='{.status.scopeReadsSecrets}')\" = true ]" \
  && pass "$G16 (scope cluster-admin) carries status.scopeReadsSecrets=true, written by the controller" || fail "$G16 has no scopeReadsSecrets: $(k get grants $G16 -o jsonpath='{.status}')"
NEEDLE="written by the break-glass controller only"
expect_refused "an admin cannot set status.scopeReadsSecrets to false (alone)" "$NEEDLE" status_patch A $G16 '{"status":{"scopeReadsSecrets":false}}'
expect_refused "an admin cannot write status.reason (alone)" "$NEEDLE" status_patch A $G16 '{"status":{"reason":"nothing to see"}}'
expect_refused "an admin cannot write both fields (alone)" "$NEEDLE" status_patch A $G16 '{"status":{"reason":"x","scopeReadsSecrets":false}}'
expect_refused "approving with scopeReadsSecrets=false in the same write is refused" "$NEEDLE" status_patch B $G16 '{"status":{"phase":"Approved","approvedBy":"admin-b","scopeReadsSecrets":false}}'
expect_refused "approving with a reason in the same write is refused" "$NEEDLE" status_patch B $G16 '{"status":{"phase":"Approved","approvedBy":"admin-b","reason":"fine"}}'
[ "$(phase $G16)" = Requested ] && pass "$G16 is still Requested after the refused writes" || fail "$G16 moved to $(phase $G16)"
[ "$(k get grants $G16 -o jsonpath='{.status.scopeReadsSecrets}')" = true ] && pass "status.scopeReadsSecrets is still true" || fail "scopeReadsSecrets changed"
expect_ok "(control) a plain approval by admin-b is allowed" status_patch B $G16 "$(approve_patch admin-b)"
waitFor 30 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants $G16 -o jsonpath='{.status.phase}')\" = Active ]" && pass "$G16 became Active (the controller wrote its own fields)" || fail "$G16 did not become Active"
expect_refused "revoking with a reason in the same write is refused" "$NEEDLE" status_patch A $G16 '{"status":{"phase":"Revoked","revokedBy":"admin-a","reason":"x"}}'
expect_ok "(control) a plain revoke is allowed" status_patch A $G16 '{"status":{"phase":"Revoked","revokedBy":"admin-a"}}'

step "13d. A scope that changes kind, or vanishes, while a grant is Active: the access still ends"
ROOT apply -f - >/dev/null 2>&1 <<'Y'
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: bg-role, namespace: default}
rules: [{apiGroups: [""], resources: [pods], verbs: [get, list, watch]}]
Y
scopes_with() { # <mv scope as a flow map, or empty>
  { echo "scopes:"; echo "  - {name: cluster-admin, clusterRole: cluster-admin, readsSecrets: true}"; echo "  - {name: view, clusterRole: krateo-break-glass-view}"
    [ -z "$1" ] || echo "  - $1"; } > "$S/mv-scope.yaml"
  install -f "$S/mv-scope.yaml" && k -n "$REL_NS" rollout status deploy/break-glass-controller --timeout=240s >/dev/null 2>&1; }
active_grant() { # <name> <scope>
  A create -f <(grant_yaml "$1" admin-a "$2" 10m) >/dev/null 2>&1 || { fail "could not file $1"; return 1; }
  waitFor 30 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants $1 -o jsonpath='{.status.phase}')\" = Requested ]"
  B patch grants "$1" --subresource=status --type=merge -p "$(approve_patch admin-b)" >/dev/null 2>&1 || { fail "could not approve $1"; return 1; }
  waitFor 60 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants $1 -o jsonpath='{.status.phase}')\" = Active ]" && pass "$1 (scope $2) is Active" || { fail "$1 did not become Active"; return 1; }; }
has_rb() { [ -n "$(k get rolebinding -A -l "breakglass.krateo.io/grant=$1" -o name 2>/dev/null)" ]; }
ended() { # <grant> <reason word>
  waitFor 40 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants $1 -o jsonpath='{.status.phase}')\" = Expired ]" && pass "$1 ended at once (Expired)" || fail "$1 did not end: $(phase $1) $(logs)"
  grep -q "$2" <<<"$(k get grants "$1" -o jsonpath='{.status.reason}' 2>/dev/null)" && pass "$1: the reason says $2" || fail "$1: reason is '$(k get grants "$1" -o jsonpath='{.status.reason}' 2>/dev/null)'"
  { has_crb "$1" || has_rb "$1"; } && fail "$1 still has a binding" || pass "$1 has no binding of either kind"; }
# 1. cluster -> namespace
scopes_with '{name: mv, clusterRole: bg-narrow}' && pass "scope mv binds the ClusterRole bg-narrow" || fail "install with mv as a cluster scope"
active_grant gx1 mv && has_crb gx1 && pass "gx1 holds a ClusterRoleBinding"
scopes_with '{name: mv, role: {namespace: default, name: bg-role}}' && pass "scope mv now binds the Role default/bg-role" || fail "install with mv as a namespace scope"
ended gx1 ScopeChanged
# 2. namespace -> cluster
active_grant gx2 mv && has_rb gx2 && pass "gx2 holds a RoleBinding"
scopes_with '{name: mv, clusterRole: bg-narrow}' && pass "scope mv is a cluster scope again" || fail "install with mv as a cluster scope again"
ended gx2 ScopeChanged
# 3. removed (a cluster scope, then a namespace scope), with no cluster scope left in use by it
active_grant gx3 mv && has_crb gx3 && pass "gx3 holds a ClusterRoleBinding"
scopes_with '' && pass "scope mv is gone from the values" || fail "install without mv"
ended gx3 ScopeRemoved
scopes_with '{name: mv, role: {namespace: default, name: bg-role}}' || fail "install with mv as a namespace scope"
active_grant gx4 mv && has_rb gx4 && pass "gx4 holds a RoleBinding"
scopes_with '' && pass "scope mv is gone again" || fail "install without mv"
ended gx4 ScopeRemoved
# the same proof with a scope that names a Role: the controller still cannot delete a foreign RoleBinding in another namespace
scopes_with '{name: mv, role: {namespace: default, name: bg-role}}' || fail "install with mv as a namespace scope (policy proof)"
ROOT create rolebinding foreign-rb2 -n kube-public --clusterrole=bg-narrow --group=probe-nobody >/dev/null 2>&1 || fail "could not create foreign-rb2"
expect_refused "the controller cannot delete a foreign RoleBinding in another namespace (a scope names a Role)" "may delete only a binding it made" k --as="$(sa $REL_NS break-glass-controller)" -n kube-public delete rolebinding foreign-rb2
ROOT delete rolebinding foreign-rb2 -n kube-public >/dev/null 2>&1
# the policy's binding is deleted: the controller makes no binding (and logs it); ending access still works
ROOT delete validatingadmissionpolicybinding krateo-break-glass-bindings >/dev/null 2>&1 && pass "(setup) the policy's binding is deleted" || fail "could not delete the policy binding"
A create -f <(grant_yaml gx5 admin-a view 10m) >/dev/null 2>&1; waitFor 30 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants gx5 -o jsonpath='{.status.phase}')\" = Requested ]"
B patch grants gx5 --subresource=status --type=merge -p "$(approve_patch admin-b)" >/dev/null 2>&1
sleep 15
[ "$(phase gx5)" = Approved ] && ! has_crb gx5 && pass "without the policy's binding gx5 stays Approved and gets no binding" || fail "gx5 is $(phase gx5) / binding $(has_crb gx5 && echo yes || echo no)"
logs | grep -q "admission policy krateo-break-glass-bindings or its binding is missing" && pass "the controller says why" || fail "no log about the missing policy"
h template break-glass "$S/chart" -n "$REL_NS" "${HSET[@]}" -f "$S/mv-scope.yaml" -s templates/binding-policy.yaml | k apply -f - >/dev/null 2>&1 && pass "(restore) the policy and its binding are applied again from the chart's render" || fail "restore the policy binding"
waitFor 60 bash -c "[ \"\$(kubectl --kubeconfig $KC --context $CTX get grants gx5 -o jsonpath='{.status.phase}')\" = Active ]" && pass "gx5 starts once the policy is back" || fail "gx5 did not start"
A patch grants gx5 --subresource=status --type=merge -p '{"status":{"phase":"Revoked","revokedBy":"admin-a"}}' >/dev/null 2>&1 || true

echo; k get grants
