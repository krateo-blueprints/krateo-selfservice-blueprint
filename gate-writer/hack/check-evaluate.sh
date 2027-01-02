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
  *"get configmap blueprint-console-levels"*) f=levels;;
  *"get validatingadmissionpolicybinding "*) f=binding;;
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
# the rule for who may write a report, as the chart renders it, and as it is on the cluster: in place since 06:00, and every report below was made at 07:00
export REPORTS_POLICY='{"failurePolicy":"Fail","matchConstraints":{"namespaceSelector":{"matchLabels":{"a":"b"}},"resourceRules":[{"resources":["configmaps"]}]},"variables":[],"validations":[{"expression":"x"}]}'
guard_on() { jq -nc --argjson s "$REPORTS_POLICY" '{metadata:{creationTimestamp:"2027-01-15T06:00:00Z"},spec:($s + {matchConstraints:($s.matchConstraints + {matchPolicy:"Equivalent",objectSelector:{}})})}' > $FIX/slot-krateo-console-reports-writers.json
  echo '{"metadata":{"creationTimestamp":"2027-01-15T06:00:00Z"},"spec":{"policyName":"krateo-console-reports-writers","validationActions":["Deny"]}}' > $FIX/binding.json; }
run() { bash "$files/check.sh" 2>"$work/err"; }
guard_on
# the program's status with these fields
st() { echo "{\"data\":{\"status\":\"{$1}\"}}" > $FIX/status.json; }
status_ok() { echo '{"data":{"status":"{\"at\":\"2027-01-15T07:59:30Z\",\"abstained\":\"\",\"abstainingSince\":\"\",\"missing\":0,\"findings\":[]}"}}' > $FIX/status.json; }
slots3() { for i in 01 02 03; do echo "{\"metadata\":{\"annotations\":{\"krateo.io/gate-owner\":\"${1:-}\"}}}" > "$FIX/slot-krateo-bp-gate-slot-$i.json"; done; }
rec() { # name gate [console]
  jq -nc --arg g "$2" --arg c "${3:-}" '{items:[{metadata:{name:("blueprint-record-"+$ARGS.positional[0])},data:({"approved.digest":"sha256:x","approved.gate":$g} + (if $c != "" then {"approved.console":$c} else {} end))}]}' --args "$1" > $FIX/records.json; }
vcl() { # the console strings as JSON text, or empty for a report with nothing but its two names (the console `keystone` of the blueprint `web`); it carries a secret-like extra key that must never be read
  jq -nc --arg a "$1" '{items:[{metadata:{namespace:"krateo-system",name:"tenant-a-a-console-state",creationTimestamp:"2027-01-15T07:00:00Z",labels:{"krateo.io/purpose":"console-state","selfservice.krateo.io/customer-namespace":"tenant-a","selfservice.krateo.io/cluster":"a"}},
    data:({blueprint:"web",console:"keystone"} + (if $a != "" then ($a | (try fromjson catch {found:$a})) else {} end) + {secret:"PLANTED-SECRET-VALUE"})}]}' > $FIX/consoles.json; }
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
vcl '';                                                                              check "console: a report with nothing but its names is unreadable, never ok" "$(state)" '"unreadable"'
vcl 'not json {';                                                                    check "console: a found that is none of the four values is unreadable, never ok" "$(state)" '"unreadable"'
vcl '{"clientId":"c","found":"maybe"}';                                              check "console: an unknown found is unreadable, never ok" "$(state)" '"unreadable"'
rec web "$G" '{"clientId":"keystone","requiresAcr":"urn:other"}'; vcl '{"clientId":"c","found":"yes","written":"gold","confirmed":"gold"}'
check "console: a level the platform does not know is unknownLevel" "$(state)" '"unknownLevel"'
rec web "$G" "$C"
# Which consoles there are comes from the reports. One row per case: what the check says about it, as [record, state] of every console line and the run line's
# counts [consoleUnknown, consoleNotOk, consoleNotConfirmed, consoleNotVerified]. The planted faults at the end run ALL rows and must turn exactly their own row red,
# so a row that is not about a name uses the console `grid`: only the rows `keystone` and `horizon` depend on the name keystone being known.
recs() { # <record> <console's name> ...: approved records, each with a console mark
  jq -nc '$ARGS.positional as $a | [range(0; $a | length; 2) | $a[.:. + 2]] | {items: map({metadata:{name:("blueprint-record-" + .[0])},data:{"approved.digest":"sha256:x","approved.console":({clientId:.[1],requiresAcr:"urn:krateo:loa:2"} | tojson)}})}' --args "$@" > $FIX/records.json; }
reps() { # <blueprint> <console> <confirmed> ...: reports of customers c1, c2, ... at the level gold; blueprint and console "-" leave both names out
  jq -nc '$ARGS.positional as $a | [range(0; $a | length; 3) | $a[.:. + 3]] | {items: (to_entries | map({metadata:{namespace:"krateo-system",name:"r\(.key)",creationTimestamp:"2027-01-15T07:00:00Z",labels:{"krateo.io/purpose":"console-state","selfservice.krateo.io/customer-namespace":"c\(.key + 1)","selfservice.krateo.io/cluster":"a"}},
    data:({clientId:"c",found:"yes",written:"gold",confirmed:.value[2]} + (if .value[0] == "-" then {} else {blueprint:.value[0],console:.value[1]} end))}))}' --args "$@" > $FIX/consoles.json; }
said() { run | jq -s -c '[(map(select(.event == "krateo.gate.console") | [.record, .state])), (.[] | select(.event == "krateo.gate.run") | [.consoleUnknown, .consoleNotOk, .consoleNotConfirmed, .consoleNotVerified])]'; }
row() { # sets got and want for one row; the program is the one in EVALUATE_JQ
  case "$1" in
    reported)     recs db admin-ui;           reps db admin-ui gold;                                want='[[["db","ok"]],[0,0,0,0]]';;
    unreported)   recs openstack planted;     reps openstack keystone gold;                         want='[[["openstack","unknownConsole"]],[1,0,0,0]]';;
    keystone)     recs openstack keystone;    reps openstack keystone gold;                         want='[[["openstack","ok"]],[0,0,0,0]]';;
    horizon)      recs openstack horizon;     reps openstack keystone gold;                         want='[[["openstack","ok"]],[0,0,0,0]]';;
    foreign)      recs openstack keystone;    reps web keystone gold;                               want='[[["openstack","unknownConsole"]],[1,0,0,0]]';;
    not-again)    recs openstack grid;        reps openstack grid "not confirmed";                  want='[[["openstack","notConfirmed"]],[0,0,1,0]]';;
    outdated)     recs openstack keystone;    reps - - gold;                                        want='[[["openstack","unknownConsole"],[null,"reportOutdated"]],[1,0,1,0]]';;
    empty)        recs openstack keystone;    echo '{"items":[]}' > $FIX/consoles.json;             want='[[["openstack","unknownConsole"]],[1,0,0,0]]';;
    unused)       recs openstack grid;        reps openstack grid gold; sed -i.bak 's/"found":"yes"/"found":"unused"/' $FIX/consoles.json; want='[[["openstack","unused"]],[0,0,0,0]]';;
    no-rule)      guarded; REPORTS_POLICY="" ;;
    no-policy)    guarded; rm $FIX/slot-krateo-console-reports-writers.json;;
    no-binding)   guarded; rm $FIX/binding.json;;
    not-binding)  guarded; sed -i.bak 's/"Deny"/"Audit"/' $FIX/binding.json;;
    edited)       guarded; sed -i.bak 's/"expression":"x"/"expression":"true"/' $FIX/slot-krateo-console-reports-writers.json;;
    earlier)      guarded; sed -i.bak 's/T06:00:00Z/T06:59:30Z/' $FIX/binding.json;;
  esac
  got=$(said); REPORTS_POLICY="$rule"; guard_on
}
rule="$REPORTS_POLICY"
guarded() { recs openstack grid; reps openstack grid gold; want='[[["openstack","notVerified"]],[0,0,0,1]]'; }
rows="reported unreported keystone horizon foreign not-again outdated empty unused no-rule no-policy no-binding not-binding edited earlier"
says() { case "$1" in
  reported) echo "a console that a report names is looked at, whatever its name";;
  unreported) echo "a name that no report carries is unknownConsole, counted on its own and not for an Alert";;
  keystone) echo "an approved mark for keystone is looked at";;
  horizon) echo "an approved mark under the former name horizon is looked at";;
  foreign) echo "the report of another blueprint says nothing about this one, although it names the same console";;
  not-again) echo "a report whose level is not confirmed since the last change is notConfirmed, never ok";;
  outdated) echo "a report without the two names is out of date: it counts for no record and is reported";;
  empty) echo "no report at all is unknownConsole, never ok";;
  unused) echo "a listed customer with the sign-in switched off is unused, never ok and no fault";;
  no-rule) echo "a chart without the rule for who may write a report: notVerified, never ok";;
  no-policy) echo "the policy is not there: notVerified, never ok";;
  no-binding) echo "the policy has no binding: notVerified, never ok";;
  not-binding) echo "the binding does not deny: notVerified, never ok";;
  edited) echo "the live policy is not the one the chart renders: notVerified, never ok";;
  earlier) echo "a report from before the rule was in place, or within its first minute: notVerified, never ok";; esac; }
for r in $rows; do row $r; check "console: $(says $r)" "$got" "$want"; done
# two blueprints with a console of the same name: each is judged by its own report
recs openstack keystone web keystone; reps openstack keystone gold web keystone "not confirmed"
check "console: two blueprints with the same console name are judged by their own reports" "$(said)" '[[["openstack","ok"],["web","notConfirmed"]],[0,0,1,0]]'
recs openstack keystone; reps openstack keystone gold; echo "Error from server (Forbidden)" > $FIX/binding.fail
check "console: a rule that cannot be read is notVerified, and the run says unknown" "$(run | jq -s -c '[(.[] | select(.event == "krateo.gate.console") | .state), (.[] | select(.event == "krateo.gate.run") | .result)]')" '["notVerified","unknown"]'
rm $FIX/binding.fail
recs openstack planted; reps openstack keystone gold
check "console: an unknown name is reported by name" "$(run | line krateo.gate.console | jq -c .console)" '"planted"'
recs openstack keystone; reps openstack keystone gold openstack keystone gold
check "console: one line per customer" "$(run | jq -c 'select(.event == "krateo.gate.console") | .customer' | tr '\n' ' ')" '"c1/a" "c2/a" '
echo '{"items":[{"metadata":{"name":"blueprint-record-web"},"data":{"approved.digest":"sha256:x"}}]}' > $FIX/records.json; reps - - gold
check "console: an out-of-date report gives no line while no record asks for a console" "$(said)" '[[],[0,0,0,0]]'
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
check "console: no report is unknownConsole, never ok" "$(state)" '"unknownConsole"'
# a record without a console has no console line
rec web "$G" ""; vcl '{"clientId":"c","found":"yes","written":"gold","confirmed":"gold"}'
check "no console in the record, no console line" "$(run | grep -c krateo.gate.console || true)" '0'

# nothing else of an object is ever printed
rec web "$G" "$C"; vcl '{"clientId":"c","found":"yes","written":"gold","confirmed":"gold"}'
check "a secret in a console-state object appears nowhere in the output or the errors" "$( (run; cat "$work/err") 2>&1 | grep -c PLANTED-SECRET-VALUE || true)" '0'
rec web "$G" ""; vcl ""; echo '{"items":[]}' > $FIX/consoles.json

# what the program says about the consoles (blueprint-console-levels): it counts for 15 minutes. Each row has its own planted fault below.
lev() { jq -nc --arg t "$1" '{data:{openstack:({clientId:"keystone",mark:"gold",enforced:"yes"} + (if $t == "" then {} else {checkedAt:$t} end) | tojson)}}' > $FIX/levels.json; }
levrow() { rm -f $FIX/levels.json $FIX/levels.fail; want='[["yes","notVerified"],1]'
  case "$1" in
    lev-current)  lev 2027-01-15T07:45:00Z; want='[["yes","current"],0]';;
    lev-stopped)  lev 2027-01-15T07:44:59Z;;
    lev-ahead)    lev 2027-01-15T08:01:01Z;;
    lev-near)     lev 2027-01-15T08:01:00Z; want='[["yes","current"],0]';;
    lev-no-time)  lev "";;
    lev-absent)   want='[[null,"absent"],1]';;
    lev-refused)  echo "Error from server (Forbidden)" > $FIX/levels.fail; want='[[null,"unreadable"],0]';;
  esac
  got="$(CONSOLE_LEVELS_NS=krateo-system run | jq -sc '[(.[] | select(.event=="krateo.gate.levels") | [.enforced,.state]), (.[] | select(.event=="krateo.gate.run") | .levelsNotCurrent)]')"; }
levrows="lev-current lev-stopped lev-ahead lev-near lev-no-time lev-absent lev-refused"
for r in $levrows; do levrow $r; check "levels: $r" "$got" "$want"; done
check "levels that cannot be read make the run unknown" "$(CONSOLE_LEVELS_NS=krateo-system run | line krateo.gate.run | jq -c .result)" '"unknown"'
rm -f $FIX/levels.fail
check "switched off, the levels are not read and not mentioned" "$(run | jq -sc '[.[] | select(.event=="krateo.gate.levels")] | length')" 0
# <row>: its name when $got holds both parts, the lines and the run line's counts; else the program did not get to its end, and that is no proof of a planted fault
ended() { if echo "$got" | jq -e 'length == 2' >/dev/null 2>&1; then echo "$1"; else echo "$1(no run line)"; fi; }
# <what is changed> <wrong answer>: counts only with the very answer the planted fault gives; the right answer, or none because the program broke, is a FAIL
killed() { if [ "$got" = "$2" ]; then echo "ok   control $1 killed"; else echo "FAIL control $1: got '$got', the planted fault gives '$2'"; fail=1; fi; }
plant_lev() { # <row> <what is changed> <sed-expression>: exactly this row is red
  sed "$3" "$files/evaluate.jq" > "$work/planted.jq"
  if cmp -s "$files/evaluate.jq" "$work/planted.jq"; then echo "FAIL control $2: the change did not apply"; fail=1; return; fi
  local r red=""; for r in $levrows; do EVALUATE_JQ="$work/planted.jq" levrow $r; [ "$got" = "$want" ] || red="$red $(ended "$r")"; done
  if [ "$red" = " $1" ]; then echo "ok   control: $2: exactly '$1' is red"; else echo "FAIL control $2: red are:$red, expected $1"; fail=1; fi; }
plant_lev lev-stopped "an old answer counts"             's/elif \$in.now - \$t > 900 then "notVerified"//'
plant_lev lev-current "the limit is shorter"             's/\$in.now - \$t > 900/$in.now - $t > 899/'
plant_lev lev-ahead   "an answer from the future counts" 's/elif \$t - \$in.now > 60 then "notVerified"//'
plant_lev lev-near    "a clock a minute ahead is refused" 's/\$t - \$in.now > 60/$t - $in.now > 59/'
plant_lev lev-no-time "an answer without a time counts"  's/(if \$t == null then "notVerified" elif/(if $t == null then "current" elif/'
plant_lev lev-absent  "a missing ConfigMap is not counted" 's/IN("notVerified", "absent")/IN("notVerified")/'
plant_lev lev-refused "an unreadable ConfigMap is absent" 's/then {event: "krateo.gate.levels", state: \$l.read}/then {event: "krateo.gate.levels", state: "absent"}/'
rm -f $FIX/levels.json $FIX/levels.fail

# planted controls: a changed program must be caught by the cases above
plant() { # name sed-expression; the case below is run against the changed program and must give the wrong answer the change makes
  sed "$2" "$files/evaluate.jq" > "$work/planted.jq"
  if cmp -s "$files/evaluate.jq" "$work/planted.jq"; then echo "FAIL control $1: the change did not apply"; fail=1; return; fi
  rec web "$G"; slots3 ""
  got=$(EVALUATE_JQ="$work/planted.jq" bash "$files/check.sh" 2>/dev/null | line krateo.gate.record | jq -c .state)
  killed "$1" '"placed"'
}
plant_one() { # name sed-expression: the cases that must kill it are named in the check text
  sed "$2" "$files/evaluate.jq" > "$work/planted.jq"
  if cmp -s "$files/evaluate.jq" "$work/planted.jq"; then echo "FAIL control $1: the change did not apply"; fail=1; return; fi
  case "$1" in
    *stale*) st '\"at\":\"2027-01-15T07:50:00Z\",\"abstained\":\"\",\"missing\":0,\"findings\":[]'; wrong='"ok"'; q='.result'; ev=krateo.gate.writer;;
    *future*) st '\"at\":\"2027-01-15T08:05:00Z\",\"abstained\":\"\",\"missing\":0,\"findings\":[]'; wrong='"ok"'; q='.result'; ev=krateo.gate.writer;;
    *invalid*) rec web 'not json {'; wrong='0'; q='.invalid'; ev=krateo.gate.run;;
    *missing*) slots3 ""; rm "$FIX/slot-krateo-bp-gate-slot-02.json"; wrong='0'; q='.missingSeen'; ev=krateo.gate.writer;;
  esac
  got=$(EVALUATE_JQ="$work/planted.jq" bash "$files/check.sh" 2>/dev/null | line $ev | jq -c "$q")
  killed "$1" "$wrong"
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
  killed "$1" '"ok"'
  status_ok; rec web "$G"; slots3 ""
}
plant_console "a missing client is read as ok" 's/elif (\$c.found \/\/ "") == "none" then "clientMissing"/elif ($c.found \/\/ "") == "none" then "ok"/'
plant_row() { # <row> <what is changed> <sed-expression>: with the changed program exactly this row of the consoles is red, every other one stays right
  sed "$3" "$files/evaluate.jq" > "$work/planted.jq"
  if cmp -s "$files/evaluate.jq" "$work/planted.jq"; then echo "FAIL control $2: the change did not apply"; fail=1; return; fi
  red=""
  for r in $rows; do EVALUATE_JQ="$work/planted.jq" row $r; [ "$got" = "$want" ] || red="$red $(ended "$r")"; done
  check "control: $2: exactly the row '$1' is red" "$red" " $1"
}
plant_row reported   "only fixed names are known"                       's/and \.consoleName == \$name)/and .consoleName == $name and (.consoleName | IN("keystone", "grid")))/'
plant_row unreported "a name nobody reports is left out"                's/\(select(named and .blueprint == \$r and .consoleName == \)\$name)/\1(if $name == "planted" then "keystone" else $name end))/'
plant_row keystone   "the name keystone is not known"                   's/def markName: if . == "horizon" then "keystone" else . end;/def markName: if . == "horizon" then "keystone" elif . == "keystone" then "x" else . end;/'
plant_row horizon    "the former name is no longer known"               's/def markName: if . == "horizon" then "keystone" else . end;/def markName: .;/'
plant_row foreign    "whose report it is does not matter"               's/select(named and \.blueprint == \$r and /select(named and /'
plant_row not-again  "a level that is not confirmed is read as ok"      's/then "notConfirmed"/then "ok"/'
plant_row outdated   "a report without names counts for every record"   's/select(named and \(.*\))\] as \$mine/select((named | not) or (\1))] as $mine/'
plant_row outdated   "a report without names is not reported"           's/select(named | not) | {event/select(false) | {event/'
plant_row empty      "an empty list is left out"                        's/elif (\$mine | length) == 0 then/elif ($mine | length) == 0 and ($in.consoles.items | length) == 0 then empty elif ($mine | length) == 0 then/'
plant_row unused     "a customer without the sign-in is a fault"        's/ elif (\$c.found \/\/ "") == "unused" then "unused"//'
plant_row no-rule     "no rule in the chart counts as a rule"            's/elif \$g.expected == null then null/elif $g.expected == null then 0/'
plant_row no-policy   "a missing policy counts as a rule"                's/elif \$g.policy == null then null/elif $g.policy == null then 0/'
plant_row no-binding  "a missing binding counts as a rule"               's/elif \$g.binding == null then null/elif $g.binding == null then 0/'
plant_row not-binding "any binding counts, whatever it does"             's/ and ((.validationActions \/\/ \[\]) | index("Deny")) != null//'
plant_row edited      "any policy of that name counts"                   's/{failurePolicy, variables, validations} == (\$e | {failurePolicy, variables, validations})/true/'
plant_row earlier     "the time of the report does not matter"           's/<= \$since + 60 then "notVerified"/< 0 then "notVerified"/'
status_ok; rec web "$G"; slots3 ""
plant "a gate in no slot is read as placed" 's/else "notPlaced" end/else "placed" end/'
exit $fail
