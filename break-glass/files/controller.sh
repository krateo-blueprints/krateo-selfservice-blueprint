#!/usr/bin/env bash
# Break-glass controller: a reconcile loop over LIVE reads (kubectl talks to the API server on every call, never to an informer
# cache), like trial-reaper. For each Grant:
#   (none)    stamp phase Requested
#   Approved  activate: ensure the binding FIRST, then approvedAt = now, expiresAt = now + spec.duration, phase Active (Active means usable;
#             a failed create leaves the grant Approved, a binding made before a failed status write is kept and found next pass)
#   Active    before expiresAt: ensure ONE binding exists, named pam-<grant>-<uid>, whose only subject is the Group
#             <GROUP_PREFIX><grant>:<uid> (<uid> = the live Grant's metadata.uid, so a re-created Grant of the same name is a new group);
#             at or after expiresAt: delete the binding and the gateway's Secret pam-<grant>, then phase Expired
#   Revoked, Denied, Expired   delete the binding(s) and the Secret, every pass (an idempotent sweep: a credential written by authn
#             after the revoke is removed on the next pass)
# Every pass also sweeps ORPHANS: a binding carrying the grant label whose grant is gone, or whose uid is not the live grant's, is deleted.
# Every decision is made on a GET issued just before it; every phase write carries the resourceVersion that GET returned, so a
# revoke that lands in between wins and the write is refused.
# Never silent: every kubectl call is bounded by `timeout` (a call that cannot finish is killed and logged, it cannot hang
# the loop; kubectl's own --request-timeout is NOT used: with it set, kubectl 1.37 skips the in-cluster configuration and talks to localhost:8080), every path that does not act on an Active grant says why, every pass touches HEARTBEAT_FILE (the Deployment's
# liveness probe fails when passes stop), and a one-line summary "pass N: G grants, A active, B bound, E errors" is logged when it
# changes and at least every HEARTBEAT_EVERY passes.
# Audit records (only when AUDIT_ENDPOINT is set; off, nothing below runs and no audit field is written): after every grant of the pass was
# reconciled, one OTLP log record per step of a grant (requested, approved, denied, revoked, expired) is sent to the collector; see audit_pass.
# Env: GROUP_PREFIX (certGroupPrefix, required), INTERVAL (s), CREDENTIALS_NS, SCOPES_FILE (JSON list of {name, clusterRole | role:{namespace,name}}), ONESHOT=1 runs one pass,
#      REQUEST_TIMEOUT (seconds per kubectl call, default 20), HEARTBEAT_FILE (default /tmp/heartbeat), HEARTBEAT_EVERY (passes, default 20),
#      AUDIT_ENDPOINT (OTLP/HTTP base URL, empty = off), AUDIT_TIMEOUT (seconds per send, default 3), AUDIT_MAX_RECORDS (per send, default 100),
#      AUDIT_MAX_GRANTS (grants recorded per pass, default 25), AUDIT_OBSERVE_WITHIN (seconds, default 120), AUDIT_BACKOFF_MAX (seconds, default 300),
#      AUDIT_ACTOR (the controller's username),
#      AUDIT_NAMES (/config/audit-names.json), AUDIT_JQ (/config/audit-records.jq), AUDIT_DIR (default /tmp/audit).
set -uo pipefail
REQUEST_TIMEOUT="${REQUEST_TIMEOUT:-20}"
HEARTBEAT_FILE="${HEARTBEAT_FILE:-/tmp/heartbeat}"
HEARTBEAT_EVERY="${HEARTBEAT_EVERY:-20}"
kubectl() {
  timeout -s KILL "$REQUEST_TIMEOUT" kubectl "$@"; local rc=$?
  case $rc in 124|137|143) log "ERROR kubectl $1 $2 killed after ${REQUEST_TIMEOUT}s (no answer from the API server)" >&2;; esac
  return $rc
}
INTERVAL="${INTERVAL:-15}"
CRED_NS="${CREDENTIALS_NS:-krateo-pam-credentials}"
SCOPES_FILE="${SCOPES_FILE:-/config/scopes.json}"
# The role predicate (files/reads-secrets.jq in the chart, mounted next to this script): the rights of a role that reach Secrets, directly or
# indirectly. The render guard of the chart (templates/scope-guard.yaml) runs the same table of roles; this is the run-time half, because an
# aggregated role can change after the render.
READS_SECRETS_JQ="${READS_SECRETS_JQ:-/config/reads-secrets.jq}"
G=grants.breakglass.krateo.io
# Fully qualified resource names: a CRD with a kind, plural, short name or category that shadows a built-in cannot redirect a read, a create or a delete.
CRB=clusterrolebindings.rbac.authorization.k8s.io
RB=rolebindings.rbac.authorization.k8s.io
declare -A SEENT
declare -A SEEN   # last state logged per grant: every branch logs on a state change
declare -A SEEND  # last decision key logged per grant
# decide <grant> <key> <message>: one line per grant per CHANGE of its decision (key excludes the clock), carrying every input of the decision.
decide() { [ "${SEEND[$1]:-}" = "$2" ] || { SEEND[$1]="$2"; log "grant $1: decision: $3"; }; }
note() { [ "${SEEN[$1]:-}" = "$2" ] || { SEEN[$1]="$2"; log "grant $1: $2"; }; }   # note <grant> <state>
LBL=breakglass.krateo.io/grant
LBLUID=breakglass.krateo.io/grant-uid
GROUP_PREFIX="${GROUP_PREFIX:?GROUP_PREFIX is required (the chart value certGroupPrefix)}"
log() { echo "$(date -u +%FT%TZ) $*"; }
now() { date -u +%s; }
iso() { jq -rn --argjson t "$1" '$t|todate'; }
# RFC 3339 as an API server may re-serialise it: fractional seconds and a +00:00 offset are accepted (read as UTC); any other offset is unparsed (empty).
toepoch() { jq -rn --arg t "$1" '$t|sub("\\.[0-9]+";"")|sub("[+]00:00$";"Z")|fromdateiso8601' 2>/dev/null; }
secs() { # 1h30m -> 5400
  [[ "$1" =~ ^(([0-9]+)h)?(([0-9]+)m)?(([0-9]+)s)?$ ]] || return 1
  echo $(( 10#${BASH_REMATCH[2]:-0} * 3600 + 10#${BASH_REMATCH[4]:-0} * 60 + 10#${BASH_REMATCH[6]:-0} ))
}
# scope_declares <scope json>: true when the scope declares readsSecrets (shown in status.scopeReadsSecrets and on the portal page).
scope_declares() { if [ -z "$1" ]; then echo false; else jq -c '.readsSecrets // false' <<<"$1"; fi; }
scope_of() { jq -c --arg n "$1" '.[]|select(.name==$n)' "$SCOPES_FILE"; }

# binding_target <scope json>: prints "<kind> <namespace or -> <roleKind> <roleName>"
binding_target() {
  local sc="$1"
  if [ "$(jq -r 'has("clusterRole")' <<<"$sc")" = true ]; then
    echo "$CRB - ClusterRole $(jq -r .clusterRole <<<"$sc")"
  else
    echo "$RB $(jq -r .role.namespace <<<"$sc") Role $(jq -r .role.name <<<"$sc")"
  fi
}
kget() { # kget <kind> <ns|-> <name>
  if [ "$2" = - ]; then kubectl get "$1" "$3" -o json; else kubectl -n "$2" get "$1" "$3" -o json; fi
}
kdel() { if [ "$2" = - ]; then kubectl delete "$1" "$3" --ignore-not-found; else kubectl -n "$2" delete "$1" "$3" --ignore-not-found; fi; }

# list_bindings <kind> <ns|-> <label selector>: the names of the matching bindings, one per line (fails if the read fails).
list_bindings() {
  if [ "$2" = - ]; then kubectl get "$1" -l "$3" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'
  else kubectl -n "$2" get "$1" -l "$3" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'; fi
}

# scope_check <scope json>: 0 when the scope may be bound. A scope that declares readsSecrets: true always may. Otherwise the LIVE role is read
# on every call (every pass, for an Active grant too) and must hold no right that reaches Secrets. Sets SCOPE_REASON and SCOPE_KIND:
#   reaches   the role reaches Secrets (the rights are named)       missing   the role does not exist (yet)
#   error     the role could not be read or judged: no binding is made on an error
scope_check() {
  local sc="$1" kind ns rk rn role err risks
  SCOPE_REASON=""; SCOPE_KIND=""
  [ "$(jq -r '.readsSecrets // false' <<<"$sc")" = true ] && return 0
  read -r kind ns rk rn <<<"$(binding_target "$sc")"
  err=$(mktemp) || { SCOPE_KIND=error; SCOPE_REASON="cannot check the role: mktemp failed"; return 1; }
  if [ "$rk" = ClusterRole ]; then role=$(kget clusterroles.rbac.authorization.k8s.io - "$rn" 2>"$err"); else role=$(kget roles.rbac.authorization.k8s.io "$ns" "$rn" 2>"$err"); fi
  # shellcheck disable=SC2181
  if [ $? -ne 0 ]; then
    if grep -q NotFound "$err"; then SCOPE_KIND=missing; SCOPE_REASON="ScopeRoleMissing: the role $rk $rn does not exist"
    else SCOPE_KIND=error; SCOPE_REASON="cannot read the role $rk $rn: $(head -c 200 "$err" | tr '\n' ' ')"; fi
    rm -f "$err"; return 1
  fi
  rm -f "$err"
  risks=$(jq -c -f "$READS_SECRETS_JQ" <<<"$role" 2>/dev/null) || { SCOPE_KIND=error; SCOPE_REASON="cannot judge the role $rk $rn"; return 1; }
  [ -n "$risks" ] && jq -e 'type == "array"' <<<"$risks" >/dev/null 2>&1 || { SCOPE_KIND=error; SCOPE_REASON="cannot judge the role $rk $rn: the predicate gave no list"; return 1; }
  [ "$risks" != "[]" ] || return 0
  SCOPE_KIND=reaches; SCOPE_REASON="ScopeReadsSecrets: the role $rk $rn reaches Secrets, directly or indirectly: $(jq -r 'join("; ")' <<<"$risks") (set readsSecrets: true on the scope to accept it)"
  return 1
}

# list_all_bindings <label selector>: a JSON array {kind, ns, name, roleKind, roleName, uid, grant} of the matching bindings of BOTH kinds, in every namespace
# (fails when either read fails). Used to tear a grant down and to see whether a binding is not what the scope declares NOW: the scope can change
# from clusterRole to role, or vanish from the values, while a grant is Active, and the access must still end.
list_all_bindings() {
  local c r
  c=$(kubectl get "$CRB" -l "$1" -o json 2>/dev/null) || return 1
  r=$(kubectl get "$RB" -A -l "$1" -o json 2>/dev/null) || return 1
  jq -nc --argjson c "$c" --argjson r "$r" --arg crb "$CRB" --arg rb "$RB" --arg u "$LBLUID" --arg l "$LBL" '
    def f($k): {kind:$k, grant:(.metadata.labels[$l] // ""), ns:(.metadata.namespace // "-"), name:.metadata.name, roleKind:.roleRef.kind, roleName:.roleRef.name, uid:(.metadata.labels[$u] // "")};
    [($c.items[]? | f($crb)), ($r.items[]? | f($rb))]'
}

# binding_changed <grant> <uid> <scope json>: prints what this grant's live binding (of this uid, either kind) is bound to when that is NOT what the
# scope declares now; rc 0 = such a binding exists, 1 = none, 2 = the read failed.
binding_changed() {
  local all kind ns rk rn d
  all=$(list_all_bindings "$LBL=$1") || return 2
  read -r kind ns rk rn <<<"$(binding_target "$3")"
  d=$(jq -r --arg u "$2" --arg k "$kind" --arg n "$ns" --arg rk "$rk" --arg rn "$rn" '
    [.[] | select(.uid == $u) | select(.kind != $k or .ns != $n or .roleKind != $rk or .roleName != $rn)
         | "\(.roleKind) \(.roleName)" + (if .ns == "-" then "" else " in \(.ns)" end)] | first // empty' <<<"$all")
  [ -n "$d" ] || return 1
  echo "$d"
}

# policy_ok: the admission policy that limits this controller to its own bindings (krateo-break-glass-bindings) and its binding exist, and the
# binding denies. The controller holds create and delete on bindings broadly and only that policy narrows it, so with the policy gone it makes
# NO binding (an error is logged, the grant stays Approved or its binding is not renewed). Ending access never waits for it: teardown deletes only
# bindings carrying the grant label and is never blocked by this check.
POLICY_NAME="${POLICY_NAME:-krateo-break-glass-bindings}"
policy_ok() {
  local b
  kubectl get validatingadmissionpolicies.admissionregistration.k8s.io "$POLICY_NAME" -o name >/dev/null 2>&1 || return 1
  b=$(kubectl get validatingadmissionpolicybindings.admissionregistration.k8s.io "$POLICY_NAME" -o json 2>/dev/null) || return 1
  jq -e --arg p "$POLICY_NAME" '.spec.policyName == $p and ((.spec.validationActions // []) | index("Deny") != null)' <<<"$b" >/dev/null 2>&1
}

# ensure_binding <grant> <uid> <scope json>: exactly the intended binding, named pam-<grant>-<uid>, its only subject the group
# <GROUP_PREFIX><grant>:<uid>. A binding of the same grant NAME under another uid (a deleted grant's, not yet garbage collected) is
# deleted first, so a re-created grant never inherits it and its old group is unbound before the new one is.
ensure_binding() {
  local g="$1" uid="$2" sc="$3" kind ns rk rn live err name="pam-$1-$2" b names
  policy_ok || { log "ERROR grant $g: the admission policy $POLICY_NAME or its binding is missing or does not deny: no binding is made"; return 1; }
  read -r kind ns rk rn <<<"$(binding_target "$sc")"
  local grp="$GROUP_PREFIX$g:$uid" want
  err=$(mktemp)
  names=$(list_bindings "$kind" "$ns" "$LBL=$g" 2>"$err") || { log "ERROR listing $kind for grant $g: $(head -c 200 "$err")"; rm -f "$err"; return 1; }
  rm -f "$err"
  for b in $names; do
    [ "$b" = "$name" ] || { log "grant $g: removing stale binding $b (another uid)"; kdel "$kind" "$ns" "$b" >/dev/null || return 1; }
  done
  want=$(jq -n --arg g "$g" --arg uid "$uid" --arg grp "$grp" --arg kind "$kind" --arg ns "$ns" --arg name "$name" --arg rk "$rk" --arg rn "$rn" --arg lbl "$LBL" --arg lbluid "$LBLUID" '
    {apiVersion:"rbac.authorization.k8s.io/v1",
     kind:(if ($kind|startswith("clusterrolebindings")) then "ClusterRoleBinding" else "RoleBinding" end),
     metadata:({name:$name, labels:{($lbl):$g, ($lbluid):$uid},
                ownerReferences:[{apiVersion:"breakglass.krateo.io/v1alpha1",kind:"Grant",name:$g,uid:$uid}]}
               + (if $ns=="-" then {} else {namespace:$ns} end)),
     roleRef:{apiGroup:"rbac.authorization.k8s.io",kind:$rk,name:$rn},
     subjects:[{apiGroup:"rbac.authorization.k8s.io",kind:"Group",name:$grp}]}')
  err=$(mktemp)
  if live=$(kget "$kind" "$ns" "$name" 2>"$err"); then
    rm -f "$err"
    if [ "$(jq -r --arg l "$LBL" '.metadata.labels[$l] // ""' <<<"$live")" != "$g" ]; then
      log "ERROR $kind $name exists and is not this grant's: left alone"; return 1
    fi
    if jq -e --argjson w "$want" '(.subjects == $w.subjects) and (.roleRef == $w.roleRef)' <<<"$live" >/dev/null; then note "$g" "binding $name present"; return 0; fi
    log "binding $name differs from the grant's: replacing it"
    kdel "$kind" "$ns" "$name" >/dev/null || return 1
  elif grep -q NotFound "$err"; then rm -f "$err"
  else log "ERROR reading $kind $name: $(head -c 200 "$err")"; rm -f "$err"; return 1; fi
  err=$(mktemp) || { log "ERROR grant $g: mktemp failed, $kind $name not created"; return 1; }
  kubectl create -f - <<<"$want" >/dev/null 2>"$err"; local crc=$?
  if [ $crc -eq 0 ]; then log "grant $g: bound group $grp ($kind $name -> $rk $rn), created rc=0"; rm -f "$err"
  else log "ERROR creating $kind $name, rc=$crc: $(head -c 300 "$err" | tr '\n' ' ')"; rm -f "$err"; return 1; fi
}

# teardown <grant> [scope json, unused]: every binding labelled with this grant's NAME, of EITHER kind and in EVERY namespace (whatever uid it was
# made for, whatever the scope declares now: a scope that changed kind or was removed must not leave an access with no end) and the Secret pam-<grant>.
teardown() {
  local g="$1" kind ns rc=0 out b all nb=0 secret=absent
  if all=$(list_all_bindings "$LBL=$g"); then
    while read -r kind ns b; do
      [ -n "$b" ] || continue
      if out=$(kdel "$kind" "$ns" "$b"); then nb=$((nb+1)); [ -z "$out" ] || log "grant $g: $out"; else log "ERROR deleting $kind $b"; rc=1; fi
    done < <(jq -r '.[] | "\(.kind) \(.ns) \(.name)"' <<<"$all")
  else log "ERROR listing the bindings of grant $g"; rc=1; fi
  out=$(kubectl -n "$CRED_NS" delete secrets "pam-$g" --ignore-not-found 2>&1) || { log "ERROR deleting Secret pam-$g: $(head -c 200 <<<"$out")"; rc=1; }
  case "$out" in *deleted*) log "grant $g: $out"; secret=deleted;; esac
  # never silent about what it did: logged when the outcome changes (a Revoked grant is swept every pass; the first pass that deletes something always logs)
  if [ "${SEENT[$g]:-}" != "$nb $secret $rc" ] || [ "$nb$secret" != "0absent" ]; then log "teardown $g: bindings deleted $nb, secret $secret, rc=$rc"; fi
  SEENT[$g]="$nb $secret $rc"
  return $rc
}

# sweep_orphans <"name uid" lines of the live grants>: deletes every binding (of either kind, in every namespace) that carries the grant label but
# whose grant is gone or has another uid. This is the cleanup for a grant that is already deleted.
sweep_orphans() {
  local live="$1" all kind ns b
  all=$(list_all_bindings "$LBL") || { log "ERROR listing the bindings for the orphan sweep"; return 0; }
  while read -r kind ns b; do
    [ -n "$b" ] || continue
    log "orphan $kind $b: its grant is gone or has another uid, deleting"; kdel "$kind" "$ns" "$b" >/dev/null
  done < <(jq -r --arg live "$live" '
      ($live|split("\n")|map(select(length>0)|split(" ")|{key:.[0],value:.[1]})|from_entries) as $m
      | .[] | select($m[.grant] != (.uid // "-")) | "\(.kind) \(.ns) \(.name)"' <<<"$all")
}

# rights_gone <grant> <uid>: reads back that the grant's access is really removed: no binding of this grant is left, and the Secret pam-<grant> is
# absent. The controller may not read Secrets, so the read back is a delete that finds nothing; a Secret it still deletes means "not yet". The
# Secret of a newer grant of the same name is left alone.
rights_gone() {
  local g="$1" uid="$2" all live out
  all=$(list_all_bindings "$LBL=$g") || return 1
  [ "$(jq --arg u "$uid" '[.[] | select(.uid == $u or .uid == "")] | length' <<<"$all")" = 0 ] || return 1
  live=$(kubectl get "$G" -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.uid}{"\n"}{end}') || return 1
  # name and uid are compared as whole strings: a name may hold dots, which a pattern would read as "any character"
  if jq -eRn --arg g "$g" --arg u "$uid" '[inputs | split(" ") | select(.[0] == $g) | .[1]] | length > 0 and index($u) == null' <<<"$live" >/dev/null; then return 0; fi
  out=$(kubectl -n "$CRED_NS" delete secrets "pam-$g" --ignore-not-found 2>&1 </dev/null) || return 1
  case "$out" in *deleted*) log "grant $g: $out"; return 1;; esac
}

patch_status() { # patch_status <grant> <resourceVersion> <status json>: a failure is logged with the exit code and kubectl's stderr (bounded)
  local perr prc; perr=$(mktemp) || { log "ERROR grant $1: mktemp failed, status not patched"; return 1; }
  kubectl patch "$G" "$1" --subresource=status --type=merge -p "$(jq -nc --arg rv "$2" --argjson s "$3" '{metadata:{resourceVersion:$rv},status:$s}')" >/dev/null 2>"$perr"; prc=$?
  [ $prc -eq 0 ] || log "ERROR grant $1: status patch $(jq -c . <<<"$3") failed, rc=$prc: $(head -c 300 "$perr" | tr '\n' ' ')"
  rm -f "$perr"; return $prc
}

# ---- Audit records of the steps of a grant (README, "Audit records") ----
# Derived from the Grant's STORED state on every pass, never from what this process saw happen, so several steps between two passes and a
# restart lose nothing. status.audit.recorded remembers ON THE GRANT the steps the collector accepted; a step not in it is sent again, with the same
# request id, phase and action: at least once, never marked before the collector answered 200 with an OTLP object rejecting no record. status.audit.times holds the
# time of a step the grant does not time itself, written before any record of it, so every repeat carries the same time.
# Runs AFTER every grant of the pass was reconciled and the orphans swept: a record that cannot be written never delays a revocation or an
# expiry. Each send is bounded by AUDIT_TIMEOUT; a failed send stops the sends of that pass (one wait per pass at most). Only the controller may
# write status.audit (the grant policy's last rule).
AUDIT_ENDPOINT="${AUDIT_ENDPOINT:-}"
AUDIT_URL="${AUDIT_ENDPOINT%/}/v1/logs"
AUDIT_TIMEOUT="${AUDIT_TIMEOUT:-3}"
AUDIT_MAX_RECORDS="${AUDIT_MAX_RECORDS:-100}"
AUDIT_MAX_GRANTS="${AUDIT_MAX_GRANTS:-25}"
AUDIT_OBSERVE_WITHIN="${AUDIT_OBSERVE_WITHIN:-120}"
AUDIT_ACTOR="${AUDIT_ACTOR:-}"
AUDIT_NAMES="${AUDIT_NAMES:-/config/audit-names.json}"
AUDIT_JQ="${AUDIT_JQ:-/config/audit-records.jq}"
AUDIT_DIR="${AUDIT_DIR:-/tmp/audit}"
AUDIT_BACKOFF_MAX="${AUDIT_BACKOFF_MAX:-300}"
AUDIT_HELD='[]'
AUDIT_UNSENT=0 AUDIT_BROKEN="" AUDIT_NOTE="" AUDIT_LAST_ERR="" AUDIT_LAST_KEY="" AUDIT_FAILS=0 AUDIT_NEXT=0
declare -A AUDIT_RJ_NEXT=() AUDIT_RJ_FAILS=()
audit_on() { [ -n "$AUDIT_ENDPOINT" ]; }
# with_end <status json>: an end the controller writes (phase Expired) carries its own time, in the same write, when the records are on.
with_end() { if audit_on; then jq -c --arg t "$(iso "$(now)")" '. + {audit:{times:{expired:$t}}}' <<<"$1"; else echo "$1"; fi; }
# audit_note <key> <message>: one line per CHANGE of the state of the sends (a collector that stays down is not logged every pass; the count is).
audit_note() { [ "$AUDIT_NOTE" = "$1" ] || { AUDIT_NOTE="$1"; log "$2"; }; }

# audit_rid <uid>: krateo.audit.request_id of every record of that grant: the first 16 bytes of SHA-256("grant:" + uid), base64url without
# padding (22 characters). Shared by all its steps; a step is told apart by its action.
declare -A AUDIT_RID=()
audit_rid() {
  local h
  h=$(printf '%s%s' "$(jq -r .requestIdPrefix "$AUDIT_NAMES")" "$1" | sha256sum | cut -c1-32) || return 1
  [ ${#h} = 32 ] || return 1
  printf '%b' "$(sed 's/../\\x&/g' <<<"$h")" | base64 | tr '+/' '-_' | tr -d '=\n'
}
# audit_rids <plan json>: {<uid>: request id} for every grant of the plan that has something to send, into AUDIT_DIR/rids.json (each computed
# once per process: call it in THIS shell, not in $(...), or the cache is lost). audit_fill <plan json>: the plan with those ids on its records.
audit_rids() {
  local uid lines=""
  while read -r uid; do
    [ -n "$uid" ] || continue
    [ -n "${AUDIT_RID[$uid]:-}" ] || AUDIT_RID[$uid]=$(audit_rid "$uid") || return 1
    lines+="$uid"$'\t'"${AUDIT_RID[$uid]}"$'\n'
  done < <(jq -r '.grants[].uid' <<<"$1")
  printf '%s' "$lines" | jq -R -n -c '[inputs | split("\t") | select((.[1] // "") != "") | {(.[0]): .[1]}] | add // {}' > "$AUDIT_DIR/rids.json"
}
audit_fill() {
  jq -c --slurpfile rid "$AUDIT_DIR/rids.json" --arg k "$(jq -r .keys.recordId "$AUDIT_NAMES")" \
    '.grants |= map(.uid as $u | .records |= map(.step as $s | .record.attributes |= map(if .key == $k then .value.stringValue = ($rid[0][$u] // "") else . end)))' <<<"$1"
}

# audit_plan <memory file> <t0> <now>: the plan (files/audit-records.jq) from the grant list on stdin (request ids from AUDIT_DIR/rids.json).
audit_plan() {
  jq -c --slurpfile n "$AUDIT_NAMES" --slurpfile sc "$SCOPES_FILE" --slurpfile m "$1" --slurpfile rid "$AUDIT_DIR/rids.json" \
     --argjson t0 "$2" --argjson now "$3" --argjson within "$AUDIT_OBSERVE_WITHIN" --arg actor "$AUDIT_ACTOR" -f "$AUDIT_JQ"
}

# audit_send <records json array, on stdin>: ONE OTLP/HTTP export request. rc 0 only when the collector answered 200 with a JSON object that
# rejects no record (partialSuccess.rejectedLogRecords absent or 0). Bounded: curl -m AUDIT_TIMEOUT, and a KILL two seconds later should curl itself hang.
audit_send() {
  local code rc rej resp="$AUDIT_DIR/response" cerr="$AUDIT_DIR/curl.err" body="$AUDIT_DIR/request.json"
  rm -f "$resp"
  jq -c --slurpfile n "$AUDIT_NAMES" '{resourceLogs:[{resource:{attributes:[{key:"service.name",value:{stringValue:$n[0].serviceName}}]},scopeLogs:[{scope:{name:$n[0].scope},logRecords:.}]}]}' > "$body" \
    || { AUDIT_LAST_KEY="body"; AUDIT_LAST_ERR="the request could not be built"; return 1; }
  code=$(timeout -s KILL $((AUDIT_TIMEOUT + 2)) curl -sS -m "$AUDIT_TIMEOUT" -o "$resp" -w '%{http_code}' -H 'Content-Type: application/json' --data-binary @"$body" "$AUDIT_URL" 2>"$cerr")
  rc=$?
  if [ $rc -ne 0 ]; then AUDIT_LAST_KEY="curl $rc"; AUDIT_LAST_ERR="no answer accepted (curl rc=$rc: $(head -c 160 "$cerr" 2>/dev/null | tr '\n' ' '))"; return 1; fi
  if [ "$code" != 200 ]; then AUDIT_LAST_KEY="http $code"; AUDIT_LAST_ERR="HTTP $code"; return 1; fi
  # an OTLP answer is a JSON object; anything else (an empty body, an HTML page from a proxy, a JSON array) is not an acceptance
  rej=$(jq -r 'if type == "object" then ((.partialSuccess.rejectedLogRecords // 0) | (tonumber? // "unreadable")) else "not-otlp" end' "$resp" 2>/dev/null | head -1)
  rej=${rej:-not-otlp}
  [ "$rej" = 0 ] && return 0
  if [[ "$rej" =~ ^[0-9]+$ ]]; then AUDIT_LAST_KEY="rejected"; AUDIT_LAST_ERR="HTTP 200 with $rej record(s) rejected: $(jq -r '.partialSuccess.errorMessage // ""' "$resp" | head -c 120)"
  elif [ "$rej" = unreadable ]; then AUDIT_LAST_KEY="not-otlp"; AUDIT_LAST_ERR="HTTP 200 with an unreadable rejectedLogRecords"
  else AUDIT_LAST_KEY="not-otlp"; AUDIT_LAST_ERR="HTTP 200 without an OTLP answer ($(head -c 80 "$resp" 2>/dev/null | tr '\n' ' '))"; fi
  return 1
}

# audit_mark <grant> <uid> <rv> <recorded json> <accepted steps json>: status.audit.recorded := recorded + accepted, on the resourceVersion read.
# On a refusal (a conflict) the grant is read again (the same uid only) and the union written once more. A mark that fails leaves the steps
# unmarked: they are sent again next pass, with the same request id, phase and action.
audit_mark() {
  local g=$1 uid=$2 rv=$3 rec=$4 acc=$5 live i
  for i in 1 2; do
    patch_status "$g" "$rv" "$(jq -nc --argjson a "$rec" --argjson b "$acc" '{audit:{recorded:(($a + $b) | unique)}}')" && return 0
    [ "$i" = 1 ] || break
    live=$(kubectl get "$G" "$g" -o json 2>/dev/null) || return 1
    [ "$(jq -r .metadata.uid <<<"$live")" = "$uid" ] || return 1
    rv=$(jq -r .metadata.resourceVersion <<<"$live"); rec=$(jq -c '.status.audit.recorded // []' <<<"$live")
  done
  return 1
}

# audit_hold: a record that says the program itself ended the grant is sent only once rights_gone confirms it. Until then it is held: unsent,
# kept like any other, tried again every pass. Changes $units and AUDIT_HELD (the caller's).
audit_hold() {
  local key name uid
  key=$(jq -r '.keys.actedByProgram' "$AUDIT_NAMES")
  while IFS=$'\t' read -r name uid; do
    [ -n "$name" ] || continue
    rights_gone "$name" "$uid" && continue
    log "ERROR audit: grant $name: its access is not confirmed as removed, the record of its end waits"
    AUDIT_HELD=$(jq -c --arg u "$uid" '. + [$u]' <<<"$AUDIT_HELD")
    # of a grant that is gone, the whole unit waits: an accepted unit drops its copy
    units=$(jq -c --arg u "$uid" --arg k "$key" '[.[] | if .uid != $u then . elif .orphan then empty
      else .records |= map(select(any(.record.attributes[]; .key == $k) | not)) end | select(.records | length > 0)]' <<<"$units")
  done < <(jq -r --arg k "$key" '.[] | select(any(.records[].record.attributes[]; .key == $k)) | [.name, .uid] | @tsv' <<<"$units")
}

# audit_pass: the audit stage of one pass. Reads ONE live list of the grants, then:
#   1. writes the time of each step the grant does not time itself and the controller can bound (files/audit-records.jq), each on the
#      resourceVersion listed (a write that lost a race is skipped; its record waits for the next pass);
#   2. sends the records not yet accepted: first those of grants deleted before their records were accepted (kept in AUDIT_DIR from the last
#      pass, the only copy), then those of at most AUDIT_MAX_GRANTS grants, newest first, AUDIT_MAX_RECORDS per request, a grant's records
#      always in one request; a send that fails ends the sends of the pass;
#   3. marks each grant's accepted steps (audit_mark) and keeps what is left in AUDIT_DIR (pending.json, orphans.json; an emptyDir: a container
#      restart keeps it, a new pod does not).
# AUDIT_UNSENT is then the number of records still not accepted (the pass summary shows it).
audit_pass() {
  local t0 t1 list err plan name rv times out stamped=0 units alone chunks nchunks i u n rc t one chunk pass_failed=0 acc_orphans='[]' acc_grants='[]' orphan uid rec steps
  AUDIT_HELD='[]'
  # the controller's own username is the actor of every record: without it (or without curl) no record is sent, and the pass line says why
  AUDIT_BROKEN=""
  [ -n "$AUDIT_ACTOR" ] || AUDIT_BROKEN="AUDIT_ACTOR (the controller's own username) is empty"
  command -v curl >/dev/null || AUDIT_BROKEN="curl is not in the image"
  if [ -n "$AUDIT_BROKEN" ]; then audit_note broken "ERROR audit: $AUDIT_BROKEN: no record is sent"; return 0; fi
  mkdir -p "$AUDIT_DIR" || { log "ERROR audit: cannot create $AUDIT_DIR, no record this pass"; return 0; }
  [ -s "$AUDIT_DIR/memory.json" ] || echo null > "$AUDIT_DIR/memory.json"
  [ -s "$AUDIT_DIR/orphans.json" ] || echo '[]' > "$AUDIT_DIR/orphans.json"
  [ -s "$AUDIT_DIR/rids.json" ] || echo '{}' > "$AUDIT_DIR/rids.json"
  err=$(mktemp) || { log "ERROR audit: mktemp failed, no record this pass"; return 0; }
  t0=$(now)
  if ! list=$(kubectl get "$G" -o json 2>"$err"); then
    log "ERROR audit: listing the grants failed, no record this pass: $(head -c 200 "$err" | tr '\n' ' ')"; rm -f "$err"; return 0
  fi
  t1=$(now)
  plan=$(audit_plan "$AUDIT_DIR/memory.json" "$t0" "$t1" <<<"$list") || { log "ERROR audit: the plan could not be computed, no record this pass"; rm -f "$err"; return 0; }
  # 1. step times, before any record of those steps
  while IFS=$'\t' read -r name rv times; do
    [ -n "$name" ] || continue
    if out=$(kubectl patch "$G" "$name" --subresource=status --type=merge -o json \
               -p "$(jq -nc --arg rv "$rv" --argjson t "$times" '{metadata:{resourceVersion:$rv},status:{audit:{times:$t}}}')" 2>"$err"); then
      list=$(jq -c --argjson o "$out" '.items |= map(if .metadata.uid == $o.metadata.uid then $o else . end)' <<<"$list"); stamped=1
      log "grant $name: step time written $(jq -c . <<<"$times")"
    else log "ERROR grant $name: the time of a step could not be written, no record of it this pass: $(head -c 200 "$err" | tr '\n' ' ')"; fi
  done < <(jq -r '.stamps[] | [.name, .rv, (.times | tojson)] | @tsv' <<<"$plan")
  rm -f "$err"
  jq -c .memory <<<"$plan" > "$AUDIT_DIR/memory.json.new" && mv "$AUDIT_DIR/memory.json.new" "$AUDIT_DIR/memory.json"
  if [ "$stamped" = 1 ]; then
    # the plan again on the written grants (the memory just written decides every step exactly as the one before it did)
    plan=$(audit_plan "$AUDIT_DIR/memory.json" "$t0" "$t1" <<<"$list") || return 0
  fi
  audit_rids "$plan" && plan=$(audit_fill "$plan") || { log "ERROR audit: the request ids could not be computed, no record this pass"; return 0; }
  # grants that were pending at the end of the last pass and are gone now: their records are kept (orphans.json) until the collector accepts them
  if [ -s "$AUDIT_DIR/pending.json" ]; then
    jq -c --slurpfile p "$AUDIT_DIR/pending.json" '[.items[].metadata.uid] as $live | [$p[0][] | select(.uid as $u | $live | any(.[]; . == $u) | not)]' <<<"$list" \
      > "$AUDIT_DIR/gone.json" 2>/dev/null || echo '[]' > "$AUDIT_DIR/gone.json"
    while IFS=$'\t' read -r name uid n; do
      log "ERROR grant $name ($uid) is gone with $n step(s) not yet recorded: they are sent from the controller's own copy (lost if the pod is replaced first)"
    done < <(jq -r '.[] | [.name, .uid, (.records | length)] | @tsv' "$AUDIT_DIR/gone.json")
    jq -c --slurpfile g "$AUDIT_DIR/gone.json" '(. + $g[0]) | unique_by(.uid)' "$AUDIT_DIR/orphans.json" > "$AUDIT_DIR/orphans.json.new" \
      && mv "$AUDIT_DIR/orphans.json.new" "$AUDIT_DIR/orphans.json"
  fi
  # 2. and 3. send, then mark. Nothing is sent while the collector is in its back-off (repeated failures, AUDIT_NEXT); grants whose records the
  # collector rejected are sent alone, each on its own back-off (AUDIT_RJ_NEXT), so one bad record neither blocks the others nor has them
  # stored again on every pass.
  if [ "$(now)" -lt "$AUDIT_NEXT" ]; then
    audit_keep; return 0
  fi
  units=$(jq -c --slurpfile o "$AUDIT_DIR/orphans.json" --argjson max "$AUDIT_MAX_GRANTS" '[($o[0][] | .orphan = true)] + .grants[:$max]' <<<"$plan")
  audit_hold
  alone=$(jq -c --argjson rj "$(audit_rj_json)" '[.[] | select(.uid as $u | $rj | has($u))]' <<<"$units")
  units=$(jq -c --argjson rj "$(audit_rj_json)" '[.[] | select(.uid as $u | $rj | has($u) | not)]' <<<"$units")
  chunks=$(jq -c --argjson max "$AUDIT_MAX_RECORDS" '
    reduce .[] as $u ([[]]; if (.[-1] | length) > 0 and ((.[-1] | map(.records | length) | add) + ($u.records | length)) > $max then . + [[$u]] else .[-1] += [$u] end)
    | map(select(length > 0))' <<<"$units")
  nchunks=$(jq length <<<"$chunks")
  for ((i = 0; i < nchunks; i++)); do
    chunk=$(jq -c ".[$i]" <<<"$chunks")
    audit_try "$chunk"; rc=$?
    if [ $rc = 0 ]; then audit_accepted "$chunk"
    elif [ $rc = 1 ]; then
      # part of the request was rejected: the grants one by one, so that only the one with a bad record stays unsent
      n=$(jq length <<<"$chunk")
      for ((u = 0; u < n; u++)); do
        one=$(jq -c "[.[$u]]" <<<"$chunk")
        audit_try "$one"; rc=$?
        if [ $rc = 0 ]; then audit_accepted "$one"
        elif [ $rc = 1 ]; then audit_rejected "$one"
        else audit_failed "$one"; break 2; fi
      done
    else audit_failed "$chunk"; break; fi
  done
  if [ "$pass_failed" = 0 ]; then
    t=$(now)
    while read -r one; do
      [ -n "$one" ] || continue
      [ "$t" -ge "${AUDIT_RJ_NEXT[$(jq -r '.[0].uid' <<<"$one")]:-0}" ] || continue
      audit_try "$one"; rc=$?
      if [ $rc = 0 ]; then audit_accepted "$one"
      elif [ $rc = 1 ]; then audit_rejected "$one"
      else audit_failed "$one"; break; fi
    done < <(jq -c '.[] | [.]' <<<"$alone")
  fi
  audit_keep
}

# audit_try <units json>: ONE request with all records of these units. rc 0 accepted, 1 the collector rejected part of it (a record it will
# never take), 2 any other failure (no answer, time limit, HTTP status, an answer that is not OTLP).
audit_try() {
  # audit_send in THIS shell (not the right side of a pipe): it reports why a send failed in AUDIT_LAST_ERR
  audit_send < <(jq -c '[.[].records[].record]' <<<"$1") && return 0
  [ "$AUDIT_LAST_KEY" = rejected ] && return 1
  return 2
}
# audit_accepted <units json>: the collector took them: mark each grant (or drop each orphan), clear its rejection back-off, and the collector's.
audit_accepted() {
  local orphan name uid rv rec steps
  AUDIT_FAILS=0 AUDIT_NEXT=0
  audit_note ok "audit: the collector accepts records"
  while IFS=$'\t' read -r orphan name uid rv rec steps; do
    unset "AUDIT_RJ_NEXT[$uid]" "AUDIT_RJ_FAILS[$uid]"
    if [ "$orphan" = true ]; then acc_orphans=$(jq -c --arg u "$uid" '. + [$u]' <<<"$acc_orphans"); log "grant $name ($uid, gone): steps recorded $steps"
    else
      acc_grants=$(jq -c --arg u "$uid" '. + [$u]' <<<"$acc_grants")
      if audit_mark "$name" "$uid" "$rv" "$rec" "$steps"; then log "grant $name: steps recorded $steps"
      else log "ERROR grant $name: steps $steps were accepted by the collector but could not be marked on the grant; they will be sent again (same request id, phase and action)"; fi
    fi
  done < <(jq -r '.[] | [(.orphan // false), .name, .uid, (.rv // "-"), ((.recorded // []) | tojson), ([.records[].step] | tojson)] | @tsv' <<<"$1")
}
# audit_backoff <consecutive failures>: seconds to wait before the next try: none after one failure, then INTERVAL doubled per failure, at most
# AUDIT_BACKOFF_MAX.
audit_backoff() { local n=$1 d=0; if [ "$n" -ge 2 ]; then d=$INTERVAL; while [ "$n" -gt 2 ] && [ "$d" -lt "$AUDIT_BACKOFF_MAX" ]; do d=$((d * 2)); n=$((n - 1)); done; fi; [ "$d" -le "$AUDIT_BACKOFF_MAX" ] || d=$AUDIT_BACKOFF_MAX; echo "$d"; }
# audit_rejected <one unit json>: the collector rejects a record of this grant: it is sent alone from now on, each try later than the last.
audit_rejected() {
  local uid name f d
  uid=$(jq -r '.[0].uid' <<<"$1"); name=$(jq -r '.[0].name' <<<"$1")
  f=$(( ${AUDIT_RJ_FAILS[$uid]:-0} + 1 )); AUDIT_RJ_FAILS[$uid]=$f
  d=$(audit_backoff $((f + 1))); AUDIT_RJ_NEXT[$uid]=$(( $(now) + d ))
  log "ERROR grant $name: the collector rejects its records ($AUDIT_LAST_ERR); sent alone from now on, next try in ${d}s"
}
# audit_failed <units json>: the collector did not answer as it should: nothing more is sent this pass, and after repeated failures nothing for a while.
audit_failed() {
  local n d
  n=$(jq '[.[].records[]] | length' <<<"$1")
  pass_failed=1
  AUDIT_FAILS=$((AUDIT_FAILS + 1)); d=$(audit_backoff "$AUDIT_FAILS"); AUDIT_NEXT=$(( $(now) + d ))
  audit_note "fail $AUDIT_LAST_KEY" "ERROR audit: the collector at $AUDIT_URL did not accept $n record(s): $AUDIT_LAST_ERR; they stay unsent and are sent again later"
  [ "$d" = 0 ] || log "audit: $AUDIT_FAILS failures in a row, next send in ${d}s"
}
audit_rj_json() { local u out='{}'; for u in "${!AUDIT_RJ_NEXT[@]}"; do out=$(jq -c --arg u "$u" '. + {($u): true}' <<<"$out"); done; echo "$out"; }
# audit_keep: what is left unsent goes to AUDIT_DIR, and AUDIT_UNSENT counts it.
audit_keep() {
  jq -c --argjson a "$acc_orphans" '[.[] | select(.uid as $u | $a | any(.[]; . == $u) | not)]' "$AUDIT_DIR/orphans.json" > "$AUDIT_DIR/orphans.json.new" \
    && mv "$AUDIT_DIR/orphans.json.new" "$AUDIT_DIR/orphans.json"
  # a grant with a held record keeps that record pending although the collector took its others
  jq -c --argjson a "$acc_grants" --argjson h "$AUDIT_HELD" --arg k "$(jq -r '.keys.actedByProgram' "$AUDIT_NAMES")" '[.grants[] | .uid as $u
    | if ($a | index($u)) == null then .
      elif ($h | index($u)) != null then .records |= map(select(any(.record.attributes[]; .key == $k)))
      else empty end | {name, uid, records}]' <<<"$plan" > "$AUDIT_DIR/pending.json"
  AUDIT_UNSENT=$(jq -s '[.[][].records[]] | length' "$AUDIT_DIR/pending.json" "$AUDIT_DIR/orphans.json")
}

# refresh_declared <grant> <rv> <scope json> <live grant>: keeps status.scopeReadsSecrets equal to the scope's declaration NOW while the grant is
# Requested or Approved (the approver decides by it). rc 0 when it wrote.
refresh_declared() {
  local want; [ -n "$3" ] || return 1
  want=$(scope_declares "$3")
  [ "$(jq -c '.status.scopeReadsSecrets // false' <<<"$4")" != "$want" ] || return 1
  patch_status "$1" "$2" "$(jq -nc --argjson rs "$want" '{scopeReadsSecrets:$rs}')" && log "grant $1: scopeReadsSecrets now $want (the scope's declaration changed)"
}

reconcile() {
  local g="$1" live phase uid rv scope sc dur d exp t
  local rerr; rerr=$(mktemp) || { log "ERROR grant $g: mktemp failed"; PH_ERR=$((PH_ERR+1)); return 0; }
  if ! live=$(kubectl get "$G" "$g" -o json 2>"$rerr"); then   # live read
    if grep -q NotFound "$rerr"; then note "$g" "gone since the list"; else log "ERROR grant $g: live read failed: $(head -c 200 "$rerr")"; PH_ERR=$((PH_ERR+1)); fi
    rm -f "$rerr"; return 0
  fi
  rm -f "$rerr"
  phase=$(jq -r '.status.phase // ""' <<<"$live"); uid=$(jq -r .metadata.uid <<<"$live"); rv=$(jq -r .metadata.resourceVersion <<<"$live")
  scope=$(jq -r .spec.scope <<<"$live"); sc=$(scope_of "$scope")
  local rawexp pexp branch; rawexp=$(jq -r '.status.expiresAt // ""' <<<"$live")
  case "$phase" in Active) ;; *) note "$g" "phase '${phase:-none}'";; esac   # a state change is logged; Active has its own lines
  case "$phase" in
    "") patch_status "$g" "$rv" "$(jq -nc --argjson rs "$(scope_declares "$sc")" '{phase:"Requested",scopeReadsSecrets:$rs}')" && log "grant $g: Requested" ;;
    Approved)
      [ -n "$sc" ] || { log "ERROR grant $g: scope $scope is not declared"; return 0; }
      if refresh_declared "$g" "$rv" "$sc" "$live"; then return 0; fi   # the status moved: the next pass activates, on a fresh resourceVersion
      dur=$(jq -r '.spec.duration // "1h"' <<<"$live"); d=$(secs "$dur") || { log "ERROR grant $g: bad duration $dur"; return 0; }
      # Active means usable: the binding first, the phase only once it exists. A failed create leaves the grant Approved (the next pass
      # retries); a failed status write leaves the binding, which the next pass finds and keeps (ensure_binding is idempotent), and the
      # expiry is computed here, after the binding, at activation, so retries never extend the maximum duration.
      if ! scope_check "$sc"; then
        # No binding is made for a scope that reaches Secrets undeclared, nor on an error: the grant stays Approved with the reason in its status.
        log "ERROR grant $g: no binding, grant stays Approved: $SCOPE_REASON"; PH_ERR=$((PH_ERR+1))
        [ "$(jq -r '.status.reason // ""' <<<"$live")" = "$SCOPE_REASON" ] || patch_status "$g" "$rv" "$(jq -nc --arg r "$SCOPE_REASON" '{reason:$r}')"
        return 0
      fi
      ensure_binding "$g" "$uid" "$sc" || { log "ERROR grant $g: binding not created, grant stays Approved, retrying next pass"; PH_ERR=$((PH_ERR+1)); return 0; }
      t=$(now); exp=$(( t + d ))
      patch_status "$g" "$rv" "$(jq -nc --arg a "$(iso "$t")" --arg e "$(iso "$exp")" --argjson rs "$(scope_declares "$sc")" '{phase:"Active",approvedAt:$a,expiresAt:$e,reason:"",scopeReadsSecrets:$rs}')" \
        && log "grant $g: Active until $(iso "$exp") (approved by $(jq -r '.status.approvedBy' <<<"$live"))" ;;
    Active)
      exp=$(toepoch "$rawexp"); pexp="${exp:-unparsed}"
      if [ -z "$exp" ]; then branch=unparsed-expiry
        decide "$g" "Active|$rawexp|$pexp|$branch" "phase=Active expiresAt='$rawexp' exp=$pexp now=$(now) branch=$branch (no teardown)"
        log "ERROR grant $g: expiresAt '$rawexp' is missing or not an RFC 3339 time; left Active, not torn down"; PH_ERR=$((PH_ERR+1))
      elif [ "$(now)" -ge "$exp" ]; then branch=expire
        decide "$g" "Active|$rawexp|$pexp|$branch" "phase=Active expiresAt='$rawexp' exp=$pexp now=$(now) branch=$branch"
        if teardown "$g" "$sc"; then patch_status "$g" "$rv" "$(with_end '{"phase":"Expired"}')" && log "grant $g: Expired, binding and Secret removed"; else log "ERROR grant $g: teardown failed, rc=$?, grant left Active"; fi
      else branch=bind
        decide "$g" "Active|$rawexp|$pexp|$branch" "phase=Active expiresAt='$rawexp' exp=$pexp now=$(now) branch=$branch scope=$scope"
        PH_ACTIVE=$((PH_ACTIVE+1))
        if [ -z "$sc" ]; then
          # The scope is gone from the values: the grant ends at once, whatever binding it holds (teardown finds bindings of either kind by label).
          if teardown "$g" ""; then
            patch_status "$g" "$rv" "$(with_end "$(jq -nc --arg r "ScopeRemoved: the scope $scope is no longer declared" '{phase:"Expired",reason:$r}')")" && log "grant $g: ended at once, the scope $scope is no longer declared"
          else log "ERROR grant $g: scope $scope is not declared and the teardown failed, rc=$?, grant left Active"; PH_ERR=$((PH_ERR+1)); fi
        elif ! scope_check "$sc"; then
          # EVERY pass: a role can widen after the grant was made (an aggregated role gains a rule). Reaching Secrets undeclared, or a role that is gone,
          # ends the grant at once (bindings and credential removed, phase Expired, the reason in status.reason). An ERROR in the check makes no new
          # binding and leaves the existing one: a failed read is not a finding, and the grant ends by itself at expiresAt.
          if [ "$SCOPE_KIND" = error ]; then log "ERROR grant $g: $SCOPE_REASON; no binding made this pass"; PH_ERR=$((PH_ERR+1))
          elif teardown "$g" "$sc"; then
            patch_status "$g" "$rv" "$(with_end "$(jq -nc --arg r "$SCOPE_REASON" '{phase:"Expired",reason:$r}')")" && log "grant $g: ended at once, bindings and Secret removed: $SCOPE_REASON"
          else log "ERROR grant $g: teardown failed, rc=$?, grant left Active: $SCOPE_REASON"; PH_ERR=$((PH_ERR+1)); fi
        else
          chg=$(binding_changed "$g" "$uid" "$sc"); crc=$?
          if [ $crc -eq 2 ]; then log "ERROR grant $g: cannot read its bindings; no binding made this pass"; PH_ERR=$((PH_ERR+1))
          elif [ $crc -eq 0 ]; then
            # The scope was re-declared (another role, or the other kind of binding) after this grant was bound: it is not moved, it ends and every
            # binding of the grant goes, of either kind; a new grant is filed.
            if teardown "$g" "$sc"; then
              patch_status "$g" "$rv" "$(with_end "$(jq -nc --arg r "ScopeChanged: the scope $scope now binds $(jq -r '.clusterRole // .role.name' <<<"$sc"), this grant was bound to $chg; file a new grant" '{phase:"Expired",reason:$r}')")" && log "grant $g: ended at once, the scope $scope changed ($chg -> $(jq -r '.clusterRole // .role.name' <<<"$sc"))"
            else log "ERROR grant $g: teardown failed, rc=$?, grant left Active"; PH_ERR=$((PH_ERR+1)); fi
          elif ensure_binding "$g" "$uid" "$sc"; then PH_BOUND=$((PH_BOUND+1))
          else PH_ERR=$((PH_ERR+1)); fi
        fi
      fi ;;
    Revoked|Denied|Expired)
      decide "$g" "$phase|$rawexp|teardown" "phase=$phase expiresAt='$rawexp' now=$(now) branch=teardown (sweep every pass)"
      teardown "$g" "$sc" || log "ERROR grant $g: teardown rc=$?" ;;
    Requested) refresh_declared "$g" "$rv" "$sc" "$live" ;;   # waiting for an approver; what the approver sees is kept current
    *) log "ERROR grant $g: unknown phase '$phase', nothing done"; PH_ERR=$((PH_ERR+1)) ;;
  esac
}

PASSES=0 LAST_SUMMARY=""
pass() {
  local pairs names g n summary
  PASSES=$((PASSES+1)); PH_ACTIVE=0 PH_BOUND=0 PH_ERR=0
  if ! pairs=$(kubectl get "$G" -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.uid}{"\n"}{end}'); then
    log "ERROR listing grants"; PH_ERR=1; n=0
  else
    names=$(cut -d' ' -f1 <<<"$pairs"); n=$(grep -c . <<<"$pairs")
    for g in $names; do reconcile "$g"; touch "$HEARTBEAT_FILE"; done
    sweep_orphans "$pairs"
  fi
  touch "$HEARTBEAT_FILE"
  # the records, LAST: every revocation and expiry of this pass is already done
  if audit_on; then audit_pass; touch "$HEARTBEAT_FILE"; fi
  summary="$n grants, $PH_ACTIVE active, $PH_BOUND bound, $PH_ERR errors"
  if audit_on; then if [ -n "$AUDIT_BROKEN" ]; then summary="$summary, audit records not sent: $AUDIT_BROKEN"; else summary="$summary, $AUDIT_UNSENT audit records unsent"; fi; fi
  if [ "$summary" != "$LAST_SUMMARY" ] || [ $((PASSES % HEARTBEAT_EVERY)) -eq 0 ]; then log "pass $PASSES: $summary"; LAST_SUMMARY="$summary"; fi
}

[ "${CONTROLLER_LIB:-0}" = 1 ] && return 0   # sourced by tests/reconcile.sh: functions only
log "break-glass controller started (interval ${INTERVAL}s, credentials namespace $CRED_NS)"
if audit_on; then
  log "audit records on: $AUDIT_URL, ${AUDIT_TIMEOUT}s per send, at most $AUDIT_MAX_RECORDS records per send and $AUDIT_MAX_GRANTS grants per pass"
  command -v curl >/dev/null || log "ERROR audit: curl is not in the image: no record is sent"
  [ -n "$AUDIT_ACTOR" ] || log "ERROR audit: AUDIT_ACTOR (the controller's own username, the actor of every record) is empty: no record is sent"
fi
touch "$HEARTBEAT_FILE"
while :; do
  pass
  [ "${ONESHOT:-0}" = 1 ] && exit 0
  sleep "$INTERVAL"
done
