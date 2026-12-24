# One line per clean-up policy: has it run within overdueAfterRuns runs of its own schedule? Pure function of its inputs, run by
# check.sh as
#   jq -nc -L <dir of access.jq> -f evaluate.jq --slurpfile lists <file of {"items":[...]} documents, one per kind>
#      --slurpfile answers <file of {key, answer} lines> --argjson runs N --argjson now <epoch seconds>
# Output: one flat JSON object per policy, in list order, nothing else. A value that cannot be read is never "ok".
# Kyverno 1.19.2 may stop sweeping after a failed sweep; status.lastExecutionTime then stops moving, so an old (or missing) value is
# the stopped state. A policy that never ran counts from its creationTimestamp.
# result: ok | overdue | never_ran | not_permitted | suspended | unknown. Bad = everything except ok and suspended (check.sh counts them).
#   overdue    it has run before, and the last run is older than overdueAfterRuns schedule periods
#   never_ran  it has never run, and it is older than overdueAfterRuns schedule periods (a younger one is ok: not due yet)
#   not_permitted  the clean-up controller may not `list` or not `delete` something the policy matches (answers of a
#              SubjectAccessReview per question, see access.jq). Kyverno skips a kind it may not list and counts the run as successful, so
#              such a policy has a fresh lastExecutionTime and deletes nothing. It wins over overdue and never_ran (it names the cause);
#              overdue_seconds still carries the schedule's own lateness. detail names what is denied
#   suspended  spec.suspend is true: it is expected not to run (Kyverno 1.19.2 has no such field; the check honours it if a later one does)
#   unknown    the schedule is a shape this check does not judge, or a time cannot be read: never read as ok
# overdue_seconds: how long past the limit (0 when ok, suspended or unknown).

include "access";

# RFC 3339 time -> epoch seconds; null or empty stays null; text that does not parse is "bad".
def ts: if . == null or . == "" then null
        elif type != "string" then "bad"
        else (sub("\\.[0-9]+Z$"; "Z") | try fromdateiso8601 catch "bad") end;

# seconds between two runs of a cron schedule, or null for a shape that is not judged (names, lists, ranges, @macros, odd steps)
def period:
  if type != "string" then null
  elif test("^\\* \\* \\* \\* \\*$") then 60
  elif test("^\\*/[0-9]+ \\* \\* \\* \\*$") then (capture("^\\*/(?<n>[0-9]+)").n | tonumber) as $n | if $n >= 1 and $n <= 59 then $n * 60 else null end
  elif test("^[0-9]+ \\* \\* \\* \\*$") then 3600
  elif test("^[0-9]+ \\*/[0-9]+ \\* \\* \\*$") then (capture("^[0-9]+ \\*/(?<n>[0-9]+)").n | tonumber) as $n | if $n >= 1 and $n <= 23 then $n * 3600 else null end
  elif test("^[0-9]+ [0-9]+ \\* \\* \\*$") then 86400
  elif test("^[0-9]+ [0-9]+ \\* \\* [0-9]+$") then 604800
  elif test("^[0-9]+ [0-9]+ [0-9]+ \\* \\*$") then 2678400
  else null end;

# the answers of the rights questions: {key: "allowed" | "denied" | "error"}; a question with no answer is as good as an error
($answers | map({(.key): .answer}) | add // {}) as $amap
| def qtext: .verb + " " + .resource + (if .subresource != "" then "/" + .subresource else "" end) + (if .group != "" then "." + .group else "" end)
    + (if .namespace == "" then " cluster-wide" else " in " + .namespace end);
$lists[].items[]?
| . as $p
| (.spec.schedule // "") as $sched
| ($sched | period) as $period
| (.status.lastExecutionTime | ts) as $last
| (.metadata.creationTimestamp | ts) as $created
| (($last // $created)) as $ref
| (if .spec.suspend == true then {result: "suspended", overdue_seconds: 0}
   elif $period == null then {result: "unknown", detail: "schedule_not_judged", overdue_seconds: 0}
   elif $ref == null or $ref == "bad" or $last == "bad" or $created == "bad" then {result: "unknown", detail: "time_unreadable", overdue_seconds: 0}
   else ($now - $ref) as $age | ($period * $runs) as $limit
     | if $age > $limit then {result: (if $last == null then "never_ran" else "overdue" end), overdue_seconds: ($age - $limit)}
       else {result: "ok", overdue_seconds: 0} end
   end) as $r
| (if .spec.suspend == true then [] else policyQuestions end) as $qs
| (if $qs == null then [] else [$qs[] | select($amap[.key] == "denied")] end) as $denied
| (if $qs == null then [] else [$qs[] | select(($amap[.key] // "error") | . != "allowed" and . != "denied")] end) as $unread
| (if $r.result == "suspended" or $r.result == "unknown" then $r
   elif ($denied | length) > 0 then {result: "not_permitted", overdue_seconds: $r.overdue_seconds, detail: ("the clean-up controller may not " + ($denied | map(qtext) | join("; ")) | .[0:300])}
   elif $qs == null and $r.result == "ok" then {result: "unknown", detail: "namespaces_not_named", overdue_seconds: 0}
   elif ($unread | length) > 0 and $r.result == "ok" then {result: "unknown", detail: "access_not_read", overdue_seconds: 0}
   else $r end) as $f
| {event: "krateo.cleanup.policy", kind: ($p.kind // "unknown"), namespace: ($p.metadata.namespace // ""), name: $p.metadata.name,
   result: $f.result, overdue_seconds: $f.overdue_seconds, schedule: $sched, last_run: (.status.lastExecutionTime // "")}
  + (if $f.detail then {detail: $f.detail} else {} end)
