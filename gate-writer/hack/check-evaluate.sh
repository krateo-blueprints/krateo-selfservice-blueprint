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
  *"get configmaps -l krateo.io/purpose=console-state"*) f=consoles;;
  *"get configmaps"*) f=records;;
esac
if [ -f "$FIX/$f.fail" ]; then cat "$FIX/$f.fail" >&2; exit 1; fi
[ -f "$FIX/$f.json" ] && { cat "$FIX/$f.json"; exit 0; }
echo "Error from server (NotFound): $f not found" >&2; exit 1
K
chmod +x "$work/bin/kubectl"
export FIX="$work/fix" KUBECTL="$work/bin/kubectl" WORK_DIR="$work/w" EVALUATE_JQ="$files/evaluate.jq" GW_NS=gw SLOTS=3 NOW_EPOCH=1800000000 RUN_ID=run-1 STALE_AFTER=300
export LEVELS_JSON='{"urn:krateo:loa:2":{"acr":"gold","group":"g"}}'; echo '{"items":[]}' > "$work/fix/consoles.json"
run() { bash "$files/check.sh" 2>"$work/err"; }
# the program's status with these fields
st() { echo "{\"data\":{\"status\":\"{$1}\"}}" > $FIX/status.json; }
status_ok() { echo '{"data":{"status":"{\"at\":\"2027-01-15T07:59:30Z\",\"abstained\":\"\",\"abstainingSince\":\"\",\"missing\":0,\"findings\":[]}"}}' > $FIX/status.json; }
slots3() { for i in 01 02 03; do echo "{\"metadata\":{\"annotations\":{\"krateo.io/gate-owner\":\"${1:-}\"}}}" > "$FIX/slot-krateo-bp-gate-slot-$i.json"; done; }
rec() { # name gate [console]
  jq -nc --arg g "$2" --arg c "${3:-}" '{items:[{metadata:{name:("blueprint-record-"+$ARGS.positional[0])},data:({"approved.digest":"sha256:x","approved.gate":$g} + (if $c != "" then {"approved.console":$c} else {} end))}]}' --args "$1" > $FIX/records.json; }
vcl() { # the console strings as JSON text, or empty for an object with no data; the object carries a secret-like extra key that must never be read
  jq -nc --arg a "$1" '{items:[{metadata:{namespace:"krateo-system",name:"tenant-a-a-console-state",labels:{"krateo.io/purpose":"console-state","selfservice.krateo.io/customer-namespace":"tenant-a","selfservice.krateo.io/cluster":"a"}},
    data:((if $a != "" then ($a | (try fromjson catch {found:$a})) else {} end) + {secret:"PLANTED-SECRET-VALUE"})}]}' > $FIX/consoles.json; }
G='[{"capability":"web-delete"}]'; C='{"clientId":"keystone","requiresAcr":"urn:krateo:loa:2"}'
line() { jq -c "select(.event == \"$1\")" | head -1; }

status_ok; slots3 ""; echo '{"data":{}}' > $FIX/releases.json; rec web "$G"
out=$(run); check "a gate that no slot holds is notPlaced" "$(echo "$out" | line krateo.gate.record | jq -c .state)" '"notPlaced"'
slots3 ""; echo '{"metadata":{"annotations":{"krateo.io/gate-owner":"web/web-delete"}}}' > "$FIX/slot-krateo-bp-gate-slot-02.json"
out=$(run); check "a gate in a slot is placed" "$(echo "$out" | line krateo.gate.record | jq -c .state)" '"placed"'
echo '{"data":{"web.web-delete":"released"}}' > $FIX/releases.json; slots3 ""
out=$(run); check "a released gate is released, not notPlaced" "$(echo "$out" | line krateo.gate.record | jq -c .state)" '"released"'
echo '{"data":{}}' > $FIX/releases.json
# every gate released: the key `all` with a reason. Without a reason it releases nothing.
check "no run says every gate is released while the key is absent" "$(echo "$out" | line krateo.gate.run | jq -c .allReleased)" 'false'
echo '{"data":{"all":"maintenance"}}' > $FIX/releases.json
allout=$(run); check "every gate released: the run line and the writer line say so" "$(echo "$allout" | jq -c 'select(.event=="krateo.gate.run" or .event=="krateo.gate.writer") | .allReleased' | sort -u)" 'true'
check "and an approved gate is released, not notPlaced" "$(echo "$allout" | line krateo.gate.record | jq -c .state)" '"released"'
jq -nc '{data:{all:("line one\nline\ttwo " + ("x" * 300))}}' > $FIX/releases.json; st '\"at\":\"2027-01-15T07:59:30Z\",\"abstained\":\"\",\"missing\":0,\"findings\":[],\"allReleasedSince\":\"2027-01-15T07:00:00Z\"'
allout=$(run); check "the run line carries the reason as one line of at most 200 characters, and since when" "$(echo "$allout" | line krateo.gate.run | jq -c '[(.allReleasedReason|startswith("line one line two xxx")),(.allReleasedReason|length),.allReleasedSince]')" '[true,200,"2027-01-15T07:00:00Z"]'
rm $FIX/status.json; allout=$(run); check "without the program's status the reason is there and the time is unknown" "$(echo "$allout" | line krateo.gate.run | jq -c '[(.allReleasedReason|length),.allReleasedSince]')" '[200,null]'; status_ok
echo '{"data":{"all":"  "}}' > $FIX/releases.json
allout=$(run); check "the key without a reason releases nothing" "$(echo "$allout" | jq -c 'select(.event=="krateo.gate.run") | [.allReleased,.notPlaced]')" '[false,1]'
echo '{"data":{}}' > $FIX/releases.json
check "a run where everything was read ends in success" "$(echo "$out" | jq -c 'select(.event=="krateo.gate.run") | .result')" '"success"'

# the writer
echo '{"data":{"status":"{\"at\":\"2027-01-15T07:59:30Z\",\"abstained\":\"read slot x\",\"abstainingSince\":\"2027-01-15T07:40:00Z\",\"findings\":[]}"}}' > $FIX/status.json   # 1800000000 = 2027-01-15T08:00:00Z
out=$(run); check "abstaining for 20 minutes is abstainedTooLong" "$(echo "$out" | line krateo.gate.writer | jq -c '[.result,.abstainingSeconds,.abstainedTooLong]')" '["abstaining",1200,true]'
echo '{"data":{"status":"{\"at\":\"2027-01-15T07:59:30Z\",\"abstained\":\"read slot x\",\"abstainingSince\":\"2027-01-15T07:55:00Z\",\"findings\":[]}"}}' > $FIX/status.json
out=$(run); check "abstaining for 5 minutes is not yet too long" "$(echo "$out" | line krateo.gate.writer | jq -c '.abstainedTooLong')" 'false'
echo '{"data":{"status":"{\"at\":\"2027-01-15T07:59:30Z\",\"abstained\":\"\",\"abstainingSince\":\"\",\"missing\":2,\"findings\":[{\"Reason\":\"SlotMissing\"},{\"Reason\":\"SlotChangedByHand\"}]}"}}' > $FIX/status.json
out=$(run); check "missing slots and a bad finding are carried" "$(echo "$out" | line krateo.gate.writer | jq -c '[.missing,.badFindings]')" '[2,["SlotChangedByHand"]]'
rm $FIX/status.json
out=$(run); check "no status at all is absent, never ok" "$(echo "$out" | line krateo.gate.writer | jq -c .result)" '"absent"'
echo "Error from server (Forbidden)" > $FIX/status.fail
out=$(run); check "an unreadable status is unreadable" "$(echo "$out" | line krateo.gate.writer | jq -c .result)" '"unreadable"'
check "and the run says unknown" "$(echo "$out" | jq -c 'select(.event=="krateo.gate.run") | .result')" '"unknown"'
rm $FIX/status.fail; status_ok


# a status that is old, has no time, or has a time that is not one: stale, never ok (a stopped, crash-looping or hung program leaves its last status behind)
st '\"at\":\"2027-01-15T07:50:00Z\",\"abstained\":\"\",\"abstainingSince\":\"\",\"missing\":0,\"findings\":[]'
out=$(run); check "a status 10 minutes old is stale" "$(echo "$out" | line krateo.gate.writer | jq -c '[.result,.ageSeconds]')" '["stale",600]'
check "and the run line says stale" "$(echo "$out" | line krateo.gate.run | jq -c '.stale')" 'true'
st '\"abstained\":\"\",\"abstainingSince\":\"\",\"missing\":0,\"findings\":[]'
out=$(run); check "a status without a time is stale" "$(echo "$out" | line krateo.gate.writer | jq -c .result)" '"stale"'
st '\"at\":\"yesterday\",\"abstained\":\"\",\"missing\":0,\"findings\":[]'
out=$(run); check "a status whose time is not a time is stale" "$(echo "$out" | line krateo.gate.writer | jq -c .result)" '"stale"'
st '\"at\":\"2027-01-15T07:50:00Z\",\"abstained\":\"read slot x\",\"abstainingSince\":\"2027-01-15T07:40:00Z\",\"findings\":[]'
out=$(run); check "an old status that says abstaining is stale first" "$(echo "$out" | line krateo.gate.writer | jq -c .result)" '"stale"'
st '\"at\":\"2027-01-15T08:05:00Z\",\"abstained\":\"\",\"missing\":0,\"findings\":[]'
out=$(run); check "a status 5 minutes in the future (a wrong clock) is stale, never ok" "$(echo "$out" | line krateo.gate.writer | jq -c '[.result,.ageSeconds]')" '["stale",-300]'
st '\"at\":\"2027-01-15T08:00:30Z\",\"abstained\":\"\",\"missing\":0,\"findings\":[]'
out=$(run); check "a status 30 seconds in the future is within the tolerance" "$(echo "$out" | line krateo.gate.writer | jq -c .result)" '"ok"'
st '\"at\":\"2027-01-15T07:55:30Z\",\"abstained\":\"\",\"missing\":0,\"findings\":[]'
out=$(run); check "a status 270 seconds old is not yet stale" "$(echo "$out" | line krateo.gate.writer | jq -c .result)" '"ok"'
out=$(STALE_AFTER=120 run); check "and the limit is a parameter" "$(echo "$out" | line krateo.gate.writer | jq -c .result)" '"stale"'
status_ok

# one run line per run, the run id in every line, and the facts the Alerts count are in the run line
rec2() { jq -nc '{items:[{metadata:{name:"blueprint-record-web"},data:{"approved.digest":"sha256:x","approved.gate":"[{\"capability\":\"a\"},{\"capability\":\"b\"}]"}}]}' > $FIX/records.json; }
rec2; slots3 ""; echo '{"data":{}}' > $FIX/releases.json
out=$(run)
check "two gates missing in one run are ONE run line" "$(echo "$out" | grep -c krateo.gate.run)" '1'
check "that run line counts them" "$(echo "$out" | line krateo.gate.run | jq -c .notPlaced)" '2'
check "every line carries the run id" "$(echo "$out" | jq -s -c 'map(.run) | unique')" '["run-1"]'
echo "Error from server (Forbidden)" > $FIX/status.fail; echo "Error from server (Forbidden)" > $FIX/records.fail
out=$(run)
check "a run in which two parts cannot be read is still ONE run line" "$(echo "$out" | grep -c krateo.gate.run)" '1'
check "and that line says unreadable" "$(echo "$out" | line krateo.gate.run | jq -c '[.result,.unreadable]')" '["unknown",true]'
rm $FIX/status.fail $FIX/records.fail; status_ok
rm $FIX/status.json
out=$(run); check "an absent status counts as unreadable in the run line" "$(echo "$out" | line krateo.gate.run | jq -c .unreadable)" 'true'
status_ok

# a declaration that cannot be used is its own state, not an empty list
rec web 'not json {'; out=$(run)
check "an approved.gate that is not JSON is invalid" "$(echo "$out" | line krateo.gate.record | jq -c '[.record,.state]')" '["web","invalid"]'
check "and the run line counts it" "$(echo "$out" | line krateo.gate.run | jq -c .invalid)" '1'
# `[]` says "no critical action" and reads like an absent gate: no line for the record, nothing invalid.
status_ok; slots3 ""; rec web ""; absent=$(run | jq -c 'select(.event != "krateo.gate.writer") | [.event, .record, .state, .invalid, .notPlaced]')
rec web "[]"; empty=$(run | jq -c 'select(.event != "krateo.gate.writer") | [.event, .record, .state, .invalid, .notPlaced]')
check "an empty list reads like an absent gate" "$empty" "$absent"
check "and gives no line for the record" "$(printf '%s' "$empty" | grep -c krateo.gate.record)" '0'
rec web '[{"x":1}]'; out=$(run); check "a gate without a capability is invalid" "$(echo "$out" | line krateo.gate.record | jq -c .state)" '"invalid"'
rec web '{"capability":"a"}'; out=$(run); check "a declaration that is not a list is invalid" "$(echo "$out" | line krateo.gate.record | jq -c .state)" '"invalid"'
rec web ''; out=$(run); check "no declaration at all is no gate, not invalid" "$(echo "$out" | grep -c krateo.gate.record || true)" '0'
rec web "$G"; st '\"at\":\"2027-01-15T07:59:30Z\",\"abstained\":\"\",\"missing\":0,\"findings\":[{\"Reason\":\"InvalidGate\",\"Record\":\"web\"}]'
out=$(run); check "InvalidGate reported by the program is invalid too" "$(echo "$out" | line krateo.gate.record | jq -c '[.record,.state]')" '["web","invalid"]'
status_ok; rec web "$G"

# a missing slot is seen by the check itself, with the program's status saying nothing
slots3 ""; rm "$FIX/slot-krateo-bp-gate-slot-02.json"
out=$(run); check "a missing slot is counted from the slots the check read" "$(echo "$out" | line krateo.gate.writer | jq -c '[.missing,.missingSeen]')" '[1,1]'
check "and the run line says slotsTrouble" "$(echo "$out" | line krateo.gate.run | jq -c .slotsTrouble)" 'true'
slots3 ""

# a slot that cannot be read makes the records unreadable, not notPlaced
echo "Error from server (Forbidden)" > "$FIX/slot-krateo-bp-gate-slot-03.fail"
out=$(run); check "an unreadable slot gives an unreadable comparison" "$(echo "$out" | line krateo.gate.record | jq -c .result)" '"unreadable"'
rm "$FIX/slot-krateo-bp-gate-slot-03.fail"

# the consoles (the state of the customer's last render: the objects have no time of their own)
state() { run | line krateo.gate.console | jq -c .state; }
rec web "$G" "$C"
vcl '{"clientId":"c","found":"yes","written":"gold","confirmed":"gold"}';            check "console: confirmed at the required level is ok" "$(state)" '"ok"'
vcl '{"clientId":"c","found":"none","written":"","confirmed":""}';                   check "console: no labelled client is clientMissing" "$(state)" '"clientMissing"'
vcl '{"clientId":"c","found":"many","written":"","confirmed":""}';                   check "console: two labelled clients are clientAmbiguous" "$(state)" '"clientAmbiguous"'
vcl '{"clientId":"c","found":"mismatch","written":"","confirmed":""}';               check "console: another client id is clientMismatch" "$(state)" '"clientMismatch"'
vcl '{"clientId":"c","found":"yes","written":"off","confirmed":"off"}';              check "console: off is levelDiffers" "$(state)" '"levelDiffers"'
vcl '{"clientId":"c","found":"yes","written":"silver","confirmed":"silver"}';        check "console: another level is levelDiffers" "$(state)" '"levelDiffers"'
vcl '{"clientId":"c","found":"yes","written":"gold","confirmed":"not confirmed"}';   check "console: written but not confirmed is notConfirmed, never ok" "$(state)" '"notConfirmed"'
vcl '';                                                                              check "console: an object with no data is unreadable, never ok" "$(state)" '"unreadable"'
vcl 'not json {';                                                                    check "console: a found that is none of the four values is unreadable, never ok" "$(state)" '"unreadable"'
vcl '{"clientId":"c","found":"maybe"}';                                              check "console: an unknown found is unreadable, never ok" "$(state)" '"unreadable"'
rec web "$G" '{"clientId":"keystone","requiresAcr":"urn:other"}'; vcl '{"clientId":"c","found":"yes","written":"gold","confirmed":"gold"}'
check "console: a level the platform does not know is unknownLevel" "$(state)" '"unknownLevel"'
rec web "$G" "$C"
# the console's names: keystone, and horizon for one version; any other name is reported and counted on its own, not for the Alert, with or without a customer's object
vcl '{"clientId":"c","found":"yes","written":"off","confirmed":"off"}'
for name in keystone horizon; do rec web "$G" '{"clientId":"'$name'","requiresAcr":"urn:krateo:loa:2"}'
  check "console: $name is looked at" "$(state)" '"levelDiffers"'; done
rec web "$G" '{"clientId":"planted","requiresAcr":"urn:krateo:loa:2"}'; out=$(run)
check "console: an unknown name is reported once, by name" "$(echo "$out" | line krateo.gate.console | jq -c '[.console,.state]')" '["planted","unknownConsole"]'
check "and counted on its own, not for an Alert" "$(echo "$out" | line krateo.gate.run | jq -c '[.consoleUnknown,.consoleNotOk,.consoleNotConfirmed]')" '[1,0,0]'
echo '{"items":[]}' > $FIX/consoles.json; check "console: an unknown name is reported without any customer's object too" "$(state)" '"unknownConsole"'
rec web "$G" "$C"
# the run line sums the consoles up, one line per run
vcl '{"clientId":"c","found":"none","written":"","confirmed":""}'; out=$(run)
check "the run line counts a console that is not ok" "$(echo "$out" | line krateo.gate.run | jq -c '[.consoleNotOk,.consoleNotConfirmed]')" '[1,0]'
vcl '{"clientId":"c","found":"yes","written":"gold","confirmed":"not confirmed"}'; out=$(run)
check "the run line counts a console that is not confirmed" "$(echo "$out" | line krateo.gate.run | jq -c '[.consoleNotOk,.consoleNotConfirmed]')" '[0,1]'
echo "Error from server (Forbidden)" > $FIX/consoles.fail
check "console: the console-state list cannot be read is unreadable" "$(state)" '"unreadable"'
out=$(run); check "and the run says unknown, with unreadable" "$(echo "$out" | line krateo.gate.run | jq -c '[.result,.unreadable]')" '["unknown",true]'
rm $FIX/consoles.fail; echo '{"items":[]}' > $FIX/consoles.json
check "console: no console-state object is notVisible, never ok" "$(state)" '"notVisible"'
# a record without a console has no console line
rec web "$G" ""; vcl '{"clientId":"c","found":"yes","written":"gold","confirmed":"gold"}'
check "no console in the record, no console line" "$(run | grep -c krateo.gate.console || true)" '0'

# nothing else of an object is ever printed
rec web "$G" "$C"; vcl '{"clientId":"c","found":"yes","written":"gold","confirmed":"gold"}'
check "a secret in a console-state object appears nowhere in the output or the errors" "$( (run; cat "$work/err") 2>&1 | grep -c PLANTED-SECRET-VALUE || true)" '0'
rec web "$G" ""; vcl ""; echo '{"items":[]}' > $FIX/consoles.json

# planted controls: a changed program must be caught by the cases above
plant() { # name sed-expression; the case below is run against the changed program and must come out different
  sed "$2" "$files/evaluate.jq" > "$work/planted.jq"
  if cmp -s "$files/evaluate.jq" "$work/planted.jq"; then echo "FAIL control $1: the change did not apply"; fail=1; return; fi
  rec web "$G"; slots3 ""
  got=$(EVALUATE_JQ="$work/planted.jq" bash "$files/check.sh" 2>/dev/null | line krateo.gate.record | jq -c .state)
  if [ "$got" = '"notPlaced"' ]; then echo "FAIL control $1 survived"; fail=1; else echo "ok   control $1 killed"; fi
}
plant_one() { # name sed-expression: the cases that must kill it are named in the check text
  sed "$2" "$files/evaluate.jq" > "$work/planted.jq"
  if cmp -s "$files/evaluate.jq" "$work/planted.jq"; then echo "FAIL control $1: the change did not apply"; fail=1; return; fi
  case "$1" in
    *stale*) st '\"at\":\"2027-01-15T07:50:00Z\",\"abstained\":\"\",\"missing\":0,\"findings\":[]'; want='"stale"'; q='.result'; ev=krateo.gate.writer;;
    *future*) st '\"at\":\"2027-01-15T08:05:00Z\",\"abstained\":\"\",\"missing\":0,\"findings\":[]'; want='"stale"'; q='.result'; ev=krateo.gate.writer;;
    *invalid*) rec web 'not json {'; want='"invalid"'; q='.state'; ev=krateo.gate.record;;
    *missing*) slots3 ""; rm "$FIX/slot-krateo-bp-gate-slot-02.json"; want='1'; q='.missingSeen'; ev=krateo.gate.writer;;
  esac
  got=$(EVALUATE_JQ="$work/planted.jq" bash "$files/check.sh" 2>/dev/null | line $ev | jq -c "$q")
  if [ "$got" = "$want" ]; then echo "FAIL control $1 survived"; fail=1; else echo "ok   control $1 killed"; fi
  status_ok; rec web "$G"; slots3 ""
}
plant_one "a stale status is read as ok" 's/\$age == null or \$age > \$staleAfter/false/'
plant_one "a status from the future is read as ok" 's/ or \$age < -60//'
plant_one "an invalid declaration is read as no gate" 's/select((declaration).ok | not)/select(false)/'
plant_one "missing slots are not counted by the check" 's/(\$in.slots | map(select(.read == "missing")) | length) as \$missOwn/0 as $missOwn/'
plant_console() { # a changed console rule must be caught
  sed "$2" "$files/evaluate.jq" > "$work/planted.jq"
  if cmp -s "$files/evaluate.jq" "$work/planted.jq"; then echo "FAIL control $1: the change did not apply"; fail=1; return; fi
  rec web "$G" "$C"; vcl '{"clientId":"c","found":"none","written":"","confirmed":""}'
  got=$(EVALUATE_JQ="$work/planted.jq" bash "$files/check.sh" 2>/dev/null | line krateo.gate.console | jq -c .state)
  if [ "$got" = '"clientMissing"' ]; then echo "FAIL control $1 survived"; fail=1; else echo "ok   control $1 killed"; fi
  status_ok; rec web "$G"; slots3 ""
}
plant_console "a missing client is read as ok" 's/elif (\$c.found \/\/ "") == "none" then "clientMissing"/elif ($c.found \/\/ "") == "none" then "ok"/'
plant_name() { # name, sed-expression, the console's name in the record, the state the right program gives
  sed "$2" "$files/evaluate.jq" > "$work/planted.jq"
  if cmp -s "$files/evaluate.jq" "$work/planted.jq"; then echo "FAIL control $1: the change did not apply"; fail=1; return; fi
  rec web "$G" '{"clientId":"'$3'","requiresAcr":"urn:krateo:loa:2"}'; vcl '{"clientId":"c","found":"none","written":"","confirmed":""}'
  got=$(EVALUATE_JQ="$work/planted.jq" bash "$files/check.sh" 2>/dev/null | line krateo.gate.console | jq -c .state)
  if [ "$got" = "$4" ]; then echo "FAIL control $1 survived"; fail=1; else echo "ok   control $1 killed"; fi
  status_ok; rec web "$G"; slots3 ""
}
plant_name "only the former name is known" 's/\["keystone", "horizon"\]/["horizon"]/' keystone '"clientMissing"'
plant_name "the former name is no longer known" 's/\["keystone", "horizon"\]/["keystone"]/' horizon '"clientMissing"'
plant_name "an unknown name is not reported" 's/"unknownConsole"}/"notVisible"}/' planted '"unknownConsole"'
plant "a gate in no slot is read as placed" 's/else "notPlaced" end/else "placed" end/'
exit $fail
