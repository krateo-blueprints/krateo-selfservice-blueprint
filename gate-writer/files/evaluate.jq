# Turns what check.sh read into the lines of one run (jq -c, one JSON object per output), ending with ONE run line that sums the run up. Input, one object:
#   now            epoch seconds
#   run            an id of this run (the pod name of the Job): it is in every line, so lines can be grouped; the Alerts count RUN lines, one per run
#   params         {abstainAfterSeconds, staleAfterSeconds}
#   writer         {read: ok|absent|unreadable, status: <parsed gate-writer-status or null>}
#   releases       {read, keys: [<record>.<capability>], all: true while the key `all` carries a reason (every gate is released), reason: that text, one line of at most 200 characters}
#   slots          [{name, read: ok|missing|unreadable, owner}]      (the policy of each slot, by name)
#   records        {read: ok|unreadable, items: [{name, data}]}      (the ConfigMaps of the records namespace, name without prefix)
#   levels         the platform's levels map {<requiresAcr key>: {acr, group}}
#   consoles       {read: ok|unreadable, items: [{namespace, name, created, blueprint, consoleName, console}]}   the console reports: whose console it is (the name of the
#                  blueprint's record), the console's name, and console = the four strings of a customer's console client as JSON text; nothing else is ever read
#   guard          {read: ok|unreadable, expected: <spec of the policy for who may write a report, null when the chart has none>, policy, binding}   the last two as
#                  {created, deleted, spec}, or null when the object is not there
#   consoleLevels  {read: ok|absent|unreadable|off, items: [{record, enforced, checkedAt}]}   what the program wrote for the portal (blueprint-console-levels)
# Nothing here copies a field it was not given. A thing that could not be read is its own result ("unreadable"), never "ok". A status that is old, or has no
# time, or a time more than a minute ahead of the check's clock (a clock that is wrong), is "stale", never "ok": a program that is stopped, crash-looping or hung leaves its last status behind, and that must not read as healthy.

def secs($t): (try ($t | fromdateiso8601) catch null);

def approved: select((.data["approved.digest"] // "") != "");
# The consoles this platform has are the ones the reports name; there is no list here. A report counts for one record only, the one it names as its blueprint, and
# only under the console's name it carries. A report without both names (written by an earlier version of the chart) counts for no record.
def named: (.blueprint // "") != "" and (.consoleName // "") != "";
# the console's name in an approved mark (the clientId of the blueprint contract). `horizon` is the former name of `keystone`, accepted for one version only:
# the version after the one that brings `keystone` takes it out here, together with the label chart/templates/_console-state.tpl still accepts.
def markName: if . == "horizon" then "keystone" else . end;
# The time from which every report was written under the rule for who may write one, null when there is no such rule or it is not the one the chart renders: a policy
# judges writes, not what is there already. A minute is added below, the time an API server may need to know the policy.
def sameRule($e): (.matchConstraints // {}) as $m | {failurePolicy, variables, validations} == ($e | {failurePolicy, variables, validations})
  and ($m | {namespaceSelector, resourceRules}) == ($e.matchConstraints | {namespaceSelector, resourceRules})
  and ($m.objectSelector // {}) == {} and ($m.excludeResourceRules // []) == [] and (.matchConditions // []) == [] and .paramKind == null;
def denies: .policyName == "krateo-console-reports-writers" and ((.validationActions // []) | index("Deny")) != null and .matchResources == null and .paramRef == null;
def guardSince: . as $g
  | if $g.read != "ok" then null
    elif $g.expected == null then null
    elif $g.policy == null then null
    elif $g.binding == null then null
    elif $g.policy.deleted != null or $g.binding.deleted != null then null
    elif ($g.binding.spec | denies | not) then null
    elif ($g.policy.spec | sameRule($g.expected) | not) then null
    else [secs($g.policy.created // ""), secs($g.binding.created // "")] | if any(. == null) then null else max end end;
# the declaration of a record: ok false when it is present and cannot be used as a list of gates, each with a capability
def console: (try (.data["approved.console"] | fromjson) catch null) | if type == "object" then . else null end;
def declaration:
  (.data["approved.gate"] // "") as $g
  | if $g == "" then {ok: true, list: []}
    else (try ($g | fromjson) catch null) as $p
         | if ($p | type) == "array" and ($p | all(.[]; type == "object" and ((.capability // "") | type == "string" and . != "")))
           then {ok: true, list: $p} else {ok: false, list: []} end
    end;

. as $in
| ($in.params.abstainAfterSeconds // 600) as $abstainAfter
| ($in.params.staleAfterSeconds // 300) as $staleAfter
| ($in.run // "") as $run
# ---- the writer: its status line
| ($in.writer) as $w
| ($w.status // {}) as $s
| secs($s.at // "") as $at
| (if $at == null then null else ($in.now - $at) end) as $age
| ($w.read == "ok" and ($age == null or $age > $staleAfter or $age < -60)) as $stale
| (if $w.read == "unreadable" then "unreadable" elif $w.read == "absent" then "absent"
   elif $stale then "stale"
   elif (($s.abstained // "") != "") then "abstaining" else "ok" end) as $wres
| (if $wres == "abstaining" and (secs($s.abstainingSince // "") != null) then ($in.now - secs($s.abstainingSince)) else 0 end) as $abst
| ([($s.findings // [])[] | (.Reason // .reason // "")] | map(select(. != "")) | unique) as $reasons
# the slots as the check reads them itself, so a missing slot is seen while the program is down too
| ($in.slots | map(select(.read == "missing")) | length) as $missOwn
| (($s.missing // 0) | if . > $missOwn then . else $missOwn end) as $missing
| ($reasons | map(select(. == "SlotChangedByHand" or . == "BindingChangedByHand" or . == "ForeignObject" or . == "SlotsFull"))) as $bad
| ($in.releases.all == true) as $all
# the reason a person wrote, and since when (the program's status knows that; null while it has not said so)
| (if $all then ($in.releases.reason // "") else null end) as $allReason
| (if $all and secs($s.allReleasedSince // "") != null then $s.allReleasedSince else null end) as $allSince
| ($in.records.read != "ok" or ($in.slots | any(.read == "unreadable")) or $w.read == "unreadable") as $recUnreadable
| [
    {event: "krateo.gate.writer", result: $wres, ageSeconds: $age, staleAfterSeconds: $staleAfter, abstainingSeconds: $abst,
     abstainedTooLong: ($wres == "abstaining" and $abst > $abstainAfter),
     missing: $missing, missingSeen: $missOwn, allReleased: $all, findings: $reasons, badFindings: $bad},

    # ---- every approved gate has a slot (the program writes it within one interval; the Alert waits for waitRuns runs); a declaration that cannot be used is its own state
    ( ($in.slots | map(select(.owner != null and .owner != "") | .owner) | unique) as $placed
      | ($in.releases.keys // []) as $rel
      | if $recUnreadable then {event: "krateo.gate.record", result: "unreadable"}
        else
          ( [ $in.records.items[] | approved | select((declaration).ok | not) | .name ] ) as $badOwn
          | ( [ ($s.findings // [])[] | select((.Reason // .reason // "") == "InvalidGate") | (.Record // .record // "") | select(. != "") ] ) as $badProg
          | (($badOwn + $badProg) | unique) as $invalid
          | ($invalid[] | {event: "krateo.gate.record", record: ., state: "invalid"}),
            ( $in.records.items[] | approved | .name as $r | select($invalid | index($r) | not) | (declaration).list[] | (.capability // "") as $c
              | ($r + "/" + $c) as $owner
              | {event: "krateo.gate.record", record: $r, capability: $c,
                 state: (if $all or ($rel | index($r + "." + $c)) != null then "released" elif ($placed | index($owner)) != null then "placed" else "notPlaced" end)} )
        end ),
    # ---- the consoles: one line per approved record that carries a console and per report of that console. The state is the one of the customer's last render: the
    # report has no time of its own. A customer whose report is missing gives no line while other customers have one.
    # `ok` needs a report that was written under the rule for who may write one; without it the same report is `notVerified`.
    ( ($in.levels // {}) as $levels | ($in.guard // {} | guardSince) as $since
      | if $in.records.read != "ok" then empty
        else $in.records.items[] | approved | .name as $r | (console) as $con | select($con != null)
             | ($levels[$con.requiresAcr // ""].acr // null) as $want
             | ($con.clientId // "" | tostring | markName) as $name
             | [$in.consoles.items[] | select(named and .blueprint == $r and .consoleName == $name)] as $mine
             | if $in.consoles.read == "unreadable" then {event: "krateo.gate.console", record: $r, state: "unreadable"}
               elif ($mine | length) == 0 then
                 {event: "krateo.gate.console", record: $r, console: ($con.clientId // "" | tostring | .[0:63]), state: "unknownConsole"}
               else $mine[] as $v
                 | (try ($v.console | fromjson) catch null) as $c0
                 | (if ($c0 | type) == "object" then $c0 else null end) as $c
                 | {event: "krateo.gate.console", record: $r, customer: ($v.namespace + "/" + $v.name),
                    state: (if $c == null then "unreadable"
                            elif ($c.found // "") == "unused" then "unused"
                            elif $want == null then "unknownLevel"
                            elif ($c.found // "") == "none" then "clientMissing"
                            elif ($c.found // "") == "many" then "clientAmbiguous"
                            elif ($c.found // "") == "mismatch" then "clientMismatch"
                            elif ($c.found // "") != "yes" then "unreadable"
                            elif ($c.written // "") != $want then "levelDiffers"
                            elif ($c.confirmed // "") != $want then "notConfirmed"
                            elif $since == null or (secs($v.created // "") // 0) <= $since + 60 then "notVerified"
                            else "ok" end)}
               end
        end ),
    # a report without the two names is out of date: it says nothing about any record, and that is said, once per customer, while a record asks for a console
    ( if $in.records.read == "ok" and any($in.records.items[] | approved; console != null) then
        $in.consoles.items[] | select(named | not) | {event: "krateo.gate.console", customer: (.namespace + "/" + .name), state: "reportOutdated"}
      else empty end ),
    # ---- what the program says about a console counts for as long as every reader lets it count: a time that is missing, older than 15 minutes or more than a minute
    # ahead is `notVerified`, whatever the answer was. The program renews the time every 5 minutes, so this is a program that is stopped or cannot judge.
    ( ($in.consoleLevels // {read: "off", items: []}) as $l
      | if $l.read == "off" then empty
        elif $l.read != "ok" then {event: "krateo.gate.levels", state: $l.read}
        else $l.items[] | secs(.checkedAt // "" | tostring) as $t
          | {event: "krateo.gate.levels", record, enforced: (.enforced // "" | tostring | .[0:20]), ageSeconds: (if $t == null then null else $in.now - $t end),
             state: (if $t == null then "notVerified" elif $in.now - $t > 900 then "notVerified" elif $t - $in.now > 60 then "notVerified" else "current" end)}
        end )
  ] as $ev
# ---- the run line: one per run, what the Alerts count
| ($in.writer.read == "unreadable" or $in.records.read == "unreadable" or ($in.slots | any(.read == "unreadable")) or $in.consoles.read == "unreadable" or $in.guard.read == "unreadable" or $in.consoleLevels.read == "unreadable") as $unread
| ($ev | map(select(.event == "krateo.gate.record" and .state == "notPlaced")) | length) as $np
| ($ev | map(select(.event == "krateo.gate.record" and .state == "invalid")) | length) as $inv
| ($ev | map(select(.event == "krateo.gate.console" and (.state | IN("clientMissing", "clientAmbiguous", "clientMismatch", "levelDiffers", "unknownLevel")))) | length) as $conBad
| ($ev | map(select(.event == "krateo.gate.console" and (.state | IN("notConfirmed", "unreadable", "reportOutdated")))) | length) as $conWait
# an approved mark for a console that no report of its blueprint names: a fact about the record, said here and in its own line. No Alert counts it: an approver may approve such a mark.
| ($ev | map(select(.event == "krateo.gate.console" and .state == "unknownConsole")) | length) as $conUnknown
# a report at the right level that nothing vouches for. No Alert counts it: the rule for who may write a report is off by default.
| ($ev | map(select(.event == "krateo.gate.console" and .state == "notVerified")) | length) as $conUnverified
# an answer of the program that no reader may use any more, or no ConfigMap at all. No Alert counts it: a stopped program has its own, and readers fall back to notVerified.
| ($ev | map(select(.event == "krateo.gate.levels" and (.state | IN("notVerified", "absent")))) | length) as $levOld
| ($ev[] | . + {run: $run}),
  {event: "krateo.gate.run", run: $run, result: (if $unread then "unknown" else "success" end),
   writerResult: $wres, stale: $stale, abstainedTooLong: ($wres == "abstaining" and $abst > $abstainAfter),
   slotsTrouble: ($missing > 0 or ($bad | length) > 0), notPlaced: $np, invalid: $inv, consoleNotOk: $conBad, consoleNotConfirmed: $conWait, consoleUnknown: $conUnknown, consoleNotVerified: $conUnverified, levelsNotCurrent: $levOld,
   allReleased: $all, allReleasedReason: $allReason, allReleasedSince: $allSince,
   unreadable: ($unread or $wres == "absent")}
