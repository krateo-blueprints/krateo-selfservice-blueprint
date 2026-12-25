# Turns what check.sh read into the lines of one run (jq -c, one JSON object per output). Input, one object:
#   now            epoch seconds
#   params         {abstainAfterSeconds}
#   writer         {read: ok|absent|unreadable, status: <parsed gate-writer-status or null>}
#   releases       {read, keys: [<record>.<capability>]}
#   slots          [{name, read: ok|missing|unreadable, owner}]      (the policy of each slot, by name)
#   records        {read: ok|unreadable, items: [{name, data}]}      (the ConfigMaps of the records namespace, name without prefix)
# Nothing here copies a field it was not given. A thing that could not be read is its own result ("unreadable"), never "ok".

def secs($t): (try ($t | fromdateiso8601) catch null);

def approved: select((.data["approved.digest"] // "") != "");
def gates: (try (.data["approved.gate"] | fromjson) catch []) | if type == "array" then . else [] end;

. as $in
| ($in.params.abstainAfterSeconds // 600) as $abstainAfter
# ---- the writer: its status line
| ($in.writer) as $w
| ($w.status // {}) as $s
| (if $w.read == "unreadable" then "unreadable" elif $w.read == "absent" then "absent"
   elif (($s.abstained // "") != "") then "abstaining" else "ok" end) as $wres
| (if $wres == "abstaining" and (secs($s.abstainingSince // "") != null) then ($in.now - secs($s.abstainingSince)) else 0 end) as $abst
| ([($s.findings // [])[] | (.Reason // .reason // "")] | map(select(. != "")) | unique) as $reasons
| {event: "krateo.gate.writer", result: $wres, abstainingSeconds: $abst, abstainedTooLong: ($wres == "abstaining" and $abst > $abstainAfter),
   missing: ($s.missing // 0), findings: $reasons,
   badFindings: ($reasons | map(select(. == "SlotChangedByHand" or . == "BindingChangedByHand" or . == "ForeignObject" or . == "SlotsFull")))},

# ---- every approved gate has a slot (the program writes it within one interval; one run that sees it missing is not yet a fault, the Alert needs two)
( ($in.slots | map(select(.owner != null and .owner != "") | .owner) | unique) as $placed
  | ($in.releases.keys // []) as $rel
  | if $in.records.read != "ok" or ($in.slots | any(.read == "unreadable")) or $w.read == "unreadable"
    then {event: "krateo.gate.record", result: "unreadable"}
    else $in.records.items[] | approved | .name as $r | gates[]? | (.capability // "") as $c
         | ($r + "/" + $c) as $owner
         | {event: "krateo.gate.record", record: $r, capability: $c,
            state: (if ($rel | index($r + "." + $c)) != null then "released" elif ($placed | index($owner)) != null then "placed" else "notPlaced" end)}
    end )
