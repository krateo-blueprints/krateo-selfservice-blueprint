#!/usr/bin/env bash
# The audit records of the controller against the audit library's own check, not only against this chart's own expectations.
#
#   usage: bash break-glass/tests/audit-schema.sh      (needs bash 4+, jq, go; reads the network once, for `go install`)
#
# Runs tests/audit.sh with KEEP_SENT, which keeps every OTLP request its fake collector received, then feeds each one to
# `auditschema check -writer controller` (github.com/krateo-platformops/audit, the version in AUDIT_VERSION below): the library's own
# audit.CheckRecord, the check a Go writer's tests use. Passes only when
#   1. every record sent, for every step the controller writes, passes the check (exit 0 and no violation line), with ONE exception,
#      in accepted() below: a grant.deny or grant.revoke whose person is not known and that says so with the marker. The library reports
#      a marked gap as "krateo.audit.acted_by.name: incomplete" and its command exits 1 on it;
#   2. all five steps were really checked: request, approval, denial, withdrawal (revoke) and end (expiry);
#   3. planted broken records FAIL the same check, so a pass above means something.
# One case of the suite sends a record that this check must refuse, on purpose, and tests/audit.sh does not keep it for it: a names file with
# scope_name switched off (a record without a key the library requires on every grant step). It is listed in the output below so that nobody
# reads "all passed" as "all of the suite's records". A step with no name (a denial, a revoke) carries the marker acted_by_name and no name;
# the end that ran out of time (grant.expire) has neither; the controller's own early end is a grant.revoke with neither, and says so with the
# boolean krateo.audit.acted_by.program. Each grant.revoke has exactly one of the three.
# A violation line names a key and a reason, never a value, so printing it leaks nothing.
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
AUDIT_VERSION=${AUDIT_VERSION:-v0.35.0-rc.3}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fails=$((fails+1)); }

command -v jq >/dev/null && command -v go >/dev/null || { echo "need jq and go"; exit 2; }
GOBIN="$T/bin" go install "github.com/krateo-platformops/audit/cmd/auditschema@${AUDIT_VERSION}" 2> "$T/go.err" \
  || { echo "cannot install auditschema ${AUDIT_VERSION}:"; sed -n 1,5p "$T/go.err"; exit 2; }
CHECK="$T/bin/auditschema"
echo "auditschema ${AUDIT_VERSION}"

KEEP_SENT="$T/sent" bash "$HERE/tests/audit.sh" > "$T/audit.out" 2>&1 \
  || { echo "tests/audit.sh itself failed:"; tail -5 "$T/audit.out"; exit 2; }
echo "not checked, on purpose: scope_name switched off in the names file (see the header of this script)"
n=$(find "$T/sent" -name '*.json' | wc -l | tr -d ' ')
[ "$n" -gt 0 ] && ok "$n OTLP requests kept from tests/audit.sh" || { bad "no OTLP request was kept"; exit 1; }

action_key=$(jq -r '.keys.action' "$HERE/files/audit-names.json")
outcome_key=$(jq -r '.keys.outcome' "$HERE/files/audit-names.json")
inc_key=$(jq -r '.keys.incomplete' "$HERE/files/audit-names.json"); by_key=$(jq -r '.keys.actedBy' "$HERE/files/audit-names.json")
marker=$(jq -r '.markers.actedByName' "$HERE/files/audit-names.json"); program_key=$(jq -r '.keys.actedByProgram' "$HERE/files/audit-names.json")
denied=$(jq -r '.actions.denied' "$HERE/files/audit-names.json"); revoked=$(jq -r '.actions.revoked' "$HERE/files/audit-names.json")

# accepted <OTLP request>: runs the check; 0 when the request passes. Sets out, rc and tolerated (records let through).
# The only finding let through is "<by_key>: incomplete" on a grant.deny or grant.revoke that carries the marker; any other line of the
# command's output refuses the whole request. Delete this exception when auditschema has its own switch for marked gaps.
accepted() {
  local line i
  tolerated=0
  out=$("$CHECK" check -writer controller "$1" 2>&1); rc=$?
  [ "$rc" -eq 0 ] && return 0
  [ "$rc" -eq 1 ] || return 1
  while IFS= read -r line; do
    [[ "$line" =~ ^[0-9]+\ of\ [0-9]+\ record\(s\)\ break\ schema\  ]] && continue
    [[ "$line" =~ ^"$1: record "([0-9]+)": $by_key: incomplete"$ ]] || return 1
    i=${BASH_REMATCH[1]}
    jq -e --argjson i "$i" --arg ak "$action_key" --arg d "$denied" --arg r "$revoked" --arg ik "$inc_key" --arg m "$marker" '
      [.resourceLogs[].scopeLogs[].logRecords[]][$i]
      | any(.attributes[]; .key == $ak and (.value.stringValue == $d or .value.stringValue == $r))
        and any(.attributes[]; .key == $ik and (.value.stringValue | split(",") | index($m) != null))' "$1" >/dev/null || return 1
    tolerated=$((tolerated+1))
  done <<<"$out"
  [ "$tolerated" -gt 0 ]
}
marked_total=0
for f in "$T"/sent/*.json; do
  # a request the collector refused on purpose (a mode of the suite) is still a record the controller wrote: all must pass
  jq -r --arg k "$action_key" '[.. | objects | select(.key? == $k) | .value.stringValue] | .[]' "$f" >> "$T/actions.txt"
  if accepted "$f"; then marked_total=$((marked_total+tolerated))
  else
    bad "$(basename "$f") breaks the schema (exit $rc): $(head -c 400 <<<"$out")"
    # which records of the request: the action, and the names (never the values) of the acted_by and grant keys each carries
    jq -c '[.resourceLogs[]?.scopeLogs[]?.logRecords[]? | {action: ([.attributes[]? | select(.key == "krateo.action") | .value.stringValue] | first), has: [.attributes[]?.key | select(startswith("krateo.audit.acted_by.") or startswith("krateo.audit.grant."))] }]' "$f" 2>&1 | head -c 700
    echo
    mkdir -p "${RESULTS:-/tmp/results}/failing-records" && cp "$f" "${RESULTS:-/tmp/results}/failing-records/"
  fi
done
[ "$fails" -eq 0 ] && ok "auditschema check -writer controller: $(wc -l < "$T/actions.txt" | tr -d ' ') records; $marked_total marked as person not known (reported incomplete, let through), no other finding"

for step in requested approved denied revoked expired; do
  a=$(jq -r --arg s "$step" '.actions[$s]' "$HERE/files/audit-names.json")
  if grep -qxF "$a" "$T/actions.txt"; then ok "step $step ($a) was checked"; else bad "step $step ($a) was never sent, so never checked"; fi
done

# the planted broken record: the first record's request with its outcome attribute removed
first=$(ls "$T"/sent/*.json | head -1)
jq --arg k "$outcome_key" 'walk(if type == "array" then map(select((type == "object" and .key? == $k) | not)) else . end)' "$first" > "$T/broken.json"
if cmp -s "$first" "$T/broken.json"; then bad "the planted record is the same as the original (no outcome attribute found under '$outcome_key')"
else
  if ! accepted "$T/broken.json" && [ "$rc" -eq 1 ]; then ok "a record without its outcome FAILS the check (exit 1: $(head -c 200 <<<"$out"))"; else bad "a record without its outcome was not refused (exit $rc)"; fi
fi

# who ended it, each shape the library names, found among the records the suite sent (the list is checked, so a pass means the shape was there)
shape() {  # shape <action> <named|marked|program|none|mixed>: how many sent records of that action have that shape
  jq -s -r --arg ak "$action_key" --arg a "$1" --arg ik "$inc_key" --arg bk "$by_key" --arg pk "$program_key" --arg m "$marker" --arg w "$2" '
    [.[] | .resourceLogs[]?.scopeLogs[]?.logRecords[]? | select(any(.attributes[]?; .key == $ak and .value.stringValue == $a))
     | ([.attributes[]? | select(.key == $bk)] | length > 0) as $n | (any(.attributes[]?; .key == $ik and (.value.stringValue | split(",") | index($m) != null))) as $k
     | (any(.attributes[]?; .key == $pk and .value.boolValue == true)) as $p
     | if [$n, $k, $p] == [true, false, false] then "named" elif [$n, $k, $p] == [false, true, false] then "marked"
       elif [$n, $k, $p] == [false, false, true] then "program" elif [$n, $k, $p] == [false, false, false] then "none" else "mixed" end
     | select(. == $w)] | length' "$T"/sent/*.json; }
[ "$(shape grant.expire none)" -gt 0 ] && ok "grant.expire (time ran out): no name, no marker, no program key ($(shape grant.expire none) records)" || bad "no grant.expire without name, marker and program key was checked"
[ "$(shape grant.revoke program)" -gt 0 ] && ok "grant.revoke by the controller itself: the program key only ($(shape grant.revoke program) records)" || bad "no program revoke was checked"
[ "$(shape grant.revoke none)$(shape grant.revoke mixed)" = 00 ] && ok "every grant.revoke has exactly one of name, marker, program key" || bad "a grant.revoke has none or several of name, marker, program key"
[ "$(shape grant.revoke named)" -gt 0 ] && ok "grant.revoke by a person: the name ($(shape grant.revoke named) records)" || bad "no named revoke was checked"
[ "$(shape grant.revoke marked)" -gt 0 ] && ok "grant.revoke with no name known: the marker ($(shape grant.revoke marked) records)" || bad "no marked revoke was checked"
[ "$(shape grant.deny marked)" -gt 0 ] && ok "grant.deny with no name: the marker ($(shape grant.deny marked) records)" || bad "no marked denial was checked"
[ "$(shape grant.expire named)$(shape grant.expire marked)$(shape grant.expire program)$(shape grant.expire mixed)" = 0000 ] && ok "no grant.expire record has a name, the marker or the program key" || bad "a grant.expire record carries a name, the marker or the program key"
# planted records, each of which the check must refuse (exit 1)
plant() {  # plant <label> <jq filter over an OTLP request> <action of the record to change>
  # the request to start from has a record of that action; with a 4th argument, a record of it that also has that key
  local src; src=$(for f in "$T"/sent/*.json; do jq -e --arg ak "$action_key" --arg a "$3" --arg h "${4:-}" 'any(.resourceLogs[].scopeLogs[].logRecords[]; any(.attributes[]; .key == $ak and .value.stringValue == $a) and ($h == "" or any(.attributes[]; .key == $h)))' "$f" >/dev/null && { echo "$f"; break; }; done)
  [ -n "$src" ] || { bad "planted: $1 (no record of $3 to start from)"; return; }
  jq --arg ak "$action_key" --arg a "$3" --arg ik "$inc_key" --arg bk "$by_key" --arg pk "$program_key" --arg m "$marker" "$2" "$src" > "$T/plant.json"
  cmp -s "$src" "$T/plant.json" && { bad "planted: $1 (the change did nothing)"; return; }
  if ! accepted "$T/plant.json" && [ "$rc" -eq 1 ]; then ok "planted: $1 FAILS the check (exit 1: $(head -c 160 <<<"$out"))"; else bad "planted: $1 was not refused (exit $rc)"; fi
}
addattr='.resourceLogs[].scopeLogs[].logRecords[] |= (if any(.attributes[]; .key == $ak and .value.stringValue == $a) then .attributes += [{key: $ik, value: {stringValue: $m}}] else . end)'
plant "a grant.expire with the marker acted_by_name" "$addattr" grant.expire
plant "a grant.revoke with a name and the marker together" '.resourceLogs[].scopeLogs[].logRecords[] |= (if any(.attributes[]; .key == $ak and .value.stringValue == $a) and any(.attributes[]; .key == $bk) then .attributes += [{key: $ik, value: {stringValue: $m}}] else . end)' grant.revoke "$by_key"
plant "a grant.deny with no name and no marker" '.resourceLogs[].scopeLogs[].logRecords[] |= (if any(.attributes[]; .key == $ak and .value.stringValue == $a) then .attributes |= map(select(.key != $ik and .key != $bk)) else . end)' grant.deny
plant "a grant.expire with a name" '.resourceLogs[].scopeLogs[].logRecords[] |= (if any(.attributes[]; .key == $ak and .value.stringValue == $a) then .attributes += [{key: $bk, value: {stringValue: "somebody"}}] else . end)' grant.expire
# grant.revoke: exactly one of name, marker, program key; the key a real boolean
rv='.resourceLogs[].scopeLogs[].logRecords[] |= (if any(.attributes[]; .key == $ak and .value.stringValue == $a) and any(.attributes[]; .key == $pk) then '
plant "a grant.revoke with none of name, marker, program key" "$rv"'.attributes |= map(select(.key != $pk)) else . end)' grant.revoke "$program_key"
plant "a grant.revoke with the program key and the marker" "$rv"'.attributes += [{key: $ik, value: {stringValue: $m}}] else . end)' grant.revoke "$program_key"
plant "a grant.revoke with the program key and a name" "$rv"'.attributes += [{key: $bk, value: {stringValue: "somebody"}}] else . end)' grant.revoke "$program_key"
plant "a grant.revoke whose program key is the text true" "$rv"'.attributes |= map(if .key == $pk then .value = {stringValue: "true"} else . end) else . end)' grant.revoke "$program_key"
plant "a grant.revoke whose program key is false" "$rv"'.attributes |= map(if .key == $pk then .value = {boolValue: false} else . end) else . end)' grant.revoke "$program_key"
plant "a grant.expire with the program key" '.resourceLogs[].scopeLogs[].logRecords[] |= (if any(.attributes[]; .key == $ak and .value.stringValue == $a) then .attributes += [{key: $pk, value: {boolValue: true}}] else . end)' grant.expire

# the exception stays narrow: a marked denial that is let through as it stands is refused with any other finding added, and the same
# marked finding is refused on an action that is not a denial or a revoke
src=$(grep -l "\"$denied\"" "$T"/sent/*.json | while read -r f; do accepted "$f" && [ "$tolerated" -gt 0 ] && { echo "$f"; break; }; done)
if [ -z "$src" ]; then bad "planted: no marked denial to start from"
else
  jq --arg k "$outcome_key" 'walk(if type == "array" then map(select((type == "object" and .key? == $k) | not)) else . end)' "$src" > "$T/plant.json"
  if ! accepted "$T/plant.json" && [ "$rc" -eq 1 ] && grep -qF "$outcome_key: missing" <<<"$out"; then ok "planted: a marked denial without its outcome FAILS the check"
  else bad "planted: a marked denial without its outcome was let through (exit $rc)"; fi
fi
plant "a grant.request with no name, marked (let through on a denial or a revoke only)" '.resourceLogs[].scopeLogs[].logRecords[] |= (if any(.attributes[]; .key == $ak and .value.stringValue == $a) then .attributes |= (map(select(.key | startswith($bk | rtrimstr(".name")) | not)) + [{key: $ik, value: {stringValue: $m}}]) else . end)' grant.request

echo; [ "$fails" -eq 0 ] && echo "audit schema check: all passed" || echo "audit schema check: $fails failed"
[ "$fails" -eq 0 ]
