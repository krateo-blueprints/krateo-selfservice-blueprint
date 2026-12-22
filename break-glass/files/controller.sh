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
# Env: GROUP_PREFIX (certGroupPrefix, required), INTERVAL (s), CREDENTIALS_NS, SCOPES_FILE (JSON list of {name, clusterRole | role:{namespace,name}}), ONESHOT=1 runs one pass,
#      REQUEST_TIMEOUT (seconds per kubectl call, default 20), HEARTBEAT_FILE (default /tmp/heartbeat), HEARTBEAT_EVERY (passes, default 20).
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

patch_status() { # patch_status <grant> <resourceVersion> <status json>: a failure is logged with the exit code and kubectl's stderr (bounded)
  local perr prc; perr=$(mktemp) || { log "ERROR grant $1: mktemp failed, status not patched"; return 1; }
  kubectl patch "$G" "$1" --subresource=status --type=merge -p "$(jq -nc --arg rv "$2" --argjson s "$3" '{metadata:{resourceVersion:$rv},status:$s}')" >/dev/null 2>"$perr"; prc=$?
  [ $prc -eq 0 ] || log "ERROR grant $1: status patch $(jq -c . <<<"$3") failed, rc=$prc: $(head -c 300 "$perr" | tr '\n' ' ')"
  rm -f "$perr"; return $prc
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
        if teardown "$g" "$sc"; then patch_status "$g" "$rv" '{"phase":"Expired"}' && log "grant $g: Expired, binding and Secret removed"; else log "ERROR grant $g: teardown failed, rc=$?, grant left Active"; fi
      else branch=bind
        decide "$g" "Active|$rawexp|$pexp|$branch" "phase=Active expiresAt='$rawexp' exp=$pexp now=$(now) branch=$branch scope=$scope"
        PH_ACTIVE=$((PH_ACTIVE+1))
        if [ -z "$sc" ]; then
          # The scope is gone from the values: the grant ends at once, whatever binding it holds (teardown finds bindings of either kind by label).
          if teardown "$g" ""; then
            patch_status "$g" "$rv" "$(jq -nc --arg r "ScopeRemoved: the scope $scope is no longer declared" '{phase:"Expired",reason:$r}')" && log "grant $g: ended at once, the scope $scope is no longer declared"
          else log "ERROR grant $g: scope $scope is not declared and the teardown failed, rc=$?, grant left Active"; PH_ERR=$((PH_ERR+1)); fi
        elif ! scope_check "$sc"; then
          # EVERY pass: a role can widen after the grant was made (an aggregated role gains a rule). Reaching Secrets undeclared, or a role that is gone,
          # ends the grant at once (bindings and credential removed, phase Expired, the reason in status.reason). An ERROR in the check makes no new
          # binding and leaves the existing one: a failed read is not a finding, and the grant ends by itself at expiresAt.
          if [ "$SCOPE_KIND" = error ]; then log "ERROR grant $g: $SCOPE_REASON; no binding made this pass"; PH_ERR=$((PH_ERR+1))
          elif teardown "$g" "$sc"; then
            patch_status "$g" "$rv" "$(jq -nc --arg r "$SCOPE_REASON" '{phase:"Expired",reason:$r}')" && log "grant $g: ended at once, bindings and Secret removed: $SCOPE_REASON"
          else log "ERROR grant $g: teardown failed, rc=$?, grant left Active: $SCOPE_REASON"; PH_ERR=$((PH_ERR+1)); fi
        else
          chg=$(binding_changed "$g" "$uid" "$sc"); crc=$?
          if [ $crc -eq 2 ]; then log "ERROR grant $g: cannot read its bindings; no binding made this pass"; PH_ERR=$((PH_ERR+1))
          elif [ $crc -eq 0 ]; then
            # The scope was re-declared (another role, or the other kind of binding) after this grant was bound: it is not moved, it ends and every
            # binding of the grant goes, of either kind; a new grant is filed.
            if teardown "$g" "$sc"; then
              patch_status "$g" "$rv" "$(jq -nc --arg r "ScopeChanged: the scope $scope now binds $(jq -r '.clusterRole // .role.name' <<<"$sc"), this grant was bound to $chg; file a new grant" '{phase:"Expired",reason:$r}')" && log "grant $g: ended at once, the scope $scope changed ($chg -> $(jq -r '.clusterRole // .role.name' <<<"$sc"))"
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
  summary="$n grants, $PH_ACTIVE active, $PH_BOUND bound, $PH_ERR errors"
  if [ "$summary" != "$LAST_SUMMARY" ] || [ $((PASSES % HEARTBEAT_EVERY)) -eq 0 ]; then log "pass $PASSES: $summary"; LAST_SUMMARY="$summary"; fi
}

[ "${CONTROLLER_LIB:-0}" = 1 ] && return 0   # sourced by tests/reconcile.sh: functions only
log "break-glass controller started (interval ${INTERVAL}s, credentials namespace $CRED_NS)"
touch "$HEARTBEAT_FILE"
while :; do
  pass
  [ "${ONESHOT:-0}" = 1 ] && exit 0
  sleep "$INTERVAL"
done
