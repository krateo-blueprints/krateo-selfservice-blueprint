#!/usr/bin/env bash
# Break-glass controller: a reconcile loop over LIVE reads (kubectl talks to the API server on every call, never to an informer
# cache), like trial-reaper. For each Grant:
#   (none)    stamp phase Requested
#   Approved  activate: approvedAt = now, expiresAt = now + spec.duration, phase Active
#   Active    before expiresAt: ensure ONE binding exists, named pam-<grant>-<uid>, whose only subject is the Group
#             <GROUP_PREFIX><grant>:<uid> (<uid> = the live Grant's metadata.uid, so a re-created Grant of the same name is a new group);
#             at or after expiresAt: delete the binding and the gateway's Secret pam-<grant>, then phase Expired
#   Revoked, Denied, Expired   delete the binding(s) and the Secret, every pass (an idempotent sweep: a credential written by authn
#             after the revoke is removed on the next pass)
# Every pass also sweeps ORPHANS: a binding carrying the grant label whose grant is gone, or whose uid is not the live grant's, is deleted.
# Every decision is made on a GET issued just before it; every phase write carries the resourceVersion that GET returned, so a
# revoke that lands in between wins and the write is refused.
# Env: GROUP_PREFIX (certGroupPrefix, required), INTERVAL (s), CREDENTIALS_NS, SCOPES_FILE (JSON list of {name, clusterRole | role:{namespace,name}}), ONESHOT=1 runs one pass.
set -uo pipefail
INTERVAL="${INTERVAL:-15}"
CRED_NS="${CREDENTIALS_NS:-krateo-pam-credentials}"
SCOPES_FILE="${SCOPES_FILE:-/config/scopes.json}"
G=grants.breakglass.krateo.io
LBL=breakglass.krateo.io/grant
LBLUID=breakglass.krateo.io/grant-uid
GROUP_PREFIX="${GROUP_PREFIX:?GROUP_PREFIX is required (the chart value certGroupPrefix)}"
log() { echo "$(date -u +%FT%TZ) $*"; }
now() { date -u +%s; }
iso() { jq -rn --argjson t "$1" '$t|todate'; }
toepoch() { jq -rn --arg t "$1" '$t|fromdateiso8601' 2>/dev/null; }
secs() { # 1h30m -> 5400
  [[ "$1" =~ ^(([0-9]+)h)?(([0-9]+)m)?(([0-9]+)s)?$ ]] || return 1
  echo $(( 10#${BASH_REMATCH[2]:-0} * 3600 + 10#${BASH_REMATCH[4]:-0} * 60 + 10#${BASH_REMATCH[6]:-0} ))
}
scope_of() { jq -c --arg n "$1" '.[]|select(.name==$n)' "$SCOPES_FILE"; }

# binding_target <scope json>: prints "<kind> <namespace or -> <roleKind> <roleName>"
binding_target() {
  local sc="$1"
  if [ "$(jq -r 'has("clusterRole")' <<<"$sc")" = true ]; then
    echo "clusterrolebinding - ClusterRole $(jq -r .clusterRole <<<"$sc")"
  else
    echo "rolebinding $(jq -r .role.namespace <<<"$sc") Role $(jq -r .role.name <<<"$sc")"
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

# ensure_binding <grant> <uid> <scope json>: exactly the intended binding, named pam-<grant>-<uid>, its only subject the group
# <GROUP_PREFIX><grant>:<uid>. A binding of the same grant NAME under another uid (a deleted grant's, not yet garbage collected) is
# deleted first, so a re-created grant never inherits it and its old group is unbound before the new one is.
ensure_binding() {
  local g="$1" uid="$2" sc="$3" kind ns rk rn live err name="pam-$1-$2" b names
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
     kind:(if $kind=="clusterrolebinding" then "ClusterRoleBinding" else "RoleBinding" end),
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
    if jq -e --argjson w "$want" '(.subjects == $w.subjects) and (.roleRef == $w.roleRef)' <<<"$live" >/dev/null; then return 0; fi
    log "binding $name differs from the grant's: replacing it"
    kdel "$kind" "$ns" "$name" >/dev/null || return 1
  elif grep -q NotFound "$err"; then rm -f "$err"
  else log "ERROR reading $kind $name: $(head -c 200 "$err")"; rm -f "$err"; return 1; fi
  if kubectl create -f - <<<"$want" >/dev/null; then log "grant $g: bound group $grp ($kind $name -> $rk $rn)"; else log "ERROR creating $kind $name"; return 1; fi
}

# teardown <grant> <scope json or empty>: every binding labelled with this grant's NAME (whatever uid it was made for) and the Secret
# pam-<grant>.
teardown() {
  local g="$1" sc="$2" kind ns rk rn rc=0 out b names
  if [ -n "$sc" ]; then
    read -r kind ns rk rn <<<"$(binding_target "$sc")"
    if names=$(list_bindings "$kind" "$ns" "$LBL=$g" 2>/dev/null); then
      for b in $names; do
        if out=$(kdel "$kind" "$ns" "$b"); then [ -z "$out" ] || log "grant $g: $out"; else log "ERROR deleting $kind $b"; rc=1; fi
      done
    else log "ERROR listing $kind for grant $g"; rc=1; fi
  else log "ERROR grant $g names a scope that is no longer declared: its binding cannot be located"; rc=1; fi
  out=$(kubectl -n "$CRED_NS" delete secret "pam-$g" --ignore-not-found 2>&1) || { log "ERROR deleting Secret pam-$g: $(head -c 200 <<<"$out")"; rc=1; }
  case "$out" in *deleted*) log "grant $g: $out";; esac
  return $rc
}

# sweep_orphans <"name uid" lines of the live grants>: deletes every binding (in every place a scope can bind) that carries the grant
# label but whose grant is gone or has another uid. This is the cleanup for a grant that is already deleted.
sweep_orphans() {
  local live="$1" kind ns b items
  while read -r kind ns; do
    [ -n "$kind" ] || continue
    if [ "$ns" = - ]; then items=$(kubectl get "$kind" -l "$LBL" -o json 2>/dev/null) || { log "ERROR listing $kind for the orphan sweep"; continue; }
    else items=$(kubectl -n "$ns" get "$kind" -l "$LBL" -o json 2>/dev/null) || { log "ERROR listing $kind in $ns for the orphan sweep"; continue; }; fi
    for b in $(jq -r --arg l "$LBL" --arg u "$LBLUID" --arg live "$live" '
        ($live|split("\n")|map(select(length>0)|split(" ")|{key:.[0],value:.[1]})|from_entries) as $m
        | .items[] | select($m[.metadata.labels[$l]] != (.metadata.labels[$u] // "-")) | .metadata.name' <<<"$items"); do
      log "orphan $kind $b: its grant is gone or has another uid, deleting"; kdel "$kind" "$ns" "$b" >/dev/null
    done
  done < <(jq -r '[.[]|if has("clusterRole") then "clusterrolebinding -" else "rolebinding \(.role.namespace)" end]|unique[]' "$SCOPES_FILE")
}

patch_status() { # patch_status <grant> <resourceVersion> <status json>
  kubectl patch "$G" "$1" --subresource=status --type=merge -p "$(jq -nc --arg rv "$2" --argjson s "$3" '{metadata:{resourceVersion:$rv},status:$s}')" >/dev/null
}

reconcile() {
  local g="$1" live phase uid rv scope sc dur d exp
  live=$(kubectl get "$G" "$g" -o json 2>/dev/null) || return 0   # live read; gone since the list
  phase=$(jq -r '.status.phase // ""' <<<"$live"); uid=$(jq -r .metadata.uid <<<"$live"); rv=$(jq -r .metadata.resourceVersion <<<"$live")
  scope=$(jq -r .spec.scope <<<"$live"); sc=$(scope_of "$scope")
  case "$phase" in
    "") patch_status "$g" "$rv" '{"phase":"Requested"}' && log "grant $g: Requested" ;;
    Approved)
      [ -n "$sc" ] || { log "ERROR grant $g: scope $scope is not declared"; return 0; }
      dur=$(jq -r '.spec.duration // "1h"' <<<"$live"); d=$(secs "$dur") || { log "ERROR grant $g: bad duration $dur"; return 0; }
      exp=$(( $(now) + d ))
      patch_status "$g" "$rv" "$(jq -nc --arg a "$(iso "$(now)")" --arg e "$(iso "$exp")" '{phase:"Active",approvedAt:$a,expiresAt:$e}')" \
        && log "grant $g: Active until $(iso "$exp") (approved by $(jq -r '.status.approvedBy' <<<"$live"))" ;;
    Active)
      exp=$(toepoch "$(jq -r '.status.expiresAt // ""' <<<"$live")")
      if [ -z "$exp" ] || [ "$(now)" -ge "$exp" ]; then
        if teardown "$g" "$sc"; then patch_status "$g" "$rv" '{"phase":"Expired"}' && log "grant $g: Expired, binding and Secret removed"; fi
      else
        [ -n "$sc" ] && ensure_binding "$g" "$uid" "$sc"
      fi ;;
    Revoked|Denied|Expired) teardown "$g" "$sc" || true ;;
  esac
}

pass() {
  local pairs names
  pairs=$(kubectl get "$G" -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.uid}{"\n"}{end}') || { log "ERROR listing grants"; return; }
  names=$(cut -d' ' -f1 <<<"$pairs")
  for g in $names; do reconcile "$g"; done
  sweep_orphans "$pairs"
}

log "break-glass controller started (interval ${INTERVAL}s, credentials namespace $CRED_NS)"
while :; do
  pass
  [ "${ONESHOT:-0}" = 1 ] && exit 0
  sleep "$INTERVAL"
done
