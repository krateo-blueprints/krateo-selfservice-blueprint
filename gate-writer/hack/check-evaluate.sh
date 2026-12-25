#!/bin/bash
# Tests of the gate check (files/check.sh, files/evaluate.jq) with a fake kubectl: no cluster. Needs bash, jq. Planted controls at the end must fail.
set -u
here=$(cd "$(dirname "$0")" && pwd); files="$here/../files"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; echo "     want: $3"; echo "     got:  $2"; fail=1; fi; }

# the fake kubectl: serves the files in $FIX by what is asked; a file named <thing>.fail makes that call fail with its text
mkdir -p "$work/bin" "$work/fix"
cat > "$work/bin/kubectl" <<'K'
#!/bin/bash
a="$*"; f=""
case "$a" in
  *"get configmap gate-writer-status"*) f=status;;
  *"get configmap gate-writer-releases"*) f=releases;;
  *"get validatingadmissionpolicy "*) f="slot-${a##*validatingadmissionpolicy }"; f="${f%% *}";;
  *"get configmaps"*) f=records;;
esac
if [ -f "$FIX/$f.fail" ]; then cat "$FIX/$f.fail" >&2; exit 1; fi
[ -f "$FIX/$f.json" ] && { cat "$FIX/$f.json"; exit 0; }
echo "Error from server (NotFound): $f not found" >&2; exit 1
K
chmod +x "$work/bin/kubectl"
export FIX="$work/fix" KUBECTL="$work/bin/kubectl" WORK_DIR="$work/w" EVALUATE_JQ="$files/evaluate.jq" GW_NS=gw SLOTS=3 NOW_EPOCH=1800000000
run() { bash "$files/check.sh" 2>"$work/err"; }
status_ok() { echo '{"data":{"status":"{\"abstained\":\"\",\"abstainingSince\":\"\",\"missing\":0,\"findings\":[]}"}}' > $FIX/status.json; }
slots3() { for i in 01 02 03; do echo "{\"metadata\":{\"annotations\":{\"krateo.io/gate-owner\":\"${1:-}\"}}}" > "$FIX/slot-krateo-bp-gate-slot-$i.json"; done; }
rec() { # name gate
  jq -nc --arg g "$2" '{items:[{metadata:{name:("blueprint-record-"+$ARGS.positional[0])},data:{"approved.digest":"sha256:x","approved.gate":$g}}]}' --args "$1" > $FIX/records.json; }
G='[{"capability":"web-delete"}]'
line() { jq -c "select(.event == \"$1\")" | head -1; }

status_ok; slots3 ""; echo '{"data":{}}' > $FIX/releases.json; rec web "$G"
out=$(run); check "a gate that no slot holds is notPlaced" "$(echo "$out" | line krateo.gate.record | jq -c .state)" '"notPlaced"'
slots3 ""; echo '{"metadata":{"annotations":{"krateo.io/gate-owner":"web/web-delete"}}}' > "$FIX/slot-krateo-bp-gate-slot-02.json"
out=$(run); check "a gate in a slot is placed" "$(echo "$out" | line krateo.gate.record | jq -c .state)" '"placed"'
echo '{"data":{"web.web-delete":"released"}}' > $FIX/releases.json; slots3 ""
out=$(run); check "a released gate is released, not notPlaced" "$(echo "$out" | line krateo.gate.record | jq -c .state)" '"released"'
echo '{"data":{}}' > $FIX/releases.json
check "a run where everything was read ends in success" "$(echo "$out" | jq -c 'select(.event=="krateo.gate.run") | .result')" '"success"'

# the writer
echo '{"data":{"status":"{\"abstained\":\"read slot x\",\"abstainingSince\":\"2027-01-15T07:40:00Z\",\"findings\":[]}"}}' > $FIX/status.json   # 1800000000 = 2027-01-15T08:00:00Z
out=$(run); check "abstaining for 20 minutes is abstainedTooLong" "$(echo "$out" | line krateo.gate.writer | jq -c '[.result,.abstainingSeconds,.abstainedTooLong]')" '["abstaining",1200,true]'
echo '{"data":{"status":"{\"abstained\":\"read slot x\",\"abstainingSince\":\"2027-01-15T07:55:00Z\",\"findings\":[]}"}}' > $FIX/status.json
out=$(run); check "abstaining for 5 minutes is not yet too long" "$(echo "$out" | line krateo.gate.writer | jq -c '.abstainedTooLong')" 'false'
echo '{"data":{"status":"{\"abstained\":\"\",\"abstainingSince\":\"\",\"missing\":2,\"findings\":[{\"Reason\":\"SlotMissing\"},{\"Reason\":\"SlotChangedByHand\"}]}"}}' > $FIX/status.json
out=$(run); check "missing slots and a bad finding are carried" "$(echo "$out" | line krateo.gate.writer | jq -c '[.missing,.badFindings]')" '[2,["SlotChangedByHand"]]'
rm $FIX/status.json
out=$(run); check "no status at all is absent, never ok" "$(echo "$out" | line krateo.gate.writer | jq -c .result)" '"absent"'
echo "Error from server (Forbidden)" > $FIX/status.fail
out=$(run); check "an unreadable status is unreadable" "$(echo "$out" | line krateo.gate.writer | jq -c .result)" '"unreadable"'
check "and the run says unknown" "$(echo "$out" | jq -c 'select(.event=="krateo.gate.run") | .result')" '"unknown"'
rm $FIX/status.fail; status_ok

# a slot that cannot be read makes the records unreadable, not notPlaced
echo "Error from server (Forbidden)" > "$FIX/slot-krateo-bp-gate-slot-03.fail"
out=$(run); check "an unreadable slot gives an unreadable comparison" "$(echo "$out" | line krateo.gate.record | jq -c .result)" '"unreadable"'
rm "$FIX/slot-krateo-bp-gate-slot-03.fail"

# planted controls: a changed program must be caught by the cases above
plant() { # name sed-expression; the case below is run against the changed program and must come out different
  sed "$2" "$files/evaluate.jq" > "$work/planted.jq"
  if cmp -s "$files/evaluate.jq" "$work/planted.jq"; then echo "FAIL control $1: the change did not apply"; fail=1; return; fi
  rec web "$G"; slots3 ""
  got=$(EVALUATE_JQ="$work/planted.jq" bash "$files/check.sh" 2>/dev/null | line krateo.gate.record | jq -c .state)
  if [ "$got" = '"notPlaced"' ]; then echo "FAIL control $1 survived"; fail=1; else echo "ok   control $1 killed"; fi
}
plant "a gate in no slot is read as placed" 's/else "notPlaced" end/else "placed" end/'
exit $fail
