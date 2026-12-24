#!/usr/bin/env bash
# The check's script (files/check.sh with files/evaluate.jq) against a fake kubectl, no cluster: the truth table of the check.
# Needs bash, jq and timeout. Run from the chart's folder or the repository root:  bash clean-up-check/tests/script.sh
# Each case sets what the fake kubectl serves, runs the script at a fixed clock, and compares the policy lines, the run line and the
# exit status. The fake kubectl fails any call that carries --request-timeout (the script bounds calls from outside with timeout).
set -u
HERE=$(cd "$(dirname "$0")" && pwd); FILES=$HERE/../files
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; mkdir -p "$T/bin"
cat > "$T/bin/kubectl" <<'K'
#!/usr/bin/env bash
# fake kubectl. FIX = fixture dir: groups.json (/apis), version.json (/apis/policies.kyverno.io/v1), <resource>.json (list),
# <resource>.fail (the list exits 1 with this text), discovery.fail (every --raw read exits 1), hang (any call sleeps)
for a in "$@"; do case "$a" in --request-timeout*) echo "fake kubectl: --request-timeout is not allowed" >&2; exit 97;; esac; done
[ -f "$FIX/hang" ] && sleep 30
if [ "$1" = get ] && [ "$2" = --raw ]; then
  [ -f "$FIX/discovery.fail" ] && exit 1
  case "$3" in /apis) cat "$FIX/groups.json";; /apis/policies.kyverno.io/v1) cat "$FIX/version.json";; *) exit 1;; esac; exit 0
fi
if [ "$1" = create ]; then
  [ -f "$FIX/sar.fail" ] && { echo "Error from server (Forbidden): subjectaccessreviews is forbidden" >&2; exit 1; }
  body=$(cat); printf '%s\n' "$body" >> "$FIX/sar.calls"
  [ "$(printf '%s' "$body" | jq -r .spec.user)" = "system:serviceaccount:kyverno:kyverno-cleanup-controller" ] || { echo "fake kubectl: wrong user in the review" >&2; exit 1; }
  key=$(printf '%s' "$body" | jq -r '.spec.resourceAttributes | .verb + "|" + .group + "|" + (.resource + (if .subresource != "" then "/" + .subresource else "" end)) + "|" + .namespace')
  if [ -f "$FIX/sar.deny" ] && grep -qxF "$key" "$FIX/sar.deny"; then echo '{"status":{"allowed":false}}'; else echo '{"status":{"allowed":true}}'; fi
  exit 0
fi
if [ "$1" = get ]; then r=${2%%.*}
  [ -f "$FIX/$r.fail" ] && { cat "$FIX/$r.fail" >&2; exit 1; }
  cat "$FIX/$r.json"; exit 0; fi
echo "fake kubectl: unexpected call: $*" >&2; exit 1
K
chmod +x "$T/bin/kubectl"
NOW=1800000000
iso() { date -u -r $(( NOW - $1 )) +%FT%TZ 2>/dev/null || date -u -d @$(( NOW - $1 )) +%FT%TZ; }
item() { # kind namespace(-) name schedule lastAgoSeconds|none createdAgoSeconds [suspend]
  local last="" sus="" ns=""; [ "$5" = none ] || last=", \"lastExecutionTime\": \"$(iso "$5")\""
  [ -z "${7:-}" ] || sus=", \"suspend\": $7"; [ "$2" = - ] || ns=", \"namespace\": \"$2\""
  echo "{\"kind\":\"$1\",\"metadata\":{\"name\":\"$3\"$ns,\"creationTimestamp\":\"$(iso "$6")\"},\"spec\":{\"schedule\":\"$4\"$sus},\"status\":{\"x\":1$last}}"
}
with_rules() { # policy-json rules-json [namespaceSelector-json]
  printf '%s' "$1" | jq -c --argjson r "$2" --argjson s "${3:-null}" '.spec.matchConstraints = {resourceRules: $r} + (if $s == null then {} else {namespaceSelector: $s} end)'; }
CM='[{"apiGroups":[""],"apiVersions":["v1"],"resources":["configmaps"]}]'
calls() { [ -f "$T/fix/sar.calls" ] && wc -l < "$T/fix/sar.calls" | tr -d ' ' || echo 0; }
expect_calls() { if [ "$(calls)" = "$2" ]; then echo "PASS: $1 ($2 reviews asked)"; else echo "FAIL: $1: $(calls) reviews asked, wanted $2"; BAD=1; fi; }
list() { local IFS=,; echo "{\"items\":[$*]}"; }
fresh() { rm -rf "$T/fix"; mkdir -p "$T/fix"
  echo '{"groups":[{"name":"policies.kyverno.io","preferredVersion":{"version":"v1"}}]}' > "$T/fix/groups.json"
  echo '{"resources":[{"name":"deletingpolicies"},{"name":"namespaceddeletingpolicies"},{"name":"deletingpolicies/status"}]}' > "$T/fix/version.json"
  list > "$T/fix/deletingpolicies.json"; list > "$T/fix/namespaceddeletingpolicies.json"; }
BAD=0
# run NAME EXPECTED_RC EXPECTED_JSON_LINES   (the expected lines are what the script prints, as compact JSON, one per line, in order)
run() {
  local out rc want; out=$(FIX=$T/fix KUBECTL=$T/bin/kubectl WORK_DIR=$T/work EVALUATE_JQ=${EVAL:-$FILES/evaluate.jq} NOW_EPOCH=$NOW \
    KUBECTL_TIMEOUT=${KT:-10} CLEANUP_SA=kyverno-cleanup-controller CLEANUP_NS=kyverno JQ_DIR=$FILES sh "$FILES/check.sh" 2>"$T/err"); rc=$?
  want=$(printf '%s\n' "$3" | jq -c . 2>/dev/null)
  if [ "$rc" = "$2" ] && [ "$(printf '%s\n' "$out" | jq -c . 2>/dev/null)" = "$want" ]; then echo "PASS: $1"
  else echo "FAIL: $1 (exit $rc, wanted $2)"; echo "  got:    $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-600)"; echo "  wanted: $(printf '%s' "$want" | tr '\n' ' ' | cut -c1-600)"; head -3 "$T/err"; BAD=1; fi
  rm -rf "$T/work"
}
P() { # kind ns name result overdue schedule last(ago|none) [detail]
  local last=""; [ "$7" = none ] || last=$(iso "$7")
  jq -nc --arg k "$1" --arg n "$2" --arg m "$3" --arg r "$4" --argjson o "$5" --arg s "$6" --arg l "$last" --arg d "${8:-}" \
   '{event:"krateo.cleanup.policy",kind:$k,namespace:$n,name:$m,result:$r,overdue_seconds:$o,schedule:$s,last_run:$l} + (if $d != "" then {detail:$d} else {} end)'; }
R() { # result read bad [detail]
  jq -nc --arg r "$1" --argjson n "$2" --argjson b "$3" --arg d "${4:-}" '{event:"krateo.cleanup.run",result:$r,read:$n,bad:$b} + (if $d != "" then {detail:$d} else {} end)'; }
N() { printf '%s\n' "$@"; }
ND=NamespacedDeletingPolicy; CD=DeletingPolicy
set_ns() { list "$@" > "$T/fix/namespaceddeletingpolicies.json"; }
set_cl() { list "$@" > "$T/fix/deletingpolicies.json"; }

fresh; run "no policy at all is an answer: success, read 0" 0 "$(R success 0 0)"
fresh; echo '{"groups":[{"name":"metrics.k8s.io","preferredVersion":{"version":"v1beta1"}}]}' > "$T/fix/groups.json"
run "Kyverno's group not served: kinds_not_served, an answer" 0 "$(R kinds_not_served 0 0)"
fresh; echo '{"resources":[]}' > "$T/fix/version.json"
run "group served without the two kinds: kinds_not_served" 0 "$(R kinds_not_served 0 0)"
fresh; echo '{"resources":[{"name":"deletingpolicies"}]}' > "$T/fix/version.json"; set_cl "$(item $CD - t '* * * * *' 60 7200)"
run "only the cluster kind served: that one is read" 0 "$(N "$(P $CD '' t ok 0 '* * * * *' 60)" "$(R success 1 0)")"
fresh; set_ns "$(item $ND zd req '* * * * *' 60 7200)"
run "fresh run, every minute: ok" 0 "$(N "$(P $ND zd req ok 0 '* * * * *' 60)" "$(R success 1 0)")"
fresh; set_ns "$(item $ND zd req '* * * * *' 170 7200)"
run "just inside three runs: ok" 0 "$(N "$(P $ND zd req ok 0 '* * * * *' 170)" "$(R success 1 0)")"
fresh; set_ns "$(item $ND zd req '* * * * *' 200 7200)"
run "past three runs: overdue by 20 s, exit 0 (the check worked)" 0 "$(N "$(P $ND zd req overdue 20 '* * * * *' 200)" "$(R success 1 1)")"
fresh; set_ns "$(item $ND zd req '* * * * *' none 7200)"
run "never ran and old: never_ran, counted from creation" 0 "$(N "$(P $ND zd req never_ran 7020 '* * * * *' none)" "$(R success 1 1)")"
fresh; set_ns "$(item $ND zd req '* * * * *' none 2592000)"
run "empty status on a policy 30 days old (it may have run in an earlier life): never_ran, never ok" 0 "$(N "$(P $ND zd req never_ran 2591820 '* * * * *' none)" "$(R success 1 1)")"
fresh; set_ns "$(item $ND zd req '* * * * *' none 100)"
run "never ran but just created: ok, not due yet" 0 "$(N "$(P $ND zd req ok 0 '* * * * *' none)" "$(R success 1 0)")"
fresh; set_cl "$(item $CD - trial '17 3 * * *' 80000 900000)"
run "daily, ran 22 h ago: ok" 0 "$(N "$(P $CD '' trial ok 0 '17 3 * * *' 80000)" "$(R success 1 0)")"
fresh; set_cl "$(item $CD - trial '17 3 * * *' 270000 900000)"
run "daily, ran 75 h ago: overdue by 10800 s" 0 "$(N "$(P $CD '' trial overdue 10800 '17 3 * * *' 270000)" "$(R success 1 1)")"
fresh; set_cl "$(item $CD - t '*/5 * * * *' 800 9000)"
run "every five minutes, 800 s: ok" 0 "$(N "$(P $CD '' t ok 0 '*/5 * * * *' 800)" "$(R success 1 0)")"
fresh; set_cl "$(item $CD - t '*/5 * * * *' 1000 9000)"
run "every five minutes, 1000 s: overdue by 100 s" 0 "$(N "$(P $CD '' t overdue 100 '*/5 * * * *' 1000)" "$(R success 1 1)")"
fresh; set_cl "$(item $CD - t '0 */6 * * *' 70000 900000)"
run "every six hours, 70000 s: overdue by 5200 s" 0 "$(N "$(P $CD '' t overdue 5200 '0 */6 * * *' 70000)" "$(R success 1 1)")"
fresh; set_cl "$(item $CD - odd '@daily' 5 5000)"
run "odd schedule (@daily): unknown, never ok" 0 "$(N "$(P $CD '' odd unknown 0 '@daily' 5 schedule_not_judged)" "$(R success 1 1)")"
fresh; set_cl "$(item $CD - odd '0 9-17 * * 1-5' 5 5000)"
run "odd schedule (ranges): unknown" 0 "$(N "$(P $CD '' odd unknown 0 '0 9-17 * * 1-5' 5 schedule_not_judged)" "$(R success 1 1)")"
fresh; set_cl "$(item $CD - odd '' 5 5000)"
run "empty schedule: unknown" 0 "$(N "$(P $CD '' odd unknown 0 '' 5 schedule_not_judged)" "$(R success 1 1)")"
fresh; set_cl "$(item $CD - sus '* * * * *' 99999 99999 true)"
run "suspended: not judged, not bad" 0 "$(N "$(P $CD '' sus suspended 0 '* * * * *' 99999)" "$(R success 1 0)")"
fresh; set_cl '{"kind":"DeletingPolicy","metadata":{"name":"bt","creationTimestamp":"not a time"},"spec":{"schedule":"* * * * *"},"status":{}}'
run "unreadable creation time: unknown, never ok" 0 "$(jq -nc '{event:"krateo.cleanup.policy",kind:"DeletingPolicy",namespace:"",name:"bt",result:"unknown",overdue_seconds:0,schedule:"* * * * *",last_run:"",detail:"time_unreadable"}')
$(R success 1 1)"
fresh; echo "Error from server (Forbidden): deletingpolicies.policies.kyverno.io is forbidden" > "$T/fix/deletingpolicies.fail"
run "read refused: run unknown, no lines, exit 1" 1 "$(R unknown 0 0 list_deletingpolicies)"
fresh; touch "$T/fix/discovery.fail"
run "discovery fails: run unknown, exit 1" 1 "$(R unknown 0 0 api_discovery)"
fresh; echo "not json" > "$T/fix/deletingpolicies.json"
run "garbage list: unknown list_unreadable" 1 "$(R unknown 0 0 list_unreadable)"
fresh; echo '{"items":null}' > "$T/fix/deletingpolicies.json"
run "items null: unknown, never an empty list" 1 "$(R unknown 0 0 list_unreadable)"
fresh; echo '{"items":[],"metadata":{"continue":"abc"}}' > "$T/fix/deletingpolicies.json"
run "paged list: unknown list_paged" 1 "$(R unknown 0 0 list_paged)"
fresh; set_cl "$(item $CD - t '* * * * *' 60 9000)"; echo "Error from server (Forbidden)" > "$T/fix/namespaceddeletingpolicies.fail"
run "one kind fine, one refused: the whole run is unknown" 1 "$(R unknown 0 0 list_namespaceddeletingpolicies)"
fresh; touch "$T/fix/hang"; KT=1 run "a call that hangs is cut off from outside: unknown, exit 1" 1 "$(R unknown 0 0 api_discovery)"
fresh; set_ns "$(item $ND zd req '* * * * *' 60 7200)"; EVAL=$T/missing.jq run "evaluate program unusable: unknown evaluate" 1 "$(R unknown 0 0 evaluate)"
# --- the rights: may the clean-up controller list AND delete what each policy matches?
fresh; set_ns "$(with_rules "$(item $ND zd req '* * * * *' 60 7200)" "$CM")"
run "rights present: ok" 0 "$(N "$(P $ND zd req ok 0 '* * * * *' 60)" "$(R success 1 0)")"; expect_calls "ok policy asks list and delete" 2
fresh; set_ns "$(with_rules "$(item $ND zd req '* * * * *' 60 7200)" "$CM")"; echo 'list||configmaps|zd' > "$T/fix/sar.deny"
run "may not LIST what it matches, last run fresh: not_permitted" 0 "$(N "$(P $ND zd req not_permitted 0 '* * * * *' 60 'the clean-up controller may not list configmaps in zd')" "$(R success 1 1)")"
fresh; set_ns "$(with_rules "$(item $ND zd req '* * * * *' 30 7200)" "$CM")"; echo 'list||configmaps|zd' > "$T/fix/sar.deny"
run "list refused every minute, so its last run keeps moving: still not_permitted" 0 "$(N "$(P $ND zd req not_permitted 0 '* * * * *' 30 'the clean-up controller may not list configmaps in zd')" "$(R success 1 1)")"
fresh; set_ns "$(with_rules "$(item $ND zd req '* * * * *' 60 7200)" "$CM")"; echo 'delete||configmaps|zd' > "$T/fix/sar.deny"
run "may not DELETE what it matches: not_permitted" 0 "$(N "$(P $ND zd req not_permitted 0 '* * * * *' 60 'the clean-up controller may not delete configmaps in zd')" "$(R success 1 1)")"
fresh; set_ns "$(with_rules "$(item $ND zd req '* * * * *' 60 7200)" "$CM")"; printf 'list||configmaps|zd\ndelete||configmaps|zd\n' > "$T/fix/sar.deny"
run "may do neither: both named" 0 "$(N "$(P $ND zd req not_permitted 0 '* * * * *' 60 'the clean-up controller may not list configmaps in zd; delete configmaps in zd')" "$(R success 1 1)")"
fresh; set_ns "$(with_rules "$(item $ND zd req '* * * * *' 200 7200)" "$CM")"; echo 'list||configmaps|zd' > "$T/fix/sar.deny"
run "not permitted AND overdue: not_permitted wins, the lateness stays" 0 "$(N "$(P $ND zd req not_permitted 20 '* * * * *' 200 'the clean-up controller may not list configmaps in zd')" "$(R success 1 1)")"
fresh; set_ns "$(with_rules "$(item $ND zd req '* * * * *' 60 7200)" "$CM")"; touch "$T/fix/sar.fail"
run "the review cannot be had: unknown, never ok" 0 "$(N "$(P $ND zd req unknown 0 '* * * * *' 60 access_not_read)" "$(R success 1 1)")"
fresh; set_ns "$(with_rules "$(item $ND zd req '* * * * *' 200 7200)" "$CM")"; touch "$T/fix/sar.fail"
run "the review cannot be had and the policy is overdue: still overdue" 0 "$(N "$(P $ND zd req overdue 20 '* * * * *' 200)" "$(R success 1 1)")"
fresh; set_cl "$(with_rules "$(item $CD - sweep '17 3 * * *' 80000 900000)" "$CM")"; echo 'list||configmaps|' > "$T/fix/sar.deny"
run "no namespace selector: asked cluster-wide, denied" 0 "$(N "$(P $CD '' sweep not_permitted 0 '17 3 * * *' 80000 'the clean-up controller may not list configmaps cluster-wide')" "$(R success 1 1)")"
fresh; set_cl "$(with_rules "$(item $CD - sweep '17 3 * * *' 80000 900000)" "$CM" '{"matchLabels":{"kubernetes.io/metadata.name":"layouts"}}')"; echo 'list||configmaps|' > "$T/fix/sar.deny"
run "one namespace named: only that namespace is asked, so a cluster-wide denial does not raise a false alarm" 0 "$(N "$(P $CD '' sweep ok 0 '17 3 * * *' 80000)" "$(R success 1 0)")"; expect_calls "one namespace, list and delete" 2
fresh; set_cl "$(with_rules "$(item $CD - sweep '17 3 * * *' 80000 900000)" "$CM" '{"matchExpressions":[{"key":"kubernetes.io/metadata.name","operator":"In","values":["a","b"]}]}')"; echo 'delete||configmaps|b' > "$T/fix/sar.deny"
run "two namespaces named: the denial in b is named" 0 "$(N "$(P $CD '' sweep not_permitted 0 '17 3 * * *' 80000 'the clean-up controller may not delete configmaps in b')" "$(R success 1 1)")"; expect_calls "two namespaces, list and delete each" 4
fresh; set_cl "$(with_rules "$(item $CD - sweep '17 3 * * *' 80000 900000)" "$CM" '{"matchLabels":{"env":"prod"}}')"
run "a selector that names no namespace by name cannot be asked: unknown" 0 "$(N "$(P $CD '' sweep unknown 0 '17 3 * * *' 80000 namespaces_not_named)" "$(R success 1 1)")"; expect_calls "no review asked" 0
fresh; set_ns "$(with_rules "$(item $ND zd req '* * * * *' 60 7200)" '[{"apiGroups":["*"],"apiVersions":["*"],"resources":["*"]}]')"; echo 'list|*|*|zd' > "$T/fix/sar.deny"
run "wildcards are asked as wildcards" 0 "$(N "$(P $ND zd req not_permitted 0 '* * * * *' 60 'the clean-up controller may not list *.* in zd')" "$(R success 1 1)")"
fresh; set_ns "$(with_rules "$(item $ND zd req '* * * * *' 60 7200)" '[{"apiGroups":[""],"apiVersions":["v1"],"resources":["pods/status"]}]')"
run "a subresource is asked as a subresource" 0 "$(N "$(P $ND zd req ok 0 '* * * * *' 60)" "$(R success 1 0)")"
grep -q '"subresource":"status"' "$T/fix/sar.calls" && echo "PASS: the review carries resource pods and subresource status" || { echo "FAIL: subresource not split"; BAD=1; }
fresh; set_ns "$(with_rules "$(item $ND zd a '* * * * *' 60 7200)" "$CM")" "$(with_rules "$(item $ND zd b '* * * * *' 60 7200)" "$CM")"
run "two policies, same question: asked once" 0 "$(N "$(P $ND zd a ok 0 '* * * * *' 60)" "$(P $ND zd b ok 0 '* * * * *' 60)" "$(R success 2 0)")"; expect_calls "one pair of reviews for two policies" 2
fresh; set_ns "$(with_rules "$(item $ND zd req '* * * * *' 99999 99999 true)" "$CM")"
run "suspended: no review is asked" 0 "$(N "$(P $ND zd req suspended 0 '* * * * *' 99999)" "$(R success 1 0)")"; expect_calls "suspended asks nothing" 0
# planted case: a stopped policy among healthy ones, with the control (all healthy) above
fresh
set_cl "$(item $CD - trial '17 3 * * *' 80000 900000)" "$(item $CD - other '*/5 * * * *' 100 9000)"
set_ns "$(item $ND zd req '* * * * *' 60 7200)" "$(item $ND zd hist '* * * * *' 4000 7200)"
run "planted: only the stopped policy is bad" 0 "$(N "$(P $CD '' trial ok 0 '17 3 * * *' 80000)" "$(P $CD '' other ok 0 '*/5 * * * *' 100)" "$(P $ND zd req ok 0 '* * * * *' 60)" "$(P $ND zd hist overdue 3820 '* * * * *' 4000)" "$(R success 4 1)")"
fresh; set_cl "$(item $CD - odd '@weekly' 5 5000)"; set_ns "$(item $ND zd hist '* * * * *' 4000 7200)"
run "a stopped policy and an unjudged one: both bad, both named" 0 "$(N "$(P $CD '' odd unknown 0 '@weekly' 5 schedule_not_judged)" "$(P $ND zd hist overdue 3820 '* * * * *' 4000)" "$(R success 2 2)")"
echo "--- the script never passes --request-timeout to kubectl:"
! grep -v '^ *#' "$FILES/check.sh" | grep -q -- '--request-timeout' && echo "PASS: no kubectl call carries --request-timeout" || { echo "FAIL: --request-timeout in check.sh"; BAD=1; }
exit $BAD
