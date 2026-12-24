#!/usr/bin/env bash
# The orchestrator script (files/restore-check.sh), as rendered into the chart's ConfigMap, run against a fake kubectl that serves canned
# answers and records every call. No cluster. Proves what a live run cannot show cheaply:
#   - the script has one kubectl call site and every call it makes is pinned to the scratch namespace;
#   - the sweeper deletes only labelled, rc-named, expired scratch objects;
#   - a scratch Cluster template that would archive (a `plugins` or `backup` stanza) is refused before anything is created;
#   - the success line, the RPO-exceeded line, and the failure reasons (below minimum, live mismatch, no RPO source);
#   - the live comparison's password never appears in an argument.
# Needs helm, jq, yq (mikefarah v4). Planted controls: each refusal test also has its passing twin.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0
check() { # description, actual, expected
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; echo "     want: $3"; echo "     got:  $2"; fail=1; fi
}
contains() { # description, haystack, needle
  if grep -qF -- "$3" <<<"$2"; then echo "ok   $1"; else echo "FAIL $1 (no '$3' in: $(head -c 300 <<<"$2"))"; fail=1; fi
}
lacks() {
  if grep -qF -- "$3" <<<"$2"; then echo "FAIL $1 ('$3' present)"; fail=1; else echo "ok   $1"; fi
}

cp -R "$repo/restore-check" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
render() { helm template rc "$work/chart" --namespace restore-check-system -f "$work/chart/ci/render-values.yaml" "$@" > "$work/rendered.yaml"; }
extract() { # <dir> : the ConfigMap's files into <dir>
  mkdir -p "$1"
  for key in restore-check.sh config.json keycloak-cluster.json keycloak-objectstore.json; do
    yq "select(.kind == \"ConfigMap\") | .data[\"$key\"]" "$work/rendered.yaml" > "$1/$key"
  done
}
render; extract "$work/cfg"

# --- 1. static: three kubectl call sites, namespaces pinned ----------------------------------------------------------------------
sites=$(grep -v '^[[:space:]]*#' "$work/cfg/restore-check.sh" | grep -c 'kubectl')
check "exactly three non-comment lines name kubectl" "$sites" 3
contains "one pins the scratch namespace" "$(grep -v '^[[:space:]]*#' "$work/cfg/restore-check.sh" | grep kubectl)" 'kubectl -n "$NS" "$@"'
contains "the third can only get ONE named ConfigMap (the audit verifier's scripts), in the scripts namespace" "$(grep -v '^[[:space:]]*#' "$work/cfg/restore-check.sh" | grep kubectl)" 'kubectl -n "$SEAL_NS" get configmap "$SEAL_CM" -o json'
contains "the other can only get, in the source namespace" "$(grep -v '^[[:space:]]*#' "$work/cfg/restore-check.sh" | grep kubectl)" 'kubectl -n "$SRC_NS" get "$@"'
bash -n "$work/cfg/restore-check.sh" && echo "ok   the script parses" || { echo "FAIL the script does not parse"; fail=1; }

# --- the fake kubectl --------------------------------------------------------------------------------------------------------
mkdir -p "$work/bin"
cat > "$work/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
# Records the call; answers from files in $FAKE (state) and env (scenario).
echo "$*" >> "$FAKE/calls"
[ "$1" = "-n" ] || { echo "fake kubectl: a call without -n: $*" >> "$FAKE/violations"; }
ns=$2; shift 2
cmd=$1; shift
case "$ns" in
  restore-check-scratch) ;;
  example-keycloak) [ "$cmd" = get ] || echo "fake kubectl: $cmd in the source namespace" >> "$FAKE/violations" ;;
  *) echo "fake kubectl: namespace $ns" >> "$FAKE/violations" ;;
esac
case "$cmd" in
  apply) cat > "$FAKE/applied-$(date +%s%N).json"; echo applied ;;
  delete) echo deleted ;;
  get)
    res=$1
    if [ "$res" = networkpolicies.networking.k8s.io ]; then [ -z "${NO_NETPOL:-}" ] || exit 1; echo networkpolicy.networking.k8s.io/restore-check-keycloak; exit 0; fi
    if [ "$ns" = example-keycloak ]; then
      case "$res" in
        clusters.postgresql.cnpg.io)
          [ -n "${NO_IMAGE:-}" ] && { echo '{"status":{}}'; exit 0; }
          echo '{"status":{"image":"ghcr.io/cloudnative-pg/postgresql:18.6-system-trixie"}}' ;;
      esac
      exit 0
    fi
    case "$*" in
      *"-o json"*)
        if [[ "$res" == clusters.postgresql.cnpg.io && "${2:-}" == "-l" ]]; then cat "${CLUSTERS_LIST:-$FAKE/empty.json}"
        elif [[ "$res" == objectstores.barmancloud.cnpg.io && "${2:-}" == "-l" ]]; then cat "${STORES_LIST:-$FAKE/empty.json}"
        elif [[ "$res" == clusters.postgresql.cnpg.io ]]; then
          if [ -n "${NEVER_READY:-}" ]; then echo '{"status":{"phase":"Setting up primary"}}'; else echo '{"status":{"phase":"Cluster in healthy state","conditions":[{"type":"Ready","status":"True"}]}}'; fi
        else echo '{}'; fi ;;
      *currentPrimary*) echo rc-keycloak-pod-1 ;;
      "pods -l"*"-o name"*) [ -z "${LOGS:-}" ] || echo pod/rc-keycloak-full-recovery-abc ;;
      *) : ;;
    esac ;;
  exec)
    all="$*"
    case "$all" in
      *"pg_amcheck"*)
        # the real command prints its own exit code last; AM_LOST = the connection dropped (kubectl exec 1, nothing from the pod)
        [ -z "${AM_HANG:-}" ] || exit 124; [ -z "${AM_LOST:-}" ] || exit 1
        [ -z "${NO_AMCHECK:-}" ] || { echo rc=127; exit 0; }
        if [ -n "${AM_TOOLERR:-}" ]; then echo 'TOOL pg_amcheck: error: could not run'; echo rc=2; exit 0; fi
        if [ -n "${AM_EMPTY:-}" ]; then echo rc=1; exit 0; fi
        if [ -n "${AM_FAIL:-}" ]; then echo 'heap table keycloak.public.user_entity'; echo 'SECRETROWTEXT-never-printed' >/dev/null; echo rc=2; exit 0; fi
        echo rc=0; exit 0 ;;
      *'-t "$2"'*)
        [ -z "${TABLE_HANG:-}" ] || exit 124; [ -z "${TABLE_LOST:-}" ] || exit 1
        [ -z "${DUMP_TABLE_FAIL:-}" ] || [[ "$all" != *"${DUMP_TABLE_FAIL}"* ]] || { echo DAMAGE; echo rc=1; exit 0; }
        echo rc=0; exit 0 ;;
      *"pg_dump"*)
        # DUMP_HANG = the budget ran out (timeout, exec 124); DUMP_LOST = the pod was deleted during pg_dump (kubectl exec 1, no rc line);
        # DUMP_ERR = pg_dump exits 1 without a damage word; DUMP_FAIL = the server's damage error (DAMAGE, the fixed word, then rc=1)
        [ -z "${DUMP_HANG:-}" ] || exit 124; [ -z "${DUMP_LOST:-}" ] || exit 1
        [ -z "${NO_DUMP:-}" ] || { echo rc=127; exit 0; }
        [ -z "${DUMP_ERR:-}" ] || { echo rc=1; exit 0; }
        [ -z "${DUMP_FAIL:-}" ] || { echo DAMAGE; echo rc=1; exit 0; }
        echo rc=0; exit 0 ;;
      *"show data_checksums"*) echo "${CHECKSUMS:-on}"; exit 0 ;;
      *"select datname from pg_database"*) printf '%s\n' "${DBS:-keycloak}"; exit 0 ;;
      *"from pg_tables"*) printf '%s\n' "${TABLES:-public.realm
public.user_entity}"; exit 0 ;;
    esac
    sql=${@: -1}
    case "$sql" in
      *pg_last_xact_replay_timestamp*) printf '%s\n' "${REPLAY:-}" ;;
      *server_version_num*) echo "${PGVER:-180006}" ;;
      *pg_walfile_name*) if [ -n "${WAL_SHORT:-}" ]; then echo f; else echo t; fi ;;
      *pg_wal_lsn_diff*) if [ -n "${LSN_SHORT:-}" ]; then echo f; else echo t; fi ;;
      *"::timestamptz"*) echo "${LOGTS_EPOCH:-1797600000}" ;;
      "select count(*) from realm") if [[ "$*" == *" -h "* ]]; then echo "${LIVE_REALMS:-1}"; else echo "${REALMS:-1}"; fi ;;
      "select count(*) from user_entity") if [[ "$*" == *" -h "* ]]; then [ -z "${LIVE_FAIL:-}" ] || exit 2; echo "${LIVE_USERS:-10}"; else echo "${USERS:-10}"; fi ;;
      "select count(*) from client") echo "${CLIENTS:-5}" ;;
      "select count(*) from keycloak_group") echo "${GROUPS_N:-3}" ;;
      "select count(distinct user_id) from credential where type = 'password'") echo "${PASSWORDS:-8}" ;;
      "select count(distinct user_id) from credential where type = 'otp'") echo "${OTPS:-2}" ;;
      *) echo 0 ;;
    esac
    case "$*" in *" -i "*) cat > /dev/null ;; esac ;;
  logs) printf '%s\n' "${LOGS:-}" ;;
esac
exit 0
FAKE
chmod +x "$work/bin/kubectl"
echo '{"items":[]}' > "$work/empty.json"
cat > "$work/bin/date" <<'FAKEDATE'
#!/usr/bin/env bash
# The fake clock: only `date -u +%s` is faked, and only when FAKE_NOW is set.
if [ -n "${FAKE_NOW:-}" ] && [ "$*" = "-u +%s" ]; then echo "$FAKE_NOW"; else exec /bin/date "$@"; fi
FAKEDATE
chmod +x "$work/bin/date"

# The inventory the init container (backup-copier inventory) would have written, from the scenario's variables (exported by run()).
mkinv() {
  if [ -n "${NO_INV:-}" ]; then :
  elif [ -n "${NO_BACKUP:-}" ]; then echo '{"event":"krateo.backup.inventory","layout":"barman","result":"failed","reason":"empty","backups":0,"wals":3}' > "$work/inventory.json"
  elif [ -n "${INV_SOURCE_FAIL:-}" ]; then echo '{"event":"krateo.backup.inventory","layout":"barman","result":"failed","reason":"source","backups":0,"wals":0}' > "$work/inventory.json"
  else
    jq -nc --arg id "${BACKUP_ID:-20261218T020000}" --arg x "${END_XLOG-0/5000000}" --arg et "${STOP:-2026-12-18T02:00:30Z}" \
      --arg ob "${FIRST:-2026-12-01T00:00:00Z}" --arg w "${NEWEST_WAL-000000010000000000000005}" '
      {event:"krateo.backup.inventory",layout:"barman",result:"ok",reason:"none",backup_id:$id,end_xlog:$x,begin_time:"2026-12-18T02:00:10Z",
       end_time:$et,oldest_begin_time:$ob,newest_wal:$w,timeline:1,backups:2,wals:3}' > "$work/inventory.json"
  fi
}

# run <mode> [env...]: runs the rendered script with the fake kubectl; stdout (the JSON lines) in $work/out, the rest in $work/stderr.
run() {
  local mode=$1; shift
  : > "$work/calls"; rm -f "$work"/violations "$work"/applied-*.json "$work/inventory.json"
  ( for a in "$@"; do export "$a"; done; mkinv )
  local clock=(); [ "$mode" != run ] || clock=(FAKE_NOW="$FAKE_NOW_DEFAULT")
  env PATH="$work/bin:$PATH" FAKE="$work" "${clock[@]}" LOGS="$REDO" CONFIG="$work/cfg/config.json" TEMPLATES="$work/cfg" SETS=keycloak INVENTORY_FILE="$work/inventory.json" "$@" \
    bash "$work/cfg/restore-check.sh" "$mode" >"$work/out" 2>"$work/stderr"
  RC=$?
}
J() { jq -c "$1" "$work/out"; }   # a jq filter over the one JSON line
# The default newest Backup stopped 2026-12-18T02:00:30Z = epoch 1797559230. A replay at 1797600000 (2026-12-18T13:20:00Z) is after it
# and before now.
GOOD_REPLAY="1797600000"
REDO='{"msg":"redo done at 0/5000060 system usage: CPU: user: 0.00 s"} last completed transaction was at log time 2026-12-01 00:00:00.000000+00'
FAKE_NOW_DEFAULT=1797603600   # the fake clock of a run: one hour after GOOD_REPLAY

# --- 2. the sweeper -----------------------------------------------------------------------------------------------------------
old=$(date -u -d '-10 hours' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v-10H +%Y-%m-%dT%H:%M:%SZ)
young=$(date -u +%Y-%m-%dT%H:%M:%SZ)
cat > "$work/swept.json" <<SWEPT
{"items":[
 {"metadata":{"name":"rc-keycloak-old","creationTimestamp":"$old"}},
 {"metadata":{"name":"rc-keycloak-young","creationTimestamp":"$young"}},
 {"metadata":{"name":"keycloak-prod","creationTimestamp":"$old"}}
]}
SWEPT
run sweep CLUSTERS_LIST="$work/swept.json" STORES_LIST="$work/empty.json"
contains "the sweeper deletes the expired scratch Cluster" "$(cat "$work/calls")" "delete clusters.postgresql.cnpg.io rc-keycloak-old"
lacks "the sweeper keeps the young one" "$(cat "$work/calls")" "rc-keycloak-young"
lacks "the sweeper never deletes a name that does not start rc-" "$(cat "$work/calls")" "keycloak-prod"
contains "the sweeper reports what it swept (stderr)" "$(cat "$work/stderr")" "restore-check-swept kind=clusters.postgresql.cnpg.io name=rc-keycloak-old"
check "the sweeper prints nothing on stdout" "$(cat "$work/out")" ""
check "every kubectl call of the sweeper is in the scratch namespace" "$(cat "$work/violations" 2>/dev/null)" ""

# --- 3. a run that works ------------------------------------------------------------------------------------------------------
run run REPLAY="$GOOD_REPLAY"
check "a good run exits 0" "$RC" 0
check "stdout is exactly one line" "$(wc -l < "$work/out" | tr -d ' ')" 1
check "a JSON object with the closed-set fields in order" "$(J 'keys_unsorted | join(",")')" '"event,set,result,reason,backup_id,newest,rto_seconds,rpo_seconds,data_checksums,run_id"'
check "event, set, result, reason" "$(J '[.event,.set,.result,.reason]')" '["krateo.backup.restore_check","keycloak","ok","none"]'
check "backup_id is the source's NEWEST completed plugin Backup of the source Cluster (not a failed, older or other cluster's one)" "$(J .backup_id)" '"20261218T020000"'
check "newest is the replay timestamp, RFC 3339 UTC" "$(J .newest)" '"2026-12-18T13:20:00Z"'
check "rpo_seconds is the age read from the data" "$(J .rpo_seconds)" 3600
check "the line carries the run id" "$(J '.run_id | test("^[0-9]{8}t[0-9]{6}z-[0-9a-f]{8}$")')" true
contains "it cleaned up (stderr)" "$(cat "$work/stderr")" "restore-check-cleanup set=keycloak result=ok"
contains "the free text is on stderr, with the RPO source" "$(cat "$work/stderr")" "replay_source=replay"
lacks "no free text on stdout" "$(cat "$work/out")" "restore-check"
check "every kubectl call is in an allowed namespace and the source namespace only gets" "$(cat "$work/violations" 2>/dev/null)" ""
check "it applied exactly the ObjectStore and the Cluster" "$(ls "$work"/applied-*.json | wc -l | tr -d ' ')" 2
applied=$(cat "$work"/applied-*.json)
lacks "the applied objects have no plugins stanza" "$applied" '"plugins"'
contains "the copy runs the SOURCE Cluster's status.image" "$applied" '"imageName":"ghcr.io/cloudnative-pg/postgresql:18.6-system-trixie"'
lacks "the image placeholder is gone" "$applied" 'RC_IMAGE'
contains "the applied Cluster is named rc-keycloak-<suffix>" "$applied" '"name":"rc-keycloak-'
contains "the applied objects carry the run label" "$applied" 'restore-check.krateo.io/run'
lacks "the placeholder name is gone" "$applied" 'RC_NAME'

contains "the counts line carries the three new counts, numbers only" "$(cat "$work/stderr")" "counts realms=1 users=10 clients=5 groups=3 withpw=8 otp=2"
contains "it checked for the network rule before it created anything" "$(cat "$work/calls")" "get networkpolicies.networking.k8s.io restore-check-keycloak"
check "the check for the rule comes before the first apply" "$(grep -n 'networkpolicies\| apply ' "$work/calls" | head -1 | grep -c networkpolicies)" 1

# the network rule is not there (the namespace was changed by hand, or a rule removed): nothing is created, the run fails, and says why
run run REPLAY="$GOOD_REPLAY" NO_NETPOL=1
check "without the network rule: failed, reason restore" "$(J '[.result,.reason]')" '["failed","restore"]'
contains "stderr names the missing rule" "$(cat "$work/stderr")" "restore-check-keycloak is not in the scratch namespace"
check "and nothing was applied (the copy never started)" "$(ls "$work"/applied-*.json 2>/dev/null | wc -l | tr -d ' ')" 0
# its passing twin with the rule switched off by values: no check, the run goes on
jq '.networkPolicy.keycloak.enabled = false' "$work/cfg/config.json" > "$work/cfg/c.json"
cp "$work/cfg/config.json" "$work/cfg/config.orig"; mv "$work/cfg/c.json" "$work/cfg/config.json"
run run REPLAY="$GOOD_REPLAY" NO_NETPOL=1
check "with networkPolicy.keycloak.enabled false the missing rule is not looked for (twin)" "$(J '.result')" '"ok"'
mv "$work/cfg/config.orig" "$work/cfg/config.json"
# a count of people with a password below the minimum fails the run
run run REPLAY="$GOOD_REPLAY" PASSWORDS=0
check "no person with a password in the copy: failed, verify_failed" "$(J '[.result,.reason]')" '["failed","verify_failed"]'

run run REPLAY="$GOOD_REPLAY" PGVER=170004
check "a copy on another PostgreSQL major than the source image: failed, reason restore" "$(J '[.result,.reason]')" '["failed","restore"]'
contains "stderr names the major mismatch" "$(cat "$work/stderr")" "PostgreSQL major mismatch"

# --- 4. the RPO target --------------------------------------------------------------------------------------------------------
run run REPLAY="$GOOD_REPLAY" FAKE_NOW=1797700000
check "an RPO above the target exits non-zero" "$RC" 1
check "result failed, reason rpo_exceeded, with the numbers it knows" "$(J '[.result,.reason,.rpo_seconds,(.rto_seconds|type)]')" '["failed","rpo_exceeded",100000,"number"]'

# --- 5. omitted fields --------------------------------------------------------------------------------------------------------
run run REPLAY="" LOGS=
check "no redo LSN: result failed, reason verify_failed (never a weaker criterion)" "$(J '[.result,.reason]')" '["failed","verify_failed"]'
contains "stderr says WHICH LSN was unreadable: the recovery's redo LSN" "$(cat "$work/stderr")" 'redo done at'
check "newest and rpo_seconds are OMITTED (never 0 or -1)" "$(J 'has("rpo_seconds") or has("newest")')" false
run run REPLAY="$GOOD_REPLAY" END_XLOG=
check "no endLSN on the Backup: result failed, reason verify_failed" "$(J '[.result,.reason]')" '["failed","verify_failed"]'
contains "stderr says which value was unreadable: the newest backup's end_xlog" "$(cat "$work/stderr")" "end_xlog is not an LSN"
check "newest and rpo_seconds are omitted" "$(J 'has("rpo_seconds") or has("newest")')" false
run run REPLAY="$GOOD_REPLAY" LOGS='{"msg":"last completed transaction was at log time 2026-12-18 13:00:00+00"}'
check "a last-commit time alone, with no redo LSN, does not pass (no fallback)" "$(J '[.result,.reason]')" '["failed","verify_failed"]'
check "rto_seconds is present (the copy was Ready)" "$(J 'has("rto_seconds")')" true
jq '.sets.keycloak.readyTimeoutSeconds = 1' "$work/cfg/config.json" > "$work/cfg/c.json" && mv "$work/cfg/c.json" "$work/cfg/config.json"
run run NEVER_READY=1 FAKE_NOW= REPLAY="$GOOD_REPLAY"
check "a copy that never becomes Ready: result failed, reason timeout" "$(J '[.result,.reason]')" '["failed","timeout"]'
check "rto_seconds, rpo_seconds and newest are all omitted" "$(J 'has("rto_seconds") or has("rpo_seconds") or has("newest")')" false
check "backup_id is still present (read from the source)" "$(J .backup_id)" '"20261218T020000"'
check "the run exits non-zero" "$RC" 1
render; extract "$work/cfg"
run run NO_BACKUP=1 REPLAY="$GOOD_REPLAY"
check "no DONE backup in the locked copy: verify_failed, backup_id omitted" "$(J '[.result,.reason,has("backup_id")]')" '["failed","verify_failed",false]'

# --- 5b. the source's image ---------------------------------------------------------------------------------------------------
run run NO_IMAGE=1 REPLAY="$GOOD_REPLAY"
check "an unreadable source image fails with reason restore" "$(J '[.result,.reason]')" '["failed","restore"]'
check "and nothing was applied: it fails before any restore starts" "$(ls "$work"/applied-*.json 2>/dev/null | wc -l | tr -d ' ')" 0
check "and no rto_seconds, rpo_seconds or newest" "$(J 'has("rto_seconds") or has("rpo_seconds") or has("newest")')" false

# --- 5c. the inventory of the locked copy ------------------------------------------------------------------------------------------
run run NO_INV=1 REPLAY="$GOOD_REPLAY"
check "no inventory file (the init step wrote none): verify_failed, and nothing was applied" "$(J '[.result,.reason]')/$(ls "$work"/applied-*.json 2>/dev/null | wc -l | tr -d ' ')" '["failed","verify_failed"]/0'
contains "stderr says there is no inventory" "$(cat "$work/stderr")" "no inventory of the locked copy"
run run INV_SOURCE_FAIL=1 REPLAY="$GOOD_REPLAY"
check "an inventory that failed (reason source): verify_failed, nothing applied" "$(J '[.result,.reason]')/$(ls "$work"/applied-*.json 2>/dev/null | wc -l | tr -d ' ')" '["failed","verify_failed"]/0'
contains "stderr carries the inventory's reason" "$(cat "$work/stderr")" "reason source"
run run NEWEST_WAL=banana REPLAY="$GOOD_REPLAY"
check "an unreadable newest WAL name fails: verify_failed, nothing applied" "$(J '[.result,.reason]')/$(ls "$work"/applied-*.json 2>/dev/null | wc -l | tr -d ' ')" '["failed","verify_failed"]/0'
run run WAL_SHORT=1 REPLAY="$GOOD_REPLAY"
check "a copy that did not reach the locked copy's newest WAL segment fails: verify_failed" "$(J '[.result,.reason]')" '["failed","verify_failed"]'
contains "stderr names the segment" "$(cat "$work/stderr")" "before the newest WAL segment 000000010000000000000005"
check "newest and rpo_seconds omitted" "$(J 'has("newest") or has("rpo_seconds")')" false
run run REPLAY="$GOOD_REPLAY"
check "the passing twin: the same copy against a reachable newest WAL passes" "$(J .result)" '"ok"'

# --- 6. the success criteria from the source's catalog ------------------------------------------------------------------------
run run REPLAY="1797559229"
check "a last commit older than the Backup's stop does not matter once the copy has replayed to the endLSN: newest is the stop" "$(J '[.result,.newest]')" '["ok","2026-12-18T02:00:30Z"]'
run run REPLAY="1797600000" FIRST=2027-01-01T00:00:00Z
check "a recovery point before the recoverability window's start fails" "$(J '[.result,.reason]')" '["failed","verify_failed"]'
run run REPLAY="1900000000"
check "a newest transaction in the future fails (outside [first, now])" "$(J '[.result,.reason]')" '["failed","verify_failed"]'

# --- 6b. the archive's position, not the last commit: an idle database ------------------------------------------------------------
run run REPLAY="" LOGTS_EPOCH=1796100000 LOGS="$REDO"
check "an idle copy (no commit newer than the backup) that replayed to the Backup's endLSN passes" "$(J '[.result,.reason]')" '["ok","none"]'
check "its newest is the Backup's stop, and rpo is the age of that point, not of the last commit" "$(J '[.newest,.rpo_seconds]')" '["2026-12-18T02:00:30Z",44370]'
contains "the evidence line shows the redo LSN and the Backup's end LSN" "$(cat "$work/stderr")" "redo_lsn=0/5000060 backup_end_lsn=0/5000000"
run run REPLAY="" LOGTS_EPOCH=1796100000 LOGS="$REDO" LSN_SHORT=1
check "a copy that replayed to an LSN short of the Backup's endLSN fails: verify_failed" "$(J '[.result,.reason]')" '["failed","verify_failed"]'
check "and omits newest and rpo" "$(J 'has("newest") or has("rpo_seconds")')" false
run run REPLAY="" LOGTS_EPOCH=1796100000 LOGS="$REDO" FAKE_NOW=1797700000
check "an idle copy whose newest Backup is over the target old is rpo_exceeded (the chain is stale)" "$(J '[.result,.reason]')" '["failed","rpo_exceeded"]'

# --- 7. the checks ------------------------------------------------------------------------------------------------------------
run run REPLAY="$GOOD_REPLAY" USERS=0
check "a count below its minimum fails the run: verify_failed" "$(J '[.result,.reason]')" '["failed","verify_failed"]'
check "and the exit code is non-zero" "$RC" 1
contains "and it still cleans up" "$(cat "$work/stderr")" "restore-check-cleanup set=keycloak result=ok"
run run REPLAY="" FAKE_NOW=1797700000 LOGS='{"msg":"x","record":{"message":"last completed transaction was at log time 2026-12-19 03:21:07.123456+00"}}'
contains "the end-of-recovery log line is the fallback RPO source" "$(cat "$work/stderr")" "replay_source=log"

# --- 8. the live comparison ---------------------------------------------------------------------------------------------------
render --set sets.keycloak.live.enabled=true --set sets.keycloak.live.connectionSecret=ro --set sets.keycloak.live.toleranceRows=5 --set-json 'networkPolicy.keycloak.livePeers=[{"namespaceSelector":{}}]'; extract "$work/cfg"
live=(LIVE_KEYCLOAK_HOST=live.example.test LIVE_KEYCLOAK_PORT=5432 LIVE_KEYCLOAK_DBNAME=keycloak LIVE_KEYCLOAK_USER=ro LIVE_KEYCLOAK_PASSWORD=not-a-real-password-xyz)
run run REPLAY="$GOOD_REPLAY" USERS=10 LIVE_USERS=12 "${live[@]}"
check "a copy within the tolerance of live passes" "$(J .result)" '"ok"'
contains "and the counts show both sides" "$(cat "$work/stderr")" "users=10 live_users=12"
run run REPLAY="$GOOD_REPLAY" USERS=10 LIVE_USERS=40 "${live[@]}"
check "a copy that lags live beyond the tolerance fails with count_mismatch" "$(J '[.result,.reason]')" '["failed","count_mismatch"]'
run run REPLAY="$GOOD_REPLAY" USERS=50 LIVE_USERS=12 "${live[@]}"
check "a copy with MORE rows than live fails with count_mismatch" "$(J '[.result,.reason]')" '["failed","count_mismatch"]'
run run REPLAY="$GOOD_REPLAY" USERS=10 LIVE_FAIL=1 "${live[@]}"
check "a live database that cannot be read is live_unreachable, never ok and never verify_failed" "$(J '[.result,.reason]')" '["failed","live_unreachable"]'
check "and the line still carries the restore's evidence (backup_id, rto)" "$(J '[has("backup_id"), has("rto_seconds")]')" '[true,true]'
contains "stderr says the copy passed its own checks" "$(cat "$work/stderr")" "the copy restored and passed its own checks"
lacks "and does not print the live host" "$(cat "$work/stderr")" "live.example.test"
run run REPLAY="$GOOD_REPLAY" USERS=10 LIVE_USERS=12 "${live[@]}"
lacks "the live password is never in a kubectl argument" "$(cat "$work/calls")" "not-a-real-password-xyz"
lacks "nor on stderr nor stdout" "$(cat "$work/stderr" "$work/out")" "not-a-real-password-xyz"

# --- 9. the guard -------------------------------------------------------------------------------------------------------------
render; extract "$work/cfg"
jq '.spec.plugins = [{"name":"barman-cloud.cloudnative-pg.io","isWALArchiver":true}]' "$work/cfg/keycloak-cluster.json" > "$work/cfg/c.json" && mv "$work/cfg/c.json" "$work/cfg/keycloak-cluster.json"
run run REPLAY="$GOOD_REPLAY"
check "a Cluster template with a plugins stanza is refused: result failed, reason restore" "$(J '[.result,.reason]')" '["failed","restore"]'
check "and nothing was applied" "$(ls "$work"/applied-*.json 2>/dev/null | wc -l | tr -d ' ')" 0
render; extract "$work/cfg"
jq '.spec.backup = {"target":"primary"}' "$work/cfg/keycloak-cluster.json" > "$work/cfg/c.json" && mv "$work/cfg/c.json" "$work/cfg/keycloak-cluster.json"
run run REPLAY="$GOOD_REPLAY"
check "a Cluster template with a backup stanza is refused" "$(J .reason)" '"restore"'
render; extract "$work/cfg"
run run REPLAY="$GOOD_REPLAY"
check "the unmodified template (the passing twin) is accepted" "$RC" 0

# --- 10. another run in progress ----------------------------------------------------------------------------------------------
cat > "$work/busy.json" <<BUSY
{"items":[{"metadata":{"name":"rc-keycloak-other","creationTimestamp":"$young"}}]}
BUSY
run run CLUSTERS_LIST="$work/busy.json" REPLAY="$GOOD_REPLAY"
check "a run does not start while another run's copy is young" "$RC" 0
check "it prints nothing on stdout (nothing was tested)" "$(cat "$work/out")" ""
contains "it says why on stderr" "$(cat "$work/stderr")" "other_run_in_progress"
lacks "and creates nothing" "$(cat "$work/calls")" "apply"

# --- 11. integrity of the restored copy: a complete read and pg_amcheck, and the data_checksums state ----------------------------
run run REPLAY="$GOOD_REPLAY"
check "the integrity check passes on an intact copy" "$(J '.result + "/" + .reason')" '"ok/none"'
check "and data_checksums=on is in the result line" "$(J '.data_checksums')" '"on"'
run run REPLAY="$GOOD_REPLAY" CHECKSUMS=off
check "checksums off: the run can still pass" "$(J '.result')" '"ok"'
check "but the result line says off" "$(J '.data_checksums')" '"off"'
contains "and stderr says plainly what is not covered" "$(cat "$work/stderr")" "NOT noticed by this check"
run run REPLAY="$GOOD_REPLAY" CHECKSUMS=maybe
check "an unreadable data_checksums is verify_failed" "$(J .reason)" '"verify_failed"'
run run REPLAY="$GOOD_REPLAY" DUMP_FAIL=1 DUMP_TABLE_FAIL=user_entity
check "CONTROL: a complete read that fails is data_corrupt" "$(J '.result + "/" + .reason')" '"failed/data_corrupt"'
contains "and stderr names the database and the table" "$(cat "$work/stderr")" "database keycloak fails with the server's own damage error at table public.user_entity"
lacks "a value that pg_dump printed (stdout and stderr) is in no output of the run" "$(cat "$work/stderr")$(cat "$work/out")$(cat "$work/calls")" "SENTINELROWVALUE"
run run REPLAY="$GOOD_REPLAY" DBS="$(printf 'keycloak\nother')" DUMP_FAIL=1
check "a failing read in any database counts" "$(J .reason)" '"data_corrupt"'
run run REPLAY="$GOOD_REPLAY" AM_FAIL=1
check "CONTROL: pg_amcheck that finds damage is data_corrupt" "$(J '.result + "/" + .reason')" '"failed/data_corrupt"'
contains "and names the relation, nothing else" "$(cat "$work/stderr")" "heap table keycloak.public.user_entity"
lacks "no row text in the output" "$(cat "$work/stderr")$(cat "$work/out")" "SECRETROWTEXT"
run run REPLAY="$GOOD_REPLAY" AM_TOOLERR=1
check "pg_amcheck that could not run (its own error, no relation) is verify_failed, not corruption" "$(J .reason)" '"verify_failed"'
run run REPLAY="$GOOD_REPLAY" DUMP_LOST=1
check "PLANTED: the pod deleted during pg_dump is verify_failed, never data_corrupt" "$(J '.result + "/" + .reason')" '"failed/verify_failed"'
contains "and says the connection was lost" "$(cat "$work/stderr")" "the connection to the copy was lost"
run run REPLAY="$GOOD_REPLAY" DUMP_ERR=1
check "PLANTED: pg_dump exiting 1 without a damage word is verify_failed" "$(J .reason)" '"verify_failed"'
run run REPLAY="$GOOD_REPLAY" DUMP_FAIL=1 TABLE_LOST=1
check "PLANTED: the pod lost while locating the damaged table is verify_failed" "$(J .reason)" '"verify_failed"'
run run REPLAY="$GOOD_REPLAY" DUMP_FAIL=1 TABLE_HANG=1
check "PLANTED: a timeout while locating the table is check_timeout and names no table" "$(J .reason)" '"check_timeout"'
lacks "...and no table is named as damaged" "$(cat "$work/stderr")" "fails at table"
run run REPLAY="$GOOD_REPLAY" AM_LOST=1
check "PLANTED: the connection lost during pg_amcheck is verify_failed" "$(J .reason)" '"verify_failed"'
run run REPLAY="$GOOD_REPLAY" AM_EMPTY=1
check "PLANTED: pg_amcheck exiting 1 with no relation named is verify_failed" "$(J .reason)" '"verify_failed"'
run run REPLAY="$GOOD_REPLAY" DUMP_HANG=1
check "a complete read that hits the budget is check_timeout" "$(J .reason)" '"check_timeout"'
run run REPLAY="$GOOD_REPLAY" AM_HANG=1
check "pg_amcheck that hits the budget is check_timeout" "$(J .reason)" '"check_timeout"'
run run REPLAY="$GOOD_REPLAY" NO_DUMP=1
check "a missing pg_dump is verify_failed, not corruption" "$(J .reason)" '"verify_failed"'
run run REPLAY="$GOOD_REPLAY" NO_AMCHECK=1
check "a missing pg_amcheck is verify_failed" "$(J .reason)" '"verify_failed"'

exit $fail
