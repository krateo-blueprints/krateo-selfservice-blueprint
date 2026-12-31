# The audit stage's plan (files/controller.sh, audit_pass), computed from ONE live list of the grants. Every name a record carries comes
# from files/audit-names.json; nothing here names a key.
#
# Input: a GrantList (kubectl get grants -o json).
# Arguments:
#   $n[0]    files/audit-names.json
#   $sc[0]   the declared scopes (SCOPES_FILE)
#   $m[0]    the controller's memory of its previous audit pass, or null: {since, grants: {<uid>: {t, steps}}}
#   $t0      epoch seconds just before the list was requested; $now just after it returned
#   $within  AUDIT_OBSERVE_WITHIN, seconds
#   $actor   the controller's own username: user.name of every record (the only identity the controller has verified)
#   $rid[0]  {<uid>: request id}: krateo.audit.request_id of every step of that grant (files/controller.sh, audit_rid)
# Output: {stamps, grants, memory}
#   stamps   [{name, uid, rv, times: {<step>: <RFC 3339>}}]: the time the controller saw a step that the grant does not time itself, to
#            write on the grant BEFORE any record of that step is built (a record of such a step waits for its time to be on the grant)
#   grants   [{name, uid, rv, created, recorded, records: [{step, id, record}]}]: every grant with a step not yet recorded, newest first
#   memory   what to remember for the next pass
#
# The steps, from the grant's stored state alone (several steps between two passes are all found), by the table `steps` of the names file
# (always; byField: a status field is set; byPhase: the phase the grant is in). templates/grant-policy.yaml reads the same table: a grant is deleted
# only when all of its steps are recorded.
#   requested  always (the grant exists)          approved  status.approvedBy is set
#   denied     phase Denied    revoked  phase Revoked    expired  phase Expired (the controller ended it: at expiresAt, or at once for a scope reason)
# The time of a step, first match wins:
#   status.audit.times.<step>   written by the controller: the end it wrote itself (expired, source "stored"), or the pass that first saw a
#                               decision (approved before activation, denied, revoked; source "observed")
#   requested                   metadata.creationTimestamp (stored)
#   approved                    status.approvedAt, when the controller activated it (stored)
#   otherwise                   observed NOW (a stamp is planned) only when the controller can bound it: it read this grant without the
#                               step in a pass at most $within seconds ago, or the grant was created after the controller's first pass
#                               and at most $within seconds ago; else "unknown" (no timeUnixNano on the record, never today's time). An end
#                               written before the records were on is unknown too: expiresAt says when it was due, not when access ended.
# Every record carries observedTimeUnixNano (the time it was built), whatever its time source: without both a store files it in 1970.
$n[0] as $names | $sc[0] as $scopes | ($m[0] // null) as $mem | ($rid[0] // {}) as $rids |
def epoch: if type == "string" and . != "" then (sub("\\.[0-9]+"; "") | sub("[+]00:00$"; "Z") | try fromdateiso8601 catch null) else null end;
def ns: if . == null then null else "\(.)000000000" end;   # epoch seconds -> unix nanoseconds, a decimal string (never a float)
def has_step($s): any(.[]; . == $s);
def steps:
  (.status // {}) as $st
  | $names.steps.always
    + [$names.steps.byField | to_entries[] | select(($st[.key] // "") != "") | .value]
    + [$names.steps.byPhase[$st.phase // ""] // empty];
def when($g; $mg; $s):
  ($g.status // {}) as $st
  | ((($st.audit // {}).times // {})[$s] | epoch) as $stamp
  | ($g.metadata.creationTimestamp | epoch) as $created
  | if $stamp != null then {t: $stamp, source: (if $s == "expired" then "stored" else "observed" end)}
    elif $s == "requested" then {t: $created, source: "stored"}
    elif $s == "approved" and ($st.approvedAt | epoch) != null then {t: ($st.approvedAt | epoch), source: "stored"}
    else
      ( if $mg != null and ($mg.steps // [] | has_step($s) | not) then $mg.t
        elif $mem != null and $created != null and $created >= $mem.since then $created
        else null end ) as $after
      | if $s != "expired" and $after != null and ($now - $after) <= $within then {t: $now, source: "stamp"} else {t: null, source: "unknown"} end
    end;
def scopecfg($name): first($scopes[] | select(.name == $name)) // null;
# view only when the scope declares it, or binds the chart's own read-only role; change otherwise; nothing when the scope is no longer declared
def access($sc):
  if $sc == null then null
  elif ($sc.access // "") != "" then $sc.access
  elif ($sc.clusterRole // "") == "krateo-break-glass-view" then "view"
  else "change" end;
def kv($k; $v): {key: $names.keys[$k], value: $v};
def str: {stringValue: .};
def boolean: {boolValue: .};
def rfc3339: todate;   # epoch seconds -> RFC 3339 text in UTC (the form the schema takes for not_before and expires_at)
# who took the step, as the grant names it; the grant policy makes each of these the authenticated user who wrote that step (README)
def acted_by($g; $s):
  (if $s == "requested" then $g.spec.requester
   elif $s == "approved" then $g.status.approvedBy
   elif $s == "denied" then $g.status.deniedBy
   elif $s == "revoked" then $g.status.revokedBy
   else "" end) // "";
# the scope the record describes: the declared one, unless it is gone or the grant ended because its scope changed or was removed (the
# values then describe another role than the one the person had); scope and target_namespace go together (both or neither)
def scope_now($g):
  (($g.status // {}).reason // "") as $why
  | if ($why | startswith("ScopeChanged")) or ($why | startswith("ScopeRemoved")) then null else scopecfg($g.spec.scope) end;
# the controller itself took the access away before its time (status.reason says why, at once): a revoke the program did, not an expiry
def ended_early($g; $s): $s == "expired" and ((($g.status // {}).reason // "") != "");
def action_step($g; $s): if ended_early($g; $s) then "revoked" else $s end;
# a person did the step (request, approval, denial) or somebody revoked it: the name is on the record, or its absence is marked
def person_step($g; $s): $s == "requested" or $s == "approved" or $s == "denied" or $s == "revoked";
def record($g; $s; $w):
  ($g.status // {}) as $st
  | action_step($g; $s) as $as
  | acted_by($g; $s) as $by
  | (person_step($g; $s) and $by == "") as $unnamed
  | scope_now($g) as $sc
  | access($sc) as $acc
  | ($st.approvedAt | epoch) as $nb
  | ($st.expiresAt | epoch) as $ea
  | {
      eventName: $names.eventName,
      observedTimeUnixNano: ($now | ns),
      severityNumber: 9,
      severityText: "INFO",
      body: ($names.bodies[$as] | str),
      attributes: [
        kv("eventName"; $names.eventName | str),
        kv("schemaVersion"; $names.schemaVersion | str),
        kv("action"; $names.actions[$as] | str),
        kv("actor"; $actor | str),
        kv("actorClass"; "controller" | str),
        (($g.spec.requester // "") | if . != "" then kv("affectedUser"; str) else empty end),
        (if $by != "" then kv("actedBy"; $by | str), kv("actedBySource"; $names.actedBySource | str) else empty end),
        (if $unnamed then kv("incomplete"; $names.markers.actedByName | str) else empty end),
        # the program itself ended it: neither name nor marker, and this key, a boolean. Sent only once the rights are read back as gone
        # (files/controller.sh, audit_hold).
        (if ended_early($g; $s) then kv("actedByProgram"; true | boolean) else empty end),
        kv("verb"; (if $s == "requested" then "create" else "patch" end) | str),
        kv("outcome"; "success" | str),
        kv("recordPhase"; "result" | str),
        kv("recordId"; ($rids[$g.metadata.uid] // "") | str),
        kv("noTraceContext"; true | boolean),
        kv("preview"; false | boolean),
        kv("objectGroup"; "breakglass.krateo.io" | str),
        kv("objectVersion"; "v1alpha1" | str),
        kv("objectResource"; "grants" | str),
        (if $s != "requested" then kv("objectSubresource"; "status" | str) else empty end),
        kv("objectName"; $g.metadata.name | str),
        kv("objectUID"; $g.metadata.uid | str),
        kv("objectKind"; "Grant" | str),
        kv("scopeName"; ($g.spec.scope // "") | str),
        (if $acc != null then kv("scope"; $acc | str),
           (if $sc.role != null then kv("targetNamespace"; $sc.role.namespace | str) else empty end) else empty end),
        # both or neither, only on approved, revoked and expired, and only when both stand on the grant
        (if ($s == "approved" or $s == "revoked" or $s == "expired") and $nb != null and $ea != null then
           kv("notBefore"; $nb | rfc3339 | str), kv("expiresAt"; $ea | rfc3339 | str)
         else empty end),
        kv("justificationGiven"; (($g.spec.reason // "") | test("\\S")) | boolean),
        kv("timeSource"; $w.source | str)
      ]
    }
  | .attributes |= map(select(.key != null))   # a key set to null in the names file is left off
  | if $w.t != null then .timeUnixNano = ($w.t | ns) else . end;

[ .items[] as $g
  | $g.metadata.uid as $uid
  | ((($mem // {}).grants // {})[$uid] // null) as $mg
  | ($g | steps) as $steps
  | ((($g.status // {}).audit // {}).recorded // []) as $rec
  | [ $steps[] as $s | {s: $s, w: when($g; $mg; $s)} ] as $ws
  | [ $ws[] | select(.w.source == "stamp") | .s ] as $stamp
  | { name: $g.metadata.name, uid: $uid, rv: $g.metadata.resourceVersion, created: ($g.metadata.creationTimestamp | epoch),
      recorded: $rec, stamp: $stamp,
      records: [ $ws[] | select(.w.source != "stamp") | select(.s as $x | $rec | has_step($x) | not)
                 | {step: .s, id: "\($uid)_\(.s)", record: record($g; .s; .w)} ],
      # a grant whose step time is still to be written keeps its old memory: if the write fails, the next pass bounds it from the same read
      memo: (if ($stamp | length) > 0 then $mg else {t: $t0, steps: $steps} end) } ]
| { stamps: [ .[] | select(.stamp | length > 0) | {name, uid, rv, times: (reduce .stamp[] as $s ({}; .[$s] = ($now | todate)))} ],
    grants: ([ .[] | select(.records | length > 0) | {name, uid, rv, created, recorded, records} ] | sort_by(-(.created // 0))),
    memory: {since: (($mem // {}).since // $t0), grants: (reduce .[] as $x ({}; if $x.memo != null then .[$x.uid] = $x.memo else . end))} }
