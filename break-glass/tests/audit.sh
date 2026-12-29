#!/usr/bin/env bash
# The audit records of the controller (files/controller.sh audit_pass, files/audit-records.jq) against canned grant lists, a fake kubectl that
# applies merge patches with the resourceVersion rule, and a fake curl (a script on PATH, because the controller runs curl under `timeout`).
#   usage: bash break-glass/tests/audit.sh        (needs bash 4+ and jq)
#   KEEP_SENT=<dir> keeps a copy of every OTLP request the fake collector received (the auditschema check reads them).
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export T
echo '[{"name":"view","clusterRole":"krateo-break-glass-view"},{"name":"cluster-admin","clusterRole":"cluster-admin","readsSecrets":true},{"name":"ops","role":{"namespace":"payments","name":"ops-admin"}},{"name":"ro","clusterRole":"some-reader","access":"view"}]' > "$T/scopes.json"
NAMES="$HERE/files/audit-names.json"
export READS_SECRETS_JQ="$HERE/files/reads-secrets.jq"
export CONTROLLER_LIB=1 GROUP_PREFIX=krateo:pam: SCOPES_FILE="$T/scopes.json" HEARTBEAT_FILE="$T/hb" CREDENTIALS_NS=creds
export AUDIT_ENDPOINT=http://collector.test:4318 AUDIT_NAMES="$NAMES" AUDIT_JQ="$HERE/files/audit-records.jq" AUDIT_DIR="$T/audit" \
       AUDIT_ACTOR=system:serviceaccount:krateo-system:break-glass-controller AUDIT_TIMEOUT=3
# shellcheck disable=SC1091
source "$HERE/files/controller.sh"
CALLS="$T/calls"; OUT="$T/out"; export CALLS
mkdir -p "$T/bin" "$T/sent"
cat > "$T/bin/curl" <<'SH'
#!/usr/bin/env bash
# the fake collector: keeps the body, answers as CURL_MODE says
out=""; m=""; url=""; data=""
while [ $# -gt 0 ]; do case "$1" in -o) out=$2; shift;; -m) m=$2; shift;; --data-binary) data=$2; shift;; -w|-H) shift;; http*) url=$1;; esac; shift; done
echo "curl -m $m $url" >> "$CALLS"
n=$(find "$T/sent" -name '*.json' | wc -l | tr -d ' '); f="$T/sent/$(printf %03d $((n + 1))).json"
case "$data" in @-) cat > "$f";; @*) cp "${data#@}" "$f";; *) printf %s "$data" > "$f";; esac
if [ -n "${KEEP_SENT:-}" ]; then k=$(( $(cat "$T/keepn" 2>/dev/null || echo 0) + 1 )); echo "$k" > "$T/keepn"; mkdir -p "$KEEP_SENT"; cp "$f" "$KEEP_SENT/$(printf %04d "$k").json"; fi
case "${CURL_MODE:-ok}" in
  ok) echo '{}' > "$out"; printf 200;;
  empty) : > "$out"; printf 200;;
  down) echo "curl: (7) Failed to connect to collector.test port 4318: Connection refused" >&2; exit 7;;
  slow) sleep 2; echo "curl: (28) Operation timed out" >&2; exit 28;;
  partial) echo '{"partialSuccess":{"rejectedLogRecords":"1","errorMessage":"bad record"}}' > "$out"; printf 200;;
  e500) echo 'internal error' > "$out"; printf 500;;
  html) echo '<html><body>proxy login</body></html>' > "$out"; printf 200;;
  array) echo '[]' > "$out"; printf 200;;
  psempty) echo '{"partialSuccess":{}}' > "$out"; printf 200;;
  rejzero) echo '{"partialSuccess":{"rejectedLogRecords":"0"}}' > "$out"; printf 200;;
  # rejects every record of the grant whose uid is REJECT_UID, accepts the rest
  rejuid) n=$(jq --arg u "${REJECT_UID:-}" '[.resourceLogs[].scopeLogs[].logRecords[] | select(any(.attributes[]; .key == "krateo.audit.object_ref.uid" and .value.stringValue == $u))] | length' "$f")
          if [ "$n" -gt 0 ]; then echo "{\"partialSuccess\":{\"rejectedLogRecords\":\"$n\",\"errorMessage\":\"bad record\"}}" > "$out"; else echo '{}' > "$out"; fi; printf 200;;
esac
SH
chmod +x "$T/bin/curl"; export PATH="$T/bin:$PATH"

kubectl() {
  echo "kubectl $*" >> "$CALLS"
  case "$*" in
    "get $G -o json") cat "$T/list.json";;
    "get $G -o jsonpath="*) jq -r '.items[] | "\(.metadata.name) \(.metadata.uid)"' "$T/list.json";;
    "get $G "*" -o json") jq -e --arg n "$3" '.items[] | select(.metadata.name == $n)' "$T/list.json" || { echo "Error from server (NotFound): grants \"$3\" not found" >&2; return 1; };;
    "patch $G "*) fake_patch "$@";;
    *"get $CRB -l "*" -o json") # BIND_LEFT="<grant> <uid>": a binding of that grant that is still there
       if [ -n "${BIND_LEFT:-}" ]; then jq -nc --arg g "${BIND_LEFT% *}" --arg u "${BIND_LEFT#* }" --arg l "$LBL" --arg lu "$LBLUID" '{items:[{metadata:{name:"pam-left",labels:{($l):$g,($lu):$u}},roleRef:{kind:"ClusterRole",name:"x"}}]}'
       else echo '{"items":[]}'; fi;;
    *"get $RB -A -l "*" -o json") echo '{"items":[]}';;
    *"delete secrets"*) [ -z "${SECRET_LEFT:-}" ] || echo 'secret "pam-left" deleted';;
    *) echo "kubectl $*" >> "$T/unexpected";;
  esac
}
# patch $G <name> --subresource=status --type=merge [-o json] -p <json>: a JSON merge patch of the status, refused with a Conflict when the patch
# names a resourceVersion that is not the stored one (the API server's rule); bumps the resourceVersion.
fake_patch() {
  local name=$3 p="" o=0 rv prv; shift 3
  while [ $# -gt 0 ]; do case "$1" in -p) p=$2; shift;; -o) o=1; shift;; esac; shift; done
  if [ -n "${CONFLICT_ONCE:-}" ] && [ ! -f "$T/conflicted" ]; then touch "$T/conflicted"; echo 'Error from server (Conflict): the object has been modified' >&2; return 1; fi
  case "$p" in *'"times"'*) [ "${STAMP_FAIL:-0}" = 0 ] || { echo 'Error from server (Conflict): the object has been modified' >&2; return 1; };; esac
  rv=$(jq -r --arg n "$name" '.items[] | select(.metadata.name == $n) | .metadata.resourceVersion' "$T/list.json")
  prv=$(jq -r '.metadata.resourceVersion // ""' <<<"$p")
  [ -z "$prv" ] || [ "$prv" = "$rv" ] || { echo 'Error from server (Conflict): the object has been modified; please apply your changes to the latest version' >&2; return 1; }
  jq --arg n "$name" --argjson p "$p" '
    def mp($q): if ($q | type) == "object" then (if type == "object" then . else {} end) as $b
                | reduce ($q | keys_unsorted[]) as $k ($b; if $q[$k] == null then del(.[$k]) else .[$k] = (.[$k] | mp($q[$k])) end) else $q end;
    .items |= map(if .metadata.name == $n then (.status = ((.status // {}) | mp($p.status))) | .metadata.resourceVersion = ((.metadata.resourceVersion | tonumber) + 1 | tostring) else . end)' \
    "$T/list.json" > "$T/l2" && mv "$T/l2" "$T/list.json"
  [ $o = 0 ] || jq --arg n "$name" '.items[] | select(.metadata.name == $n)' "$T/list.json"
}

FAILS=0; N=0
ok() { local label=$1; shift; N=$((N+1)); if "$@" >/dev/null 2>&1; then echo "PASS  $label"; else FAILS=$((FAILS+1)); echo "FAIL  $label"; fi; }
no() { local label=$1; shift; N=$((N+1)); if "$@" >/dev/null 2>&1; then FAILS=$((FAILS+1)); echo "FAIL  $label"; else echo "PASS  $label"; fi; }
has() { grep -qF -- "$1" "$2"; }
K() { jq -r --arg k "$1" '.keys[$k]' "$NAMES"; }
ACT() { jq -r --arg s "$1" '.actions[$s]' "$NAMES"; }
NOW=$(now)
ago() { iso $(( NOW - $1 )); }
# grant <name> <uid> <created seconds ago> <status json> [reason]
grant() { jq -nc --arg n "$1" --arg u "$2" --arg c "$(ago "$3")" --argjson st "$4" --arg r "${5:-SECRET-REASON-TEXT investigating the payroll outage}" --arg sc "${SCOPE:-view}" \
  '{metadata:{name:$n,uid:$u,resourceVersion:"1",creationTimestamp:$c},spec:{requester:"alice",reason:$r,scope:$sc,duration:"5m"},status:$st}'; }
setlist() { jq -s '{items: .}' > "$T/list.json"; }
reset() { rm -rf "$T/audit" "$T/conflicted"; rm -f "$T"/sent/*.json; : > "$CALLS"; AUDIT_UNSENT=0 AUDIT_NOTE="" AUDIT_FAILS=0 AUDIT_NEXT=0; AUDIT_RJ_NEXT=(); AUDIT_RJ_FAILS=(); }
# how many records of grant <uid> the collector received since the last reset (nsent, below: how many requests)
nrec_of() { sent | jq --arg u "$1" '[.[] | select(any(.attributes[]; .key == "krateo.audit.object_ref.uid" and .value.stringValue == $u))] | length'; }
run_audit() { audit_pass > "$OUT" 2>&1; }
sent() { local f; f=$(find "$T/sent" -name '*.json' | sort); [ -n "$f" ] || { echo '[]'; return; }; jq -s -c '[.[].resourceLogs[].scopeLogs[].logRecords[]]' $f; }
nsent() { find "$T/sent" -name '*.json' | wc -l | tr -d ' '; }
# rid <uid>: the request id the audit schema owner specified, computed independently of the controller (Python's hashlib)
rid() { python3 -I -c 'import hashlib,base64,sys; print(base64.urlsafe_b64encode(hashlib.sha256(("grant:" + sys.argv[1]).encode()).digest()[:16]).decode().rstrip("="))' "$1"; }
# rec <uid> <step>: the LAST sent record of that grant and step; a <attr key> of it
rec() { sent | jq -c --arg id "$(rid "$1")" --arg act "$(ACT "$2")" --arg k "$(K recordId)" --arg ka "$(K action)" \
  '[.[] | select(any(.attributes[]; .key == $k and .value.stringValue == $id) and any(.attributes[]; .key == $ka and .value.stringValue == $act))] | last // empty'; }
a() { jq -r --arg k "$(K "$1")" '[.attributes[] | select(.key == $k) | .value | (.stringValue // .intValue // .boolValue) | tostring] | first // "ABSENT"'; }
count_id() { sent | jq --arg id "$(rid "$1")" --arg act "$(ACT "$2")" --arg k "$(K recordId)" --arg ka "$(K action)" \
  '[.[] | select(any(.attributes[]; .key == $k and .value.stringValue == $id) and any(.attributes[]; .key == $ka and .value.stringValue == $act))] | length'; }
recorded() { jq -c --arg n "$1" '.items[] | select(.metadata.name == $n) | .status.audit.recorded // []' "$T/list.json"; }
stampof() { jq -r --arg n "$1" --arg s "$2" '.items[] | select(.metadata.name == $n) | .status.audit.times[$s] // ""' "$T/list.json"; }
eq() { [ "$1" = "$2" ]; }
ns_of() { echo "$(toepoch "$1")000000000"; }
line_of() { grep -n -- "$1" "$CALLS" | head -1 | cut -d: -f1; }
before() { local x y; x=$(line_of "$1"); y=$(line_of "$2"); [ -n "$x" ] && [ -n "$y" ] && [ "$x" -lt "$y" ]; }
mem() { echo "$1" > "$T/audit/memory.json"; }

echo "== a new grant: one record, its time is the grant's creation"
reset; grant g1 u1 5 '{"phase":"Requested"}' | setlist; run_audit
r=$(rec u1 requested)
ok "requested: a record is sent" test -n "$r"
ok "requested: its action is the configured one" eq "$(a action <<<"$r")" "$(ACT requested)"
ok "requested: the actor is the controller (class controller)" eq "$(a actor <<<"$r")/$(a actorClass <<<"$r")" "$AUDIT_ACTOR/controller"
ok "requested: the affected user is the requester" eq "$(a affectedUser <<<"$r")" alice
ok "requested: acted by the requester, source admission" eq "$(a actedBy <<<"$r")/$(a actedBySource <<<"$r")" alice/admission
ok "requested: the request id is SHA-256(grant:uid)[:16], base64url, no padding" eq "$(a recordId <<<"$r")" "$(rid u1)"
ok "the request id has the opaque id's shape" eval '[[ "$(a recordId <<<"$r")" =~ ^[A-Za-z0-9_-]{22}$ ]]'
ok "requested: the time is the creation time" eq "$(jq -r .timeUnixNano <<<"$r")" "$(ns_of "$(ago 5)")"
ok "requested: the time source is stored" eq "$(a timeSource <<<"$r")" stored
ok "requested: verb create, no subresource" eq "$(a verb <<<"$r")/$(a objectSubresource <<<"$r")" create/ABSENT
ok "requested: the object is the grant (name, uid, resource)" eq "$(a objectName <<<"$r")/$(a objectUID <<<"$r")/$(a objectResource <<<"$r")" g1/u1/grants
ok "requested: scope view (the chart's own role), no namespace (cluster-wide), the scope's name" eq "$(a scope <<<"$r")/$(a targetNamespace <<<"$r")/$(a scopeName <<<"$r")" view/ABSENT/view
ok "requested: stored, so timeUnixNano AND observedTimeUnixNano" eq "$(jq -r '(.timeUnixNano != null) and (.observedTimeUnixNano != null)' <<<"$r")" true
ok "requested: a justification was given" eq "$(a justificationGiven <<<"$r")" true
ok "requested: no not_before, no expires_at" eq "$(a notBefore <<<"$r")/$(a expiresAt <<<"$r")" ABSENT/ABSENT
ok "requested: event name and schema version" eq "$(jq -r .eventName <<<"$r")/$(a eventName <<<"$r")/$(a schemaVersion <<<"$r")" audit/audit/1
ok "the step is marked recorded on the grant" eq "$(recorded g1)" '["requested"]'
ok "the mark carries the resourceVersion that was listed" has '"resourceVersion":"1"},"status":{"audit":{"recorded":["requested"]}}' "$CALLS"
ok "nothing unsent" eq "$AUDIT_UNSENT" 0
ok "the request names the scope and the service" eq "$(jq -r '.resourceLogs[0].scopeLogs[0].scope.name + " " + .resourceLogs[0].resource.attributes[0].value.stringValue' "$T/sent/001.json")" "$(jq -r '.scope + " " + .serviceName' "$NAMES")"
ok "the send is bounded by AUDIT_TIMEOUT" has "curl -m 3 http://collector.test:4318/v1/logs" "$CALLS"
no "the reason's text is in no request" grep -rqF SECRET-REASON-TEXT "$T/sent"

echo "== the next pass: nothing is sent again"
: > "$CALLS"; rm -f "$T"/sent/*.json; run_audit
ok "a recorded step is not sent again" eq "$(nsent)" 0
no "no mark is written" has "patch" "$CALLS"

echo "== several steps between two passes (requested, approved, revoked seen at once), the revoke seen by this process"
reset; mkdir -p "$T/audit"
grant g2 u2 600 "$(jq -nc --arg a "$(ago 590)" --arg e "$(ago -10)" '{phase:"Revoked",approvedBy:"bob",approvedAt:$a,expiresAt:$e,revokedBy:"carol",audit:{recorded:["requested"]}}')" | setlist
mem "$(jq -nc --argjson t $((NOW - 15)) --argjson s $((NOW - 900)) '{since:$s, grants:{u2:{t:$t, steps:["requested","approved"]}}}')"
run_audit
st=$(stampof g2 revoked)
ok "the revoke's time is written on the grant" test -n "$st"
ok "it is written before any record is sent" before '"times"' "curl "
ok "the time write carries the resourceVersion listed" has '{"metadata":{"resourceVersion":"1"},"status":{"audit":{"times":{"revoked"' "$CALLS"
r=$(rec u2 revoked)
ok "revoked: sent, time = the written time" eq "$(jq -r .timeUnixNano <<<"$r")" "$(ns_of "$st")"
ok "revoked: time source observed" eq "$(a timeSource <<<"$r")" observed
ok "revoked: acted by carol, affected alice, the controller the actor" eq "$(a actedBy <<<"$r")/$(a affectedUser <<<"$r")/$(a actor <<<"$r")" "carol/alice/$AUDIT_ACTOR"
ok "revoked: not_before = approvedAt, expires_at = the grant's expiresAt, RFC 3339 text in UTC" eq "$(a notBefore <<<"$r")/$(a expiresAt <<<"$r")" "$(ago 590)/$(ago -10)"
ok "revoked: not_before is a string value" eq "$(jq -r --arg k "$(K notBefore)" '.attributes[] | select(.key == $k) | .value | keys[0]' <<<"$r")" stringValue
ok "revoked: observed, so timeUnixNano AND observedTimeUnixNano" eq "$(jq -r '(.timeUnixNano != null) and (.observedTimeUnixNano != null)' <<<"$r")" true
ok "revoked: the same request id as the grant's other steps" eq "$(a recordId <<<"$r")" "$(a recordId <<<"$(rec u2 approved)")"
ok "revoked: the status subresource is the object, verb patch" eq "$(a objectSubresource <<<"$r")/$(a verb <<<"$r")" status/patch
r=$(rec u2 approved)
ok "approved: sent, time = approvedAt (stored)" eq "$(jq -r .timeUnixNano <<<"$r")/$(a timeSource <<<"$r")" "$(ns_of "$(ago 590)")/stored"
ok "approved: acted by bob, affected alice, not_before and expires_at" eq "$(a actedBy <<<"$r")/$(a affectedUser <<<"$r")/$(a notBefore <<<"$r")/$(a expiresAt <<<"$r")" "bob/alice/$(ago 590)/$(ago -10)"
ok "requested was already recorded: not sent again" eq "$(count_id u2 requested)" 0
ok "all three steps are marked" eq "$(recorded g2)" '["approved","requested","revoked"]'

echo "== an upgrade: grants older than the controller's memory, decisions the grant does not time"
reset
{ grant g3 u3 259200 "$(jq -nc --arg a "$(ago 259000)" --arg e "$(ago 255400)" '{phase:"Revoked",approvedBy:"bob",approvedAt:$a,expiresAt:$e,revokedBy:"carol"}')"
  grant g4 u4 172800 '{"phase":"Denied","deniedBy":"dave"}'
  grant g5 u5 86400 "$(jq -nc --arg a "$(ago 86000)" --arg e "$(ago 82400)" '{phase:"Expired",approvedBy:"bob",approvedAt:$a,expiresAt:$e}')"
  grant g6 u6 86400 "$(jq -nc --arg a "$(ago 86000)" --arg e "$(ago 82400)" '{phase:"Expired",approvedBy:"bob",approvedAt:$a,expiresAt:$e,reason:"ScopeRemoved: the scope view is no longer declared"}')"
} | setlist
run_audit
no "no time is written for a decision of the past" has '"times"' "$CALLS"
r=$(rec u3 revoked)
ok "an old revoke: sent with no time and time source unknown" eq "$(jq -r '.timeUnixNano // "none"' <<<"$r")/$(a timeSource <<<"$r")" none/unknown
ok "unknown: no timeUnixNano, but observedTimeUnixNano (never a row in 1970)" eq "$(jq -r '(.timeUnixNano == null) and (.observedTimeUnixNano != null)' <<<"$r")" true
r=$(rec u4 denied)
ok "an old denial: sent with no time, acted by dave" eq "$(jq -r '.timeUnixNano // "none"' <<<"$r")/$(a timeSource <<<"$r")/$(a actedBy <<<"$r")" none/unknown/dave
ok "a denial: no not_before, no expires_at" eq "$(a notBefore <<<"$r")/$(a expiresAt <<<"$r")" ABSENT/ABSENT
r=$(rec u5 expired)
ok "an old end at the due time: no time (expiresAt says when it was due, not when access ended), source unknown" eq "$(jq -r '.timeUnixNano // "none"' <<<"$r")/$(a timeSource <<<"$r")" none/unknown
ok "an old end still carries expires_at (and not_before)" eq "$(a expiresAt <<<"$r")/$(a notBefore <<<"$r")" "$(ago 82400)/$(ago 86000)"
ok "an end: the actor is the controller, class controller" eq "$(a actor <<<"$r")/$(a actorClass <<<"$r")" "$AUDIT_ACTOR/controller"
ok "an end: nobody acted (no acted_by, no source), the requester is affected" eq "$(a actedBy <<<"$r")/$(a actedBySource <<<"$r")/$(a affectedUser <<<"$r")" ABSENT/ABSENT/alice
r=$(rec u6 revoked)
ok "an old early end (a scope reason): written as a revoke by the program, no time" eq "$(jq -r '.timeUnixNano // "none"' <<<"$r")/$(a timeSource <<<"$r")" none/unknown
ok "an end for ScopeRemoved: neither scope nor target_namespace, the scope's name stays" eq "$(a scope <<<"$r")/$(a targetNamespace <<<"$r")/$(a scopeName <<<"$r")" ABSENT/ABSENT/view
ok "old grants: requested and approved carry their stored times" eq "$(jq -r .timeUnixNano <<<"$(rec u3 requested)")/$(jq -r .timeUnixNano <<<"$(rec u3 approved)")" "$(ns_of "$(ago 259200)")/$(ns_of "$(ago 259000)")"
ok "no record carries today's time as its event time" eq "$(sent | jq --arg lo "$((NOW - 60))000000000" '[.[] | select(.timeUnixNano != null and (.timeUnixNano | tonumber) >= ($lo | tonumber))] | length')" 0

echo "== a decision the controller can bound: a new grant, a known grant, and one seen too long ago"
reset; mkdir -p "$T/audit"
{ grant g7 u7 10 '{"phase":"Denied","deniedBy":"dave"}'
  grant g8 u8 1000 "$(jq -nc --arg a "$(ago 900)" --arg e "$(ago -900)" '{phase:"Revoked",approvedBy:"bob",approvedAt:$a,expiresAt:$e,revokedBy:"carol"}')"
} | setlist
mem "$(jq -nc --argjson s $((NOW - 30)) --argjson t $((NOW - 500)) '{since:$s, grants:{u8:{t:$t, steps:["requested","approved"]}}}')"
run_audit
ok "created after the controller's first pass, denied since: the denial's time is written" test -n "$(stampof g7 denied)"
ok "its record carries it, source observed" eq "$(a timeSource <<<"$(rec u7 denied)")" observed
ok "last read 500s ago (over observeWithin): no time written" eq "$(stampof g8 revoked)" ""
ok "its record has no time, source unknown" eq "$(a timeSource <<<"$(rec u8 revoked)")/$(jq -r '.timeUnixNano // "none"' <<<"$(rec u8 revoked)")" unknown/none

echo "== a time that cannot be written: no record of that step this pass, the next pass writes it"
reset; mkdir -p "$T/audit"
grant g9 u9 100 "$(jq -nc --arg a "$(ago 90)" --arg e "$(ago -200)" '{phase:"Revoked",approvedBy:"bob",approvedAt:$a,expiresAt:$e,revokedBy:"carol",audit:{recorded:["requested","approved"]}}')" | setlist
mem "$(jq -nc --argjson s $((NOW - 900)) --argjson t $((NOW - 15)) '{since:$s, grants:{u9:{t:$t, steps:["requested","approved"]}}}')"
STAMP_FAIL=1 run_audit
ok "the failed write is logged" has "could not be written" "$OUT"
ok "no record of the revoke is sent" eq "$(count_id u9 revoked)" 0
ok "the revoke counts as unsent? (no: it has no record yet, it waits for its time)" eq "$AUDIT_UNSENT" 0
run_audit
ok "next pass: the time is written (the memory kept the earlier read)" test -n "$(stampof g9 revoked)"
ok "next pass: the revoke is sent, observed" eq "$(a timeSource <<<"$(rec u9 revoked)")" observed

echo "== the collector is down: nothing is marked, the count is visible, the same records go later"
reset; mkdir -p "$T/audit"
mem "$(jq -nc --argjson s $((NOW - 900)) --argjson t $((NOW - 15)) '{since:$s, grants:{u10:{t:$t, steps:["requested","approved"]}}}')"
grant g10 u10 100 "$(jq -nc --arg a "$(ago 90)" --arg e "$(ago -200)" '{phase:"Revoked",approvedBy:"bob",approvedAt:$a,expiresAt:$e,revokedBy:"carol"}')" | setlist
CURL_MODE=down run_audit
ok "down: the time of the revoke is still written (it keeps the moment it was seen)" test -n "$(stampof g10 revoked)"
ok "down: nothing is marked" eq "$(recorded g10)" '[]'
ok "down: three records unsent" eq "$AUDIT_UNSENT" 3
ok "down: an ERROR names the collector and the reason" has "did not accept 3 record(s): no answer accepted (curl rc=7" "$OUT"
has "did not accept 3 record(s): no answer accepted (curl rc=7" "$OUT" || { echo "      the pass said:"; sed 's/^/      /' "$OUT"; }
first=$(rec u10 revoked)
CURL_MODE=down run_audit
no "down again: the ERROR is not repeated every pass" has "did not accept" "$OUT"
ok "down again: still three unsent" eq "$AUDIT_UNSENT" 3
ok "two failures in a row: the next send waits (back-off INTERVAL)" eq "$(( AUDIT_NEXT - $(now) > INTERVAL - 3 ))" 1
n0=$(nsent); run_audit
ok "back-off: the next pass sends nothing, even with the collector back" eq "$(nsent)" "$n0"
ok "back-off: still three unsent" eq "$AUDIT_UNSENT" 3
AUDIT_NEXT=0   # the back-off has run out
run_audit
ok "back: the collector accepts, it is said once" has "the collector accepts records" "$OUT"
ok "back: all three marked" eq "$(recorded g10)" '["approved","requested","revoked"]'
ok "back: none unsent" eq "$AUDIT_UNSENT" 0
again=$(rec u10 revoked)
ok "the repeat has the same id and the same event time as the first attempt" eq "$(a recordId <<<"$again") $(jq -r .timeUnixNano <<<"$again")" "$(a recordId <<<"$first") $(jq -r .timeUnixNano <<<"$first")"
ok "the repeat's attributes are the first attempt's" eq "$(jq -c .attributes <<<"$again")" "$(jq -c .attributes <<<"$first")"

for mode in partial e500 slow empty html array; do
  reset; grant g11 u11 5 '{"phase":"Requested"}' | setlist; CURL_MODE=$mode run_audit
  ok "$mode: not marked, counted unsent" eq "$(recorded g11) $AUDIT_UNSENT" '[] 1'
done
ok "an answer that is not OTLP is named as such" has "HTTP 200 without an OTLP answer" "$OUT"
for mode in ok psempty rejzero; do
  reset; grant g11 u11 5 '{"phase":"Requested"}' | setlist; CURL_MODE=$mode run_audit
  ok "$mode ({} / {\"partialSuccess\":{}} / rejectedLogRecords \"0\"): accepted" eq "$(recorded g11)" '["requested"]'
done

echo "== one grant whose records the collector always rejects: split once, then sent alone, the others never again"
reset; { grant ga ua 30 '{"phase":"Requested"}'; grant gb ub 20 '{"phase":"Requested"}'; grant gc uc 10 '{"phase":"Requested"}'; } | setlist
REJECT_UID=ub CURL_MODE=rejuid run_audit
ok "the two good grants are marked, the bad one is not" eq "$(recorded ga) $(recorded gb) $(recorded gc)" '["requested"] [] ["requested"]'
ok "one request for the chunk, then one per grant: 4 requests" eq "$(nsent)" 4
ok "each good grant reached the collector twice (the chunk, then alone), not more" eq "$(nrec_of ua) $(nrec_of uc)" "2 2"
ok "the rejection is named" has "ERROR grant gb: the collector rejects its records" "$OUT"
ok "only the bad one is unsent" eq "$AUDIT_UNSENT" 1
rm -f "$T"/sent/*.json; grant gd ud 5 '{"phase":"Requested"}' | jq -s --slurpfile l "$T/list.json" '{items: ($l[0].items + .)}' > "$T/l2" && mv "$T/l2" "$T/list.json"
REJECT_UID=ub CURL_MODE=rejuid run_audit
ok "next pass: the new grant is sent and marked" eq "$(recorded gd)" '["requested"]'
ok "next pass: the bad grant waits for its own back-off (not sent), the good ones are not sent again" eq "$(nrec_of ub) $(nrec_of ua) $(nrec_of uc)" "0 0 0"
ok "next pass: one request in all" eq "$(nsent)" 1
rm -f "$T"/sent/*.json; AUDIT_RJ_NEXT[ub]=0; REJECT_UID=ub CURL_MODE=rejuid run_audit
ok "its back-off over: the bad grant is sent alone, once" eq "$(nsent) $(nrec_of ub)" "1 1"
ok "a second rejection doubles its wait" eq "$(( AUDIT_RJ_NEXT[ub] - $(now) > 2 * INTERVAL - 3 ))" 1
ok "a rejected grant alone does not put the collector in back-off" eq "$AUDIT_NEXT" 0
rm -f "$T"/sent/*.json; AUDIT_RJ_NEXT[ub]=0; REJECT_UID="" CURL_MODE=rejuid run_audit
ok "once the collector takes it, it is marked and leaves the rejected set" eq "$(recorded gb) ${AUDIT_RJ_NEXT[ub]:-none}" '["requested"] none'

echo "== the back-off doubles, up to AUDIT_BACKOFF_MAX, and ends at the first success"
ok "after 1, 2, 3, 4, 8 failures: 0, I, 2I, 4I, at most the maximum" eq "$(audit_backoff 1) $(audit_backoff 2) $(audit_backoff 3) $(audit_backoff 4) $(audit_backoff 8)" "0 $INTERVAL $((2 * INTERVAL)) $((4 * INTERVAL)) $AUDIT_BACKOFF_MAX"
reset; grant g11 u11 5 '{"phase":"Requested"}' | setlist
for k in 1 2 3; do AUDIT_NEXT=0; CURL_MODE=e500 run_audit; done
ok "three failures in a row: the wait is 2 x INTERVAL" eq "$(( AUDIT_NEXT - $(now) > 2 * INTERVAL - 3 ))" 1
AUDIT_NEXT=0; run_audit
ok "the first success: marked, no back-off any more" eq "$(recorded g11) $AUDIT_FAILS $AUDIT_NEXT" '["requested"] 0 0'

echo "== a mark that meets a conflict: read again, union, written"
reset; grant g12 u12 5 '{"phase":"Requested"}' | setlist; CONFLICT_ONCE=1 run_audit
ok "after one conflict the step is marked" eq "$(recorded g12)" '["requested"]'
ok "the grant was read again by name" has "kubectl get $G g12 -o json" "$CALLS"

echo "== the requester revokes their own grant"
reset; mkdir -p "$T/audit"
grant g13 u13 700 "$(jq -nc --arg a "$(ago 690)" --arg e "$(ago -10)" '{phase:"Revoked",approvedBy:"bob",approvedAt:$a,expiresAt:$e,revokedBy:"alice",audit:{recorded:["requested","approved"],times:{revoked:"'"$(ago 20)"'"}}}')" | setlist
run_audit; r=$(rec u13 revoked)
ok "self-revoke: acted by alice, affected alice (the actor is the controller)" eq "$(a actedBy <<<"$r")/$(a affectedUser <<<"$r")/$(a actor <<<"$r")" "alice/alice/$AUDIT_ACTOR"
ok "a time already on the grant is used as written" eq "$(jq -r .timeUnixNano <<<"$r")" "$(ns_of "$(ago 20)")"

echo "== scopes: a target namespace, a declared access, a scope no longer declared"
reset; { SCOPE=ops grant g14 u14 5 '{"phase":"Requested"}'; SCOPE=ro grant g15 u15 5 '{"phase":"Requested"}'; SCOPE=cluster-admin grant g16 u16 5 '{"phase":"Requested"}'; SCOPE=gone grant g17 u17 5 '{"phase":"Requested"}'; } | setlist; run_audit
ok "a Role scope: its target namespace, scope change" eq "$(a targetNamespace <<<"$(rec u14 requested)")/$(a scope <<<"$(rec u14 requested)")" payments/change
ok "a declared access: view" eq "$(a scope <<<"$(rec u15 requested)")" view
ok "cluster-admin: change" eq "$(a scope <<<"$(rec u16 requested)")" change
ok "a scope no longer declared: no scope, no namespace (never a guess), its name stays" eq "$(a scope <<<"$(rec u17 requested)")/$(a targetNamespace <<<"$(rec u17 requested)")/$(a scopeName <<<"$(rec u17 requested)")" ABSENT/ABSENT/gone
reset; SCOPE=ops grant g20 u20 300 "$(jq -nc --arg a "$(ago 290)" --arg e "$(ago -10)" '{phase:"Expired",approvedBy:"bob",approvedAt:$a,expiresAt:$e,reason:"ScopeChanged: the role of scope ops changed",audit:{times:{expired:"'"$(ago 5)"'"}}}')" | setlist; run_audit
r=$(rec u20 revoked)
ok "an end for ScopeChanged: neither scope nor target_namespace (the values describe another role now)" eq "$(a scope <<<"$r")/$(a targetNamespace <<<"$r")/$(a scopeName <<<"$r")" ABSENT/ABSENT/ops
ok "every record: scope_name on all; target_namespace never without scope" eq "$(sent | jq --arg s "$(K scope)" --arg t "$(K targetNamespace)" --arg n "$(K scopeName)" '[.[] | [.attributes[].key] | select((index($n) == null) or ((index($t) != null) and (index($s) == null)))] | length')" 0
jq '.keys.scopeName = null' "$NAMES" > "$T/names-off.json"
# (this case and the next one send records that the audit library's check must refuse on purpose: KEEP_SENT is unset for them, so tests/audit-schema.sh does not see them)
reset; grant g21 u21 5 '{"phase":"Requested"}' | setlist; KEEP_SENT= AUDIT_NAMES="$T/names-off.json" run_audit; r=$(rec u21 requested)
ok "scope_name set to null in the names file: left off, no attribute without a key" eq "$(jq -r '[.attributes[] | select(.key == null or .key == "krateo.audit.grant.scope_name")] | length' <<<"$r")/$(a scope <<<"$r")" 0/view

echo "== a step with no name on the grant (the policy was not in force): no acted_by, never a guess, the gap marked"
reset; { grant g18 u18 172800 '{"phase":"Denied"}'; grant g22 u22 172800 '{"phase":"Revoked"}'; } | setlist; run_audit
r=$(rec u18 denied)
ok "a denial with no name: no acted_by, no source, the marker acted_by_name" eq "$(a actedBy <<<"$r")/$(a actedBySource <<<"$r")/$(a incomplete <<<"$r")" ABSENT/ABSENT/acted_by_name
r=$(rec u22 revoked)
ok "a revoke with no name: the action is grant.revoke, no acted_by, the marker acted_by_name" eq "$(a action <<<"$r")/$(a actedBy <<<"$r")/$(a incomplete <<<"$r")" grant.revoke/ABSENT/acted_by_name
r=$(rec u22 requested)
ok "a request is named by its requester: no marker" eq "$(a actedBy <<<"$r")/$(a incomplete <<<"$r")" alice/ABSENT
echo "== who ended it: time ran out (grant.expire, no name, no marker); the controller itself, early (grant.revoke, no name, no marker, the program key); a person (grant.revoke, the name)"
reset; mkdir -p "$T/audit"
{ grant g24 u24 600 "$(jq -nc --arg a "$(ago 590)" --arg e "$(ago -10)" '{phase:"Expired",approvedBy:"bob",approvedAt:$a,expiresAt:$e,audit:{times:{expired:"'"$(ago 5)"'"}}}')"
  grant g25 u25 600 "$(jq -nc --arg a "$(ago 590)" --arg e "$(ago -10)" '{phase:"Expired",approvedBy:"bob",approvedAt:$a,expiresAt:$e,reason:"ScopeRoleMissing: the role of the scope is gone",audit:{times:{expired:"'"$(ago 5)"'"}}}')"
  grant g26 u26 600 "$(jq -nc --arg a "$(ago 590)" --arg e "$(ago -10)" '{phase:"Revoked",approvedBy:"bob",approvedAt:$a,expiresAt:$e,revokedBy:"carol",audit:{times:{revoked:"'"$(ago 5)"'"}}}')"
} | setlist; run_audit
r=$(rec u24 expired)
ok "time ran out: grant.expire, no acted_by, no marker" eq "$(a action <<<"$r")/$(a actedBy <<<"$r")/$(a incomplete <<<"$r")" grant.expire/ABSENT/ABSENT
r=$(rec u25 revoked)
ok "the controller ended it early: grant.revoke, no acted_by, no marker" eq "$(a action <<<"$r")/$(a actedBy <<<"$r")/$(a actedBySource <<<"$r")/$(a incomplete <<<"$r")" grant.revoke/ABSENT/ABSENT/ABSENT
ok "the controller ended it early: no grant.expire record for it" eq "$(count_id u25 expired)" 0
ok "the controller ended it early: the record says the program did it, a boolean true" eq "$(jq -c --arg k "$(K actedByProgram)" '[.attributes[] | select(.key == $k) | .value]' <<<"$r")" '[{"boolValue":true}]'
ok "time ran out and a person's revoke: no program key" eq "$(a actedByProgram <<<"$(rec u24 expired)")/$(a actedByProgram <<<"$(rec u26 revoked)")" ABSENT/ABSENT
r=$(rec u26 revoked)
ok "a person revoked it: grant.revoke, the name, no marker" eq "$(a action <<<"$r")/$(a actedBy <<<"$r")/$(a incomplete <<<"$r")" grant.revoke/carol/ABSENT
echo "== the program's end is recorded only once the access is read back as gone"
early() { grant g27 u27 600 "$(jq -nc --arg a "$(ago 590)" --arg e "$(ago -10)" '{phase:"Expired",approvedBy:"bob",approvedAt:$a,expiresAt:$e,reason:"ScopeRoleMissing: the role of the scope is gone",audit:{times:{expired:"'"$(ago 5)"'"}}}')" | setlist; }
for left in "BIND_LEFT=g27 u27" "SECRET_LEFT=1"; do
  reset; early; export "${left?}"; run_audit
  ok "$left: the other steps are sent, the end is not" eq "$(count_id u27 requested)/$(count_id u27 approved)/$(count_id u27 revoked)" 1/1/0
  ok "$left: it counts as unsent and is not marked" eq "$AUDIT_UNSENT $(recorded g27)" '1 ["approved","requested"]'
  ok "$left: the log says why" has "ERROR audit: grant g27: its access is not confirmed as removed" "$OUT"
  unset BIND_LEFT SECRET_LEFT; rm -f "$T"/sent/*.json; run_audit
  ok "$left, then gone: the end is sent and marked" eq "$(count_id u27 revoked) $AUDIT_UNSENT $(recorded g27)" '1 0 ["approved","expired","requested"]'
done
reset; early; export BIND_LEFT="g27 another-uid"; run_audit; unset BIND_LEFT
ok "a binding of another grant of the same name does not hold it" eq "$(count_id u27 revoked)" 1
reset; early; export SECRET_LEFT=1; run_audit; echo '{"items":[]}' > "$T/list.json"; rm -f "$T"/sent/*.json; run_audit
ok "the grant is deleted while its end waits: still held, still counted" eq "$(count_id u27 revoked) $AUDIT_UNSENT" "0 1"
unset SECRET_LEFT; rm -f "$T"/sent/*.json; run_audit
ok "then gone: sent from the controller's copy" eq "$(count_id u27 revoked) $AUDIT_UNSENT" "1 0"

reset; export SECRET_LEFT=1
grant a.b u28 600 "$(jq -nc --arg a "$(ago 590)" --arg e "$(ago -10)" '{phase:"Expired",approvedBy:"bob",approvedAt:$a,expiresAt:$e,reason:"ScopeRoleMissing: the role of the scope is gone",audit:{times:{expired:"'"$(ago 5)"'"}}}')" | setlist; run_audit
grant a-b u29 600 '{"phase":"Requested"}' | setlist; rm -f "$T"/sent/*.json; run_audit
ok "a.b is deleted, a-b lives, a.b's Secret is still there: held (a name is not a pattern)" eq "$(count_id u28 revoked) $AUDIT_UNSENT" "0 1"
unset SECRET_LEFT; rm -f "$T"/sent/*.json; run_audit
ok "then gone: sent" eq "$(count_id u28 revoked) $AUDIT_UNSENT" "1 0"

echo "== the controller's own name missing (a broken install): user.name absent, the gap marked"
reset; grant g19 u19 5 '{"phase":"Requested"}' | setlist; SAVED_ACTOR=$AUDIT_ACTOR; AUDIT_ACTOR=""; run_audit
ok "no actor: nothing is sent" eq "$(nsent)" 0
ok "no actor: the ERROR says why" has "ERROR audit: AUDIT_ACTOR (the controller's own username) is empty: no record is sent" "$OUT"
PH_ACTIVE=0; pass > "$OUT" 2>&1; AUDIT_ACTOR=$SAVED_ACTOR; AUDIT_BROKEN=""
ok "no actor: the pass line says the records are not sent, and why" has "audit records not sent: AUDIT_ACTOR (the controller's own username) is empty" "$OUT"

echo "== bounds: grants per pass (newest first), records per request"
reset; { grant ga ua 30 '{"phase":"Requested"}'; grant gb ub 20 '{"phase":"Requested"}'; grant gc uc 10 '{"phase":"Requested"}'; } | setlist
AUDIT_MAX_GRANTS=2 run_audit
ok "two grants per pass: the two newest are marked" eq "$(recorded gc) $(recorded gb) $(recorded ga)" '["requested"] ["requested"] []'
ok "the third is counted unsent" eq "$AUDIT_UNSENT" 1
AUDIT_MAX_GRANTS=2 run_audit
ok "the next pass takes it" eq "$(recorded ga) $AUDIT_UNSENT" '["requested"] 0'
reset; { grant gd ud 300 "$(jq -nc --arg a "$(ago 290)" --arg e "$(ago 10)" '{phase:"Expired",approvedBy:"bob",approvedAt:$a,expiresAt:$e}')"; grant ge ue 300 "$(jq -nc --arg a "$(ago 290)" --arg e "$(ago 10)" '{phase:"Expired",approvedBy:"bob",approvedAt:$a,expiresAt:$e}')"; } | setlist
AUDIT_MAX_RECORDS=5 run_audit
ok "6 records, at most 5 per request: two requests, a grant's three records together" eq "$(nsent) $(jq '[.resourceLogs[].scopeLogs[].logRecords[]] | length' "$T/sent/001.json")" "2 3"
reset; { grant gd ud 300 "$(jq -nc --arg a "$(ago 290)" --arg e "$(ago 10)" '{phase:"Expired",approvedBy:"bob",approvedAt:$a,expiresAt:$e}')"; grant ge ue 300 "$(jq -nc --arg a "$(ago 290)" --arg e "$(ago 10)" '{phase:"Expired",approvedBy:"bob",approvedAt:$a,expiresAt:$e}')"; } | setlist
AUDIT_MAX_RECORDS=5 CURL_MODE=slow run_audit
ok "a failed send ends the pass's sends: one attempt, not two (one wait per pass)" eq "$(nsent) $AUDIT_UNSENT" "1 6"

echo "== a grant deleted before its records were accepted: sent from the controller's copy"
reset; grant gx ux 5 '{"phase":"Requested"}' | setlist; CURL_MODE=down run_audit
echo '{"items":[]}' > "$T/list.json"; rm -f "$T"/sent/*.json; run_audit
ok "the deletion is logged" has "ERROR grant gx (ux) is gone with 1 step(s) not yet recorded" "$OUT"
ok "its record is sent" eq "$(count_id ux requested)" 1
ok "and then nothing is unsent" eq "$AUDIT_UNSENT" 0
rm -f "$T"/sent/*.json; run_audit
ok "it is not sent again once accepted" eq "$(nsent)" 0

echo "== the end the controller writes carries its time; off, nothing does"
ok "with_end adds audit.times.expired" eq "$(with_end '{"phase":"Expired"}' | jq -r '.audit.times.expired | test("^[0-9-]+T[0-9:]+Z$")')" true
SAVED_ENDPOINT=$AUDIT_ENDPOINT; AUDIT_ENDPOINT=""; ok "off: with_end leaves the status as it was" eq "$(with_end '{"phase":"Expired"}')" '{"phase":"Expired"}'; AUDIT_ENDPOINT=$SAVED_ENDPOINT

echo "== a whole pass: the records come after every revocation and expiry, and a slow collector does not hold them"
reset; mkdir -p "$T/audit"
grant gz uz 300 "$(jq -nc --arg a "$(ago 290)" --arg e "$(ago 5)" '{phase:"Active",approvedBy:"bob",approvedAt:$a,expiresAt:$e,audit:{recorded:["requested"]}}')" | setlist
PH_ACTIVE=0; CURL_MODE=slow pass > "$OUT" 2>&1
ok "the expiry is written before any send" before '"phase":"Expired"' "curl "
ok "the expiry carries the end's time in the same write" grep -q '"phase":"Expired","audit":{"times":{"expired"' "$CALLS"
ok "the expired step is sent in the same pass, from the time written" eq "$(jq -r .timeUnixNano <<<"$(rec uz expired)")" "$(ns_of "$(stampof gz expired)")"
ok "the summary line shows the unsent count (approved, pending from before, and expired)" grep -q "1 grants, 0 active, 0 bound, 0 errors, 2 audit records unsent" "$OUT"
reset; grant gz uz 300 "$(jq -nc --arg a "$(ago 290)" --arg e "$(ago 5)" '{phase:"Active",approvedBy:"bob",approvedAt:$a,expiresAt:$e}')" | setlist
SAVED_ENDPOINT=$AUDIT_ENDPOINT; AUDIT_ENDPOINT=""; pass > "$OUT" 2>&1
ok "off: the expiry is written as before, no audit field" grep -q '"status":{"phase":"Expired"}}' "$CALLS"
no "off: no full list of the grants (the records' read), no send" grep -q "^curl \|get $G -o json\$" "$CALLS"
no "off: the summary has no audit count" grep -q "audit" "$OUT"
AUDIT_ENDPOINT=$SAVED_ENDPOINT

echo "== the table of steps (names file, steps): what the controller marks, and what the grant policy asks for before a deletion"
# marks <phase> <approvedBy>: the steps the controller has marked on a grant in that state once the collector took everything
marks() { reset; jq -nc --arg p "$1" --arg b "$2" '{phase:$p} + (if $b != "" then {approvedBy:$b} else {} end)' > "$T/st"; grant gs us 5 "$(cat "$T/st")" | setlist; run_audit; recorded gs; }
ok "Requested: requested" eq "$(marks Requested "")" '["requested"]'
ok "Active: requested, approved" eq "$(marks Active bob)" '["approved","requested"]'
ok "Denied: requested, denied" eq "$(marks Denied "")" '["denied","requested"]'
ok "Revoked: requested, approved, revoked" eq "$(marks Revoked bob)" '["approved","requested","revoked"]'
ok "Expired: requested, approved, expired" eq "$(marks Expired bob)" '["approved","expired","requested"]'
crd_list() { sed -n "s/^ *enum: \\[\\($1.*\\)\\]\$/\\1/p" "$HERE/templates/crd.yaml" | tr -d ' ' | tr ',' '\n' | sort; }
ok "every step of the table is one the Grant's definition lets the controller mark" eq "$(jq -r '.steps | (.always + [.byField[]] + [.byPhase[]])[]' "$NAMES" | sort)" "$(crd_list requested)"
ok "every phase but Requested, Approved and Active ends a grant" eq "$(jq -r '.steps.byPhase | keys[]' "$NAMES" | sort)" "$(crd_list Requested | grep -vxE 'Requested|Approved|Active')"

[ ! -f "$T/unexpected" ] || { echo "unexpected kubectl calls:"; sed 's/^/      /' "$T/unexpected"; FAILS=$((FAILS+1)); }
echo; echo "$N checks, $FAILS failed"; [ "$FAILS" = 0 ]
