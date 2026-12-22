#!/usr/bin/env bash
# reconcile against canned Grant JSON and a fake kubectl: the branch taken and the log line for each shape of expiresAt and each phase.
#   usage: bash break-glass/tests/reconcile.sh        (needs bash 4+ and jq)
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
echo '[{"name":"view","clusterRole":"krateo-break-glass-view"},{"name":"cluster-admin","clusterRole":"cluster-admin","readsSecrets":true}]' > "$T/scopes.json"
export READS_SECRETS_JQ="$HERE/files/reads-secrets.jq"
export CONTROLLER_LIB=1 GROUP_PREFIX=krateo:pam: SCOPES_FILE="$T/scopes.json" HEARTBEAT_FILE="$T/hb" CREDENTIALS_NS=creds
# shellcheck disable=SC1091
source "$HERE/files/controller.sh"
CALLS="$T/calls"; OUT="$T/out"
kubectl() { # canned: the grant, no bindings, an absent Secret; every write is recorded
  echo "kubectl $*" >> "$CALLS"
  case "$*" in
    "get $G "*" -o json") cat "$T/live.json";;
    *"get validatingadmission"*) [ "${POLICY_RC:-0}" = 0 ] || { echo 'Error from server (NotFound): not found' >&2; return 1; }
      case "$*" in *policybindings*) echo '{"spec":{"policyName":"krateo-break-glass-bindings","validationActions":["Deny"]}}';; *) echo "policy";; esac;;
    *"get $RB -A -l "*" -o json") if [ -f "$T/rbitems.json" ]; then cat "$T/rbitems.json"; else echo '{"items":[]}'; fi;;
    *"get $CRB -l "*" -o json") [ "${LIST_RC:-0}" = 0 ] || { echo "forbidden" >&2; return "$LIST_RC"; }; if [ -f "$T/items.json" ]; then cat "$T/items.json"; else echo '{"items":[]}'; fi;;
    *"get $CRB -l "*) [ ! -f "$T/names" ] || cat "$T/names";;
    *"get roles.rbac.authorization.k8s.io "*) echo '{"rules":[{"apiGroups":[""],"resources":["pods"],"verbs":["get"]}]}';;
    *"get clusterroles.rbac.authorization.k8s.io "*) [ "${ROLE_RC:-0}" = 0 ] || { echo "${ROLE_ERR:-Error from server (Forbidden): clusterroles is forbidden}" >&2; return "$ROLE_RC"; }
      if [ -f "$T/role.json" ]; then cat "$T/role.json"; else echo '{"rules":[{"apiGroups":[""],"resources":["pods"],"verbs":["get","list","watch"]}]}'; fi;;
    *"get $CRB pam-"*) if [ -f "$T/binding.json" ]; then cat "$T/binding.json"; else echo 'Error from server (NotFound): not found' >&2; return 1; fi;;
    *"delete secrets"*) ;;
    "create -f -") cat > "$T/created.json"; [ "${CREATE_RC:-0}" = 0 ] || { echo "denied by policy" >&2; return "$CREATE_RC"; }
      cp "$T/created.json" "$T/binding.json"; [ ! -f "$T/clock" ] || echo $(( $(cat "$T/clock") + 100 )) > "$T/clock";;
    "patch "*) [ "${PATCH_RC:-0}" = 0 ] || { echo "patch refused" >&2; return "$PATCH_RC"; };;
  esac
}
FAILS=0; N=0
live() { # live <phase> <expiresAt or ->
  jq -n --arg p "$1" --arg e "$2" '{metadata:{name:"g",uid:"u1",resourceVersion:"7"},spec:{scope:"view",duration:"5m"},status:({phase:$p}+(if $e=="-" then {} else {expiresAt:$e} end))}' > "$T/live.json"; }
# setitems <role name> [ClusterRole|Role] [namespace]: the grant's live binding (uid u1) as the label lists return it, of either kind
setitems() { rm -f "$T/items.json" "$T/rbitems.json"
  if [ "${3:-}" = "" ]; then jq -n --arg r "$1" '{items:[{metadata:{name:"pam-g-u1",labels:{"breakglass.krateo.io/grant":"g","breakglass.krateo.io/grant-uid":"u1"}},roleRef:{kind:"ClusterRole",name:$r}}]}' > "$T/items.json"
  else jq -n --arg r "$1" --arg n "$3" '{items:[{metadata:{name:"pam-g-u1",namespace:$n,labels:{"breakglass.krateo.io/grant":"g","breakglass.krateo.io/grant-uid":"u1"}},roleRef:{kind:"Role",name:$r}}]}' > "$T/rbitems.json"; fi; }
run() { [ -n "${KEEP:-}" ] || rm -f "$T/binding.json"; : > "$CALLS"; unset 'SEEND[g]' 'SEEN[g]' 'SEENT[g]'; PH_ACTIVE=0 PH_BOUND=0 PH_ERR=0; reconcile g > "$OUT" 2>&1; }
check() { local label=$1 needle=$2 file=$3; N=$((N+1))
  if grep -qF -- "$needle" "$file"; then echo "PASS  $label"; else FAILS=$((FAILS+1)); echo "FAIL  $label: no '$needle' in:"; sed 's/^/        /' "$file"; fi; }
nocheck() { local label=$1 needle=$2 file=$3; N=$((N+1))
  if grep -qF -- "$needle" "$file"; then FAILS=$((FAILS+1)); echo "FAIL  $label: found '$needle'"; else echo "PASS  $label"; fi; }
FUT=$(iso $(( $(now) + 3600 ))); PAST=$(iso $(( $(now) - 3600 )))

live Active "$FUT"; run
check "active, future expiry: branch bind" "branch=bind" "$OUT"
check "active: decision carries the raw expiresAt" "expiresAt='$FUT'" "$OUT"
check "active: the binding is created" "create -f -" "$CALLS"
nocheck "active: no teardown" "delete secrets" "$CALLS"

live Active "$PAST"; run
check "expired: branch expire" "branch=expire" "$OUT"
check "expired: teardown summary" "teardown g: bindings deleted 0, secret absent, rc=0" "$OUT"
check "expired: patched Expired" '"phase":"Expired"' "$CALLS"

live Active "${FUT%Z}.000000Z"; run
check "fractional seconds are parsed: branch bind" "branch=bind" "$OUT"
nocheck "fractional seconds: no teardown" "delete secrets" "$CALLS"

live Active "${FUT%Z}+00:00"; run
check "+00:00 offset is parsed: branch bind" "branch=bind" "$OUT"

live Active "${FUT%Z}+02:00"; run
check "another offset is unparsed, explicit and never torn down" "branch=unparsed-expiry" "$OUT"
check "another offset: an ERROR is logged" "ERROR grant g: expiresAt" "$OUT"
nocheck "another offset: no teardown" "delete secrets" "$CALLS"

live Active "not-a-time"; run
check "unparsable expiresAt: exp=unparsed in the decision" "exp=unparsed" "$OUT"
nocheck "unparsable expiresAt: no teardown, no Expired patch" "patch " "$CALLS"

live Active -; run
check "missing expiresAt: left Active with an ERROR" "is missing or not an RFC 3339 time; left Active" "$OUT"
nocheck "missing expiresAt: no teardown" "delete secrets" "$CALLS"

live Revoked "$FUT"; run
check "revoked: branch teardown" "branch=teardown" "$OUT"
check "revoked: teardown summary" "teardown g: bindings deleted 0, secret absent, rc=0" "$OUT"

live Weird "$FUT"; run
check "an unknown phase is logged as an ERROR" "unknown phase 'Weird'" "$OUT"

live Active "$PAST"; PATCH_RC=1 run; unset PATCH_RC
check "a refused status patch logs its rc and stderr" "status patch" "$OUT"
check "a refused status patch names the stderr" "patch refused" "$OUT"

live Active "$FUT"; run
check "the create outcome is logged with its rc" "created rc=0" "$OUT"
live Active "$FUT"; CREATE_RC=1 run; unset CREATE_RC
check "a refused create logs its rc and stderr" "ERROR creating" "$OUT"
check "a refused create names the stderr" "rc=1: denied by policy" "$OUT"

# a second pass with nothing changed logs no decision line again
live Active "$FUT"; : > "$CALLS"; unset 'SEEND[g]' 'SEEN[g]'; reconcile g >/dev/null 2>&1; reconcile g > "$OUT" 2>&1
nocheck "an unchanged decision is not logged twice" "decision:" "$OUT"

# ---- Approved: Active means usable (the binding first, the phase only once it exists)
rm -f "$T/binding.json" "$T/created.json" "$T/names" "$T/items.json"
live Approved -; run
check "approved: the binding is created" "create -f -" "$CALLS"
check "approved: patched Active" '"phase":"Active"' "$CALLS"
cl=$(grep -n 'create -f -' "$CALLS" | head -1 | cut -d: -f1); pl=$(grep -n 'phase.*Active' "$CALLS" | head -1 | cut -d: -f1)
N=$((N+1)); if [ -n "$cl" ] && [ -n "$pl" ] && [ "$cl" -lt "$pl" ]; then echo "PASS  approved: the binding is created BEFORE the phase is written Active"; else FAILS=$((FAILS+1)); echo "FAIL  approved: create at line '$cl', Active patch at line '$pl'"; fi
check "approved: the binding keeps its name" "pam-g-u1" "$T/created.json"
check "approved: the binding keeps its group" "krateo:pam:g:u1" "$T/created.json"
check "approved: the binding keeps its role" '"name": "krateo-break-glass-view"' "$T/created.json"

# the binding cannot be created: the grant stays Approved, nothing is written, the error is logged
rm -f "$T/binding.json"; live Approved -; CREATE_RC=1 run; unset CREATE_RC
nocheck "failed create: the phase is not written Active" "patch " "$CALLS"
check "failed create: the grant stays Approved and says so" "grant stays Approved" "$OUT"
check "failed create: the error is logged" "ERROR creating" "$OUT"

# the status write fails after the binding was made: the next pass converges, without a second binding
rm -f "$T/binding.json"; live Approved -; PATCH_RC=1 run; unset PATCH_RC
check "failed status write: the binding was made" "create -f -" "$CALLS"
live Approved -; KEEP=1 run
nocheck "retry after a failed status write: no second binding" "create -f -" "$CALLS"
check "retry after a failed status write: phase written Active" '"phase":"Active"' "$CALLS"

# the expiry is computed at activation, after the binding, and a retry does not extend or shorten it from an earlier attempt
real_now() { date -u +%s; }
echo 1000000 > "$T/clock"; now() { cat "$T/clock"; }
rm -f "$T/binding.json"; live Approved -; run
want=$(iso 1000400)   # clock 1000000, the create advances it by 100s, duration 300s
check "the expiry is taken at activation, after the binding exists" "\"expiresAt\":\"$want\"" "$CALLS"
rm -f "$T/binding.json"; echo 2000000 > "$T/clock"; live Approved -; PATCH_RC=1 run; unset PATCH_RC
echo 2005000 > "$T/clock"; live Approved -; KEEP=1 run
check "a retry computes its own expiry, the maximum is not extended from the first attempt" "\"expiresAt\":\"$(iso 2005300)\"" "$CALLS"
now() { real_now; }; rm -f "$T/clock" "$T/binding.json"

# a binding made before a failed status write never outlives the grant
for ph in Revoked Denied Expired; do
  setitems krateo-break-glass-view; live "$ph" "$FUT"; run
  check "$ph with a binding left from Approved: it is deleted" "delete $CRB pam-g-u1" "$CALLS"
done
rm -f "$T/names" "$T/items.json"
# deleted while Approved: the orphan sweep removes the binding of a grant that is gone
jq -n '{items:[{metadata:{name:"pam-g-u1",labels:{"breakglass.krateo.io/grant":"g","breakglass.krateo.io/grant-uid":"u1"}}}]}' > "$T/items.json"
: > "$CALLS"; sweep_orphans "" > "$OUT" 2>&1
check "a grant deleted while Approved: the orphan sweep deletes its binding" "delete $CRB pam-g-u1" "$CALLS"
rm -f "$T/items.json"

# ---- the scope check: a role that reaches Secrets is never bound, on every pass, and an error is not a finding
WIDE='{"rules":[{"apiGroups":["*"],"resources":["*"],"verbs":["get","list","watch"]}]}'
livescope() { jq -n --arg p "$1" --arg e "$2" --arg sc "$3" --argjson srs "${4:-false}" '{metadata:{name:"g",uid:"u1",resourceVersion:"7"},spec:{scope:$sc,duration:"5m"},status:({phase:$p,scopeReadsSecrets:$srs}+(if $e=="-" then {} else {expiresAt:$e} end))}' > "$T/live.json"; }
mkbinding() { jq -n --arg r "$1" '{metadata:{name:"pam-g-u1",labels:{"breakglass.krateo.io/grant":"g","breakglass.krateo.io/grant-uid":"u1"}},roleRef:{apiGroup:"rbac.authorization.k8s.io",kind:"ClusterRole",name:$r},subjects:[{apiGroup:"rbac.authorization.k8s.io",kind:"Group",name:"krateo:pam:g:u1"}]}' > "$T/binding.json"; }
rm -f "$T/binding.json" "$T/names" "$T/items.json"

echo "$WIDE" > "$T/role.json"; live Approved -; run
nocheck "approved, the role reaches Secrets: no binding is made" "create -f -" "$CALLS"
check "approved, the role reaches Secrets: the reason is written to the status" "reaches Secrets, directly or indirectly" "$CALLS"
check "approved, the role reaches Secrets: the log names it" "reaches Secrets, directly or indirectly: reads Secrets" "$OUT"
nocheck "approved, the role reaches Secrets: the phase is not written Active" '"phase":"Active"' "$CALLS"

livescope Approved - cluster-admin true; run
check "approved, a scope that declares readsSecrets: the binding is made even though the role is wide" "create -f -" "$CALLS"
check "approved, a declared scope: status.scopeReadsSecrets is written true" '"scopeReadsSecrets":true' "$CALLS"

rm -f "$T/role.json" "$T/binding.json"; live Approved -; ROLE_RC=1 run; unset ROLE_RC
nocheck "approved, the role cannot be read (forbidden): no binding" "create -f -" "$CALLS"
check "approved, the role cannot be read: the error is logged, not taken for a missing role" "cannot read the role ClusterRole krateo-break-glass-view" "$OUT"

live Approved -; ROLE_RC=1 ROLE_ERR='Error from server (NotFound): clusterroles "krateo-break-glass-view" not found' run; unset ROLE_RC ROLE_ERR
nocheck "approved, the role does not exist yet: no binding" "create -f -" "$CALLS"
check "approved, the role does not exist yet: says so" "does not exist" "$OUT"

# Active: the role widened after the grant started (an aggregated role gained a rule): the grant ends at once
echo "$WIDE" > "$T/role.json"; mkbinding krateo-break-glass-view; setitems krateo-break-glass-view; live Active "$FUT"; KEEP=1 run
check "active, the role widened: the binding is deleted at once" "delete $CRB pam-g-u1" "$CALLS"
check "active, the role widened: the grant is ended (Expired) with the reason" '"phase":"Expired"' "$CALLS"
check "active, the role widened: the reason is in the status" "ScopeReadsSecrets" "$CALLS"
check "active, the role widened: the Secret of the gateway is removed" "delete secrets" "$CALLS"
nocheck "active, the role widened: no binding is created or kept by ensure" "create -f -" "$CALLS"

# Active: a failed read of the role is not a finding: no new binding, the existing one stays, an ERROR is logged
rm -f "$T/role.json"; mkbinding krateo-break-glass-view; live Active "$FUT"; ROLE_RC=1 KEEP=1 run; unset ROLE_RC
nocheck "active, the role cannot be read: nothing is deleted" "delete " "$CALLS"
nocheck "active, the role cannot be read: no binding is created" "create -f -" "$CALLS"
check "active, the role cannot be read: an ERROR is logged" "no binding made this pass" "$OUT"

# Active: the role is gone
mkbinding krateo-break-glass-view; live Active "$FUT"; ROLE_RC=1 ROLE_ERR='Error from server (NotFound): not found' KEEP=1 run; unset ROLE_RC ROLE_ERR
check "active, the role is gone: the grant ends at once" '"phase":"Expired"' "$CALLS"

# Active: the scope was re-declared with another role since the grant was bound (the old install bound the cluster's view)
rm -f "$T/role.json"; mkbinding view; setitems view; live Active "$FUT"; KEEP=1 run
check "active, bound to the old role: the binding is deleted, not moved to the new role" "delete $CRB pam-g-u1" "$CALLS"
check "active, bound to the old role: the grant ends with ScopeChanged" "ScopeChanged" "$CALLS"
nocheck "active, bound to the old role: no binding to the new role is created" "create -f -" "$CALLS"

# Active, the role is fine and the binding is the declared one: the normal path
rm -f "$T/role.json" "$T/names"; mkbinding krateo-break-glass-view; setitems krateo-break-glass-view; live Active "$FUT"; KEEP=1 run
nocheck "active, the role is fine: nothing is torn down" "delete " "$CALLS"
check "active, the role is fine: the binding is kept" "binding pam-g-u1 present" "$OUT"

# Requested stamp carries the declaration
rm -f "$T/binding.json"; live "" -; jq '.status={}' "$T/live.json" > "$T/l2" && mv "$T/l2" "$T/live.json"; run
check "the Requested stamp carries scopeReadsSecrets" '"scopeReadsSecrets":false' "$CALLS"

# ---- a scope that changes kind, or vanishes, while a grant is Active: the access still ends
# cluster -> namespace: the grant was bound by a ClusterRoleBinding, the scope now binds a Role
echo '[{"name":"view","role":{"namespace":"ops","name":"viewer"}}]' > "$T/scopes.json"
rm -f "$T/role.json"; mkbinding krateo-break-glass-view; setitems krateo-break-glass-view; live Active "$FUT"; KEEP=1 run
check "scope moved cluster -> namespace: the old ClusterRoleBinding is deleted" "delete $CRB pam-g-u1" "$CALLS"
check "scope moved cluster -> namespace: the grant ends with ScopeChanged" "ScopeChanged" "$CALLS"
nocheck "scope moved cluster -> namespace: no RoleBinding is created" "create -f -" "$CALLS"
# namespace -> cluster: the grant was bound by a RoleBinding in ops, the scope now binds a ClusterRole
echo '[{"name":"view","clusterRole":"krateo-break-glass-view"}]' > "$T/scopes.json"
rm -f "$T/binding.json" "$T/role.json"; setitems viewer Role ops; live Active "$FUT"; KEEP=1 run
check "scope moved namespace -> cluster: the old RoleBinding is deleted in its namespace" "-n ops delete $RB pam-g-u1" "$CALLS"
check "scope moved namespace -> cluster: the grant ends with ScopeChanged" "ScopeChanged" "$CALLS"
nocheck "scope moved namespace -> cluster: no ClusterRoleBinding is created" "create -f -" "$CALLS"
# removed from the values
echo '[{"name":"other","clusterRole":"krateo-break-glass-view"}]' > "$T/scopes.json"
setitems krateo-break-glass-view; live Active "$FUT"; KEEP=1 run
check "scope removed: the binding is deleted" "delete $CRB pam-g-u1" "$CALLS"
check "scope removed: the grant ends with ScopeRemoved" "ScopeRemoved" "$CALLS"
setitems viewer Role ops; live Active "$FUT"; KEEP=1 run
check "scope removed: a RoleBinding is found and deleted too" "-n ops delete $RB pam-g-u1" "$CALLS"
# a binding that cannot be listed: no binding is made, an error is logged
echo '[{"name":"view","clusterRole":"krateo-break-glass-view"}]' > "$T/scopes.json"
rm -f "$T/items.json" "$T/rbitems.json"; mkbinding krateo-break-glass-view; LIST_RC=1 live Active "$FUT"; LIST_RC=1 KEEP=1 run; unset LIST_RC
check "bindings cannot be read: an ERROR is logged and nothing is created" "cannot read its bindings" "$OUT"
nocheck "bindings cannot be read: no binding is created" "create -f -" "$CALLS"

# the declaration the approver sees follows the scope while Requested and Approved
live Requested -; jq '.status.scopeReadsSecrets=false' "$T/live.json" > "$T/l2" && mv "$T/l2" "$T/live.json"
echo '[{"name":"view","clusterRole":"krateo-break-glass-view","readsSecrets":true}]' > "$T/scopes.json"; run
check "Requested: scopeReadsSecrets is refreshed when the declaration changed" '"scopeReadsSecrets":true' "$CALLS"
echo '[{"name":"view","clusterRole":"krateo-break-glass-view"}]' > "$T/scopes.json"; livescope Requested - view true; run
check "Requested: refreshed back to false" '"scopeReadsSecrets":false' "$CALLS"
livescope Requested - view false; run
nocheck "Requested: no write when it is current" "patch " "$CALLS"
livescope Approved - view true; run
check "Approved: refreshed before activation" '"scopeReadsSecrets":false' "$CALLS"
nocheck "Approved: the refresh pass does not bind" "create -f -" "$CALLS"
# a vanished role has its own reason
rm -f "$T/binding.json"; livescope Approved - view false; ROLE_RC=1 ROLE_ERR='Error from server (NotFound): not found' run; unset ROLE_RC ROLE_ERR
check "Approved, role missing: the reason is ScopeRoleMissing" "ScopeRoleMissing" "$CALLS"

# ---- the policy that limits the controller must exist before it makes a binding
rm -f "$T/binding.json" "$T/role.json" "$T/items.json" "$T/rbitems.json"; livescope Approved - view false; POLICY_RC=1 run; unset POLICY_RC
nocheck "policy missing: no binding is created" "create -f -" "$CALLS"
check "policy missing: the error is logged and the grant stays Approved" "admission policy krateo-break-glass-bindings or its binding is missing" "$OUT"
rm -f "$T/binding.json"; mkbinding krateo-break-glass-view; setitems krateo-break-glass-view; live Active "$FUT"; POLICY_RC=1 KEEP=1 run; unset POLICY_RC
nocheck "policy missing, Active grant: nothing is created" "create -f -" "$CALLS"
live Revoked "$FUT"; setitems krateo-break-glass-view; POLICY_RC=1 run; unset POLICY_RC
check "policy missing: a Revoked grant's binding is still deleted (ending access never waits)" "delete $CRB pam-g-u1" "$CALLS"

echo; echo "$N checks, $FAILS failed"; [ "$FAILS" = 0 ]
