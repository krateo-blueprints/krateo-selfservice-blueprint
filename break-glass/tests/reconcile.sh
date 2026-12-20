#!/usr/bin/env bash
# reconcile against canned Grant JSON and a fake kubectl: the branch taken and the log line for each shape of expiresAt and each phase.
#   usage: bash break-glass/tests/reconcile.sh        (needs bash 4+ and jq)
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
echo '[{"name":"view","clusterRole":"view"}]' > "$T/scopes.json"
export CONTROLLER_LIB=1 GROUP_PREFIX=krateo:pam: SCOPES_FILE="$T/scopes.json" HEARTBEAT_FILE="$T/hb" CREDENTIALS_NS=creds
# shellcheck disable=SC1091
source "$HERE/files/controller.sh"
CALLS="$T/calls"; OUT="$T/out"
kubectl() { # canned: the grant, no bindings, an absent Secret; every write is recorded
  echo "kubectl $*" >> "$CALLS"
  case "$*" in
    "get $G "*" -o json") cat "$T/live.json";;
    *"get $CRB -l "*) ;;
    *"get $CRB pam-"*) echo 'Error from server (NotFound): not found' >&2; return 1;;
    *"delete secrets"*) ;;
    "create -f -") cat >/dev/null; [ "${CREATE_RC:-0}" = 0 ] || { echo "denied by policy" >&2; return "$CREATE_RC"; };;
    "patch "*) [ "${PATCH_RC:-0}" = 0 ] || { echo "patch refused" >&2; return "$PATCH_RC"; };;
  esac
}
FAILS=0; N=0
live() { # live <phase> <expiresAt or ->
  jq -n --arg p "$1" --arg e "$2" '{metadata:{name:"g",uid:"u1",resourceVersion:"7"},spec:{scope:"view",duration:"5m"},status:({phase:$p}+(if $e=="-" then {} else {expiresAt:$e} end))}' > "$T/live.json"; }
run() { : > "$CALLS"; unset 'SEEND[g]' 'SEEN[g]' 'SEENT[g]'; PH_ACTIVE=0 PH_BOUND=0 PH_ERR=0; reconcile g > "$OUT" 2>&1; }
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

echo; echo "$N checks, $FAILS failed"; [ "$FAILS" = 0 ]
