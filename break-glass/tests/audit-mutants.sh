#!/usr/bin/env bash
# Planted faults in the audit records (files/controller.sh, files/audit-records.jq, files/audit-names.json): each mutant breaks one property tests/audit.sh claims, and
# the suite must FAIL on every one of them. A mutant that survives means the suite does not test that property. The unmutated suite must pass.
#   usage: bash break-glass/tests/audit-mutants.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
SURV=0 KILLED=0
# mutant <name> <file under the chart> <python: old> <python: new>: one literal replacement, which must exist exactly once
mutant() {
  local name=$1 file=$2 old=$3 new=$4
  rm -rf "$W/c"; cp -R "$HERE" "$W/c"
  OLD="$old" NEW="$new" python3 -I -c '
import os, sys
p = sys.argv[1]; s = open(p).read(); o = os.environ["OLD"]; n = os.environ["NEW"]
if s.count(o) != 1: print("mutation does not apply (%d matches): %r" % (s.count(o), o)); sys.exit(3)
open(p, "w").write(s.replace(o, n))' "$W/c/$file" || { echo "BROKEN  $name"; SURV=$((SURV+1)); return; }
  if bash "$W/c/tests/audit.sh" > "$W/out" 2>&1; then echo "SURVIVED  $name"; SURV=$((SURV+1)); tail -3 "$W/out"
  else KILLED=$((KILLED+1)); echo "killed  $name ($(grep -c '^FAIL' "$W/out") checks failed, e.g. $(grep -m1 '^FAIL' "$W/out" | cut -c1-110))"; fi
}
bash "$HERE/tests/audit.sh" > "$W/base" 2>&1 || { echo "the unmutated suite fails:"; tail -20 "$W/base"; exit 1; }
echo "unmutated: $(tail -1 "$W/base")"
C=files/controller.sh J=files/audit-records.jq
mutant "a failed send is marked recorded" $C '  audit_send < <(jq -c' '  return 0; audit_send < <(jq -c'
mutant "the send runs in a subshell (the reason of a failure is lost)" $C 'audit_send < <(jq -c '"'"'[.[].records[].record]'"'"' <<<"$1") && return 0' 'jq -c '"'"'[.[].records[].record]'"'"' <<<"$1" | audit_send && return 0'
mutant "a 200 whose body is not a JSON object is accepted" $C 'else "not-otlp" end'"'"' "$resp" 2>/dev/null | head -1)
  rej=${rej:-not-otlp}' 'else 0 end'"'"' "$resp" 2>/dev/null | head -1)
  rej=${rej:-0}'
mutant "a partial rejection is not split grant by grant" $C '    elif [ $rc = 1 ]; then
      # part of the request' '    elif false; then
      # part of the request'
mutant "a rejected grant is not sent alone afterwards" $C "units=\$(jq -c --argjson rj \"\$(audit_rj_json)\" '[.[] | select(.uid as \$u | \$rj | has(\$u) | not)]'" "units=\$(jq -c --argjson rj \"\$(audit_rj_json)\" '[.[] | select(true)]'"
mutant "the collector's back-off is ignored" $C '  if [ "$(now)" -lt "$AUDIT_NEXT" ]; then' '  if false; then'
mutant "a success does not end the back-off" $C '  AUDIT_FAILS=0 AUDIT_NEXT=0
  audit_note ok' '  :
  audit_note ok'
mutant "time_source is missing" $J '        kv("timeSource"; $w.source | str)' '        empty'
mutant "time_source is wrong (an observed time called stored)" $J '(if $s == "expired" then "stored" else "observed" end)' '"stored"'
mutant "scope_name is missing" $J '        kv("scopeName"; ($g.spec.scope // "") | str),' ''
mutant "a record has no observedTimeUnixNano" $J '      observedTimeUnixNano: ($now | ns),' ''
mutant "scope and namespace stay after the scope changed" $J '| if ($why | startswith("ScopeChanged")) or ($why | startswith("ScopeRemoved")) then null' '| if false then null'
mutant "not_before is not RFC 3339 text" $J 'kv("notBefore"; $nb | rfc3339 | str)' 'kv("notBefore"; $nb | ns | str)'
mutant "an end before the records were on is timed by expiresAt" $J '      | if $s != "expired" and $after != null' '      | if $s == "expired" and ($st.expiresAt | epoch) != null then {t: ($st.expiresAt | epoch), source: "stored"} elif $after != null'
mutant "a recorded step is sent again" $J 'select(.s as $x | $rec | has_step($x) | not)' 'select(true)'
mutant "the request is timed now, not at creation" $J 'elif $s == "requested" then {t: $created, source: "stored"}' 'elif $s == "requested" then {t: $now, source: "stored"}'
mutant "the reason's text is put on the record" $J 'kv("justificationGiven"; (($g.spec.reason // "") | test("\\S")) | boolean),' 'kv("justificationGiven"; ($g.spec.reason // "") | str),'
mutant "the records go before the reconcile" $C '  PASSES=$((PASSES+1)); PH_ACTIVE=0 PH_BOUND=0 PH_ERR=0' '  PASSES=$((PASSES+1)); PH_ACTIVE=0 PH_BOUND=0 PH_ERR=0; audit_on && audit_pass'
mutant "an untimed old decision gets today's time" $J 'else {t: null, source: "unknown"} end' 'else {t: $now, source: "seen"} end'
mutant "the send has no time limit" $C 'curl -sS -m "$AUDIT_TIMEOUT" -o' 'curl -sS -o'
mutant "a 200 with rejected records is taken as accepted" $C '  [ "$rej" = 0 ] && return 0' '  { [ "$rej" = 0 ] || [[ "$rej" =~ ^[0-9]+$ ]]; } && return 0'
mutant "the request id is not the specified hash" $C '.value.stringValue = ($rid[0][$u] // "")' '.value.stringValue = $u'
mutant "the request id differs per step" $C '.value.stringValue = ($rid[0][$u] // "")' '.value.stringValue = (($rid[0][$u] // "") + ($s | .[0:1]))'
mutant "the request id is hashed without the prefix" $C 'h=$(printf '"'"'%s%s'"'"' "$(jq -r .requestIdPrefix "$AUDIT_NAMES")" "$1"' 'h=$(printf '"'"'%s'"'"' "$1"'
mutant "the mark carries no resourceVersion" $C '    patch_status "$g" "$rv" "$(jq -nc --argjson a "$rec" --argjson b "$acc"' '    patch_status "$g" "" "$(jq -nc --argjson a "$rec" --argjson b "$acc"'
mutant "a decision's time is never written" $C '  done < <(jq -r '"'"'.stamps[] | [.name, .rv, (.times | tojson)] | @tsv'"'"' <<<"$plan")' '  done < <(true)'
mutant "the controller's end carries no time" $C 'with_end() { if audit_on; then' 'with_end() { if false; then'
mutant "a deleted grant's records are dropped" $C "'[(\$o[0][] | .orphan = true)] + .grants[:\$max]'" "'.grants[:\$max]'"
mutant "a decision seen too long ago is timed anyway" $J 'if $s != "expired" and $after != null and ($now - $after) <= $within then' 'if $s != "expired" and $after != null then'
mutant "the time write ignores the resourceVersion" $C "'{metadata:{resourceVersion:\$rv},status:{audit:{times:\$t}}}'" "'{status:{audit:{times:\$t}}}'"
mutant "acted_by is left out" $J '(if $by != "" then kv("actedBy"; $by | str), kv("actedBySource"; $names.actedBySource | str) else empty end),' '(if $by != "" then kv("actedBySource"; $names.actedBySource | str) else empty end),'
mutant "the end names an actor in acted_by" $J '   else "" end) // "";' '   else $g.status.approvedBy end) // "";'
mutant "the requester is named as the one who acted at every step" $J '  (if $s == "requested" then $g.spec.requester' '  (if true then $g.spec.requester'
mutant "the person, not the controller, is the actor" $J 'kv("actor"; $actor | str),' 'kv("actor"; (if $by != "" then $by else $actor end) | str),'
mutant "only one of the two times (expires_at without not_before)" $J 'kv("notBefore"; $nb | rfc3339 | str), ' ''
mutant "a removed scope is guessed as change" $J '  if $sc == null then null' '  if $sc == null then "change"'
mutant "a failed send does not stop the pass's sends (no bound)" $C '    else audit_failed "$chunk"; break; fi' '    else audit_failed "$chunk"; fi'
mutant "the unsent count ignores the pending grants" $C 'AUDIT_UNSENT=$(jq -s '"'"'[.[][].records[]] | length'"'"' "$AUDIT_DIR/pending.json" "$AUDIT_DIR/orphans.json")' 'AUDIT_UNSENT=$(jq '"'"'[.[].records[]] | length'"'"' "$AUDIT_DIR/orphans.json")'
mutant "grants are taken oldest first" $J 'sort_by(-(.created // 0))' 'sort_by(.created // 0)'
mutant "an early end by the controller is written as an expiry" $J 'def action_step($g; $s): if ended_early($g; $s) then "revoked" else $s end;' 'def action_step($g; $s): $s;'
mutant "a step with no name is not marked" $J '        (if $unnamed then kv("incomplete"; $names.markers.actedByName | str) else empty end),' ''
mutant "an end that ran out of time is marked as unnamed" $J '$s == "revoked";' '$s == "revoked" or $s == "expired";'
mutant "the program's end does not say so" $J '(if ended_early($g; $s) then kv("actedByProgram"; true | boolean) else empty end),' ''
mutant "the program key is the text true" $J 'kv("actedByProgram"; true | boolean)' 'kv("actedByProgram"; "true" | str)'
mutant "a person's revoke also says the program" $J '(if ended_early($g; $s) then kv("actedByProgram"' '(if $as == "revoked" then kv("actedByProgram"'
mutant "the program's end is sent without reading the access back" $C '  audit_hold
  alone=' '  alone='
mutant "a binding left behind is not seen" $C '[.[] | select(.uid == $u or .uid == "")] | length' '0'
mutant "a Secret left behind is not seen" $C '  case "$out" in *deleted*) log "grant $g: $out"; return 1;; esac
}' '}'
mutant "a held record is forgotten" $C 'elif ($h | index($u)) != null then' 'elif false then'
mutant "a grant's name is read as a pattern" $C "  if jq -eRn --arg g \"\$g\" --arg u \"\$uid\" '[inputs | split(\" \") | select(.[0] == \$g) | .[1]] | length > 0 and index(\$u) == null' <<<\"\$live\" >/dev/null; then return 0; fi" '  if grep -q "^$g " <<<"$live" && ! grep -qxF "$g $uid" <<<"$live"; then return 0; fi'
T=files/audit-names.json
mutant "the table of steps has no revoke" $T ', "Revoked": "revoked"}' '}'
mutant "the table of steps has no approval" $T '"byField": {"approvedBy": "approved"}' '"byField": {}'
mutant "the table of steps has no request" $T '"always": ["requested"]' '"always": []'
mutant "a table of steps that is not read" $J '    + [$names.steps.byPhase[$st.phase // ""] // empty];' '    ;'
echo; echo "$KILLED killed, $SURV survived or broken"; [ "$SURV" = 0 ]
