#!/usr/bin/env bash
# restore-check: restore each enabled backup set into a throwaway copy, check it, print one structured line, delete the copy.
#
#   restore-check.sh run     the weekly test (CronJob restore-check)
#   restore-check.sh sweep   delete scratch objects older than the TTL (CronJob restore-check-sweeper)
#
# What it prints (stdout is what the platform ships; the Alerts read these lines):
#   restore-check-ok set=<set> rto_seconds=<n> rpo_seconds=<n> run=<id>
#   restore-check-rpo-exceeded set=<set> rpo_seconds=<n> target_seconds=<n> run=<id>
#   restore-check-failed set=<set> reason=<code> run=<id> [detail=...]
# and, for people (no Alert reads them): restore-check-info, restore-check-counts, restore-check-cleanup, restore-check-swept.
#
# Rules this script keeps (the chart's tests assert them):
#   * ONE kubectl call site, `k`, which pins the namespace to the scratch namespace. No other kubectl line exists here.
#   * It creates and deletes only objects whose name starts `rc-` and that carry the run label.
#   * The scratch Cluster it applies has no `plugins` and no `backup` stanza (it would write into the live serverName's path).
#   * It reads no Secret and prints no credential. The live comparison's password travels on stdin, never in an argument.
#
# A new backup set is a function run_set_<name> below plus its templates and values in the chart: it sets RTO and RPO (seconds),
# returns 0 when its copy checked out, and otherwise calls fail_set <reason> and returns 1. Cleanup is common (cleanup_run).
set -uo pipefail

CONFIG=${CONFIG:?CONFIG is required}
TEMPLATES=${TEMPLATES:-/config}
NS=$(jq -r .scratchNamespace "$CONFIG")
case "$NS" in restore-check-?*) ;; *) echo "restore-check-failed reason=bad_scratch_namespace"; exit 2 ;; esac
RUN_LABEL=restore-check.krateo.io/run
KINDS="clusters.postgresql.cnpg.io objectstores.barmancloud.cnpg.io"

k() { kubectl -n "$NS" "$@"; }
now() { date -u +%s; }
log() { printf '%s\n' "$*"; }

RUN_ID=""        # the run being made, for the label and the lines
CURRENT_NAME=""  # the name of the scratch objects being made (rc-<set>-<suffix>)
RTO=0
RPO=0

fail_set() { # <set> <reason> [detail]
  log "restore-check-failed set=$1 reason=$2 run=$RUN_ID${3:+ detail=\"$3\"}"
}

# cleanup_run: delete this run's copy (Cluster first, then its ObjectStore) and prove the disks are gone. Always runs.
cleanup_run() { # <set>
  local set=$1 name=$CURRENT_NAME rc=0 left
  [ -n "$name" ] || return 0
  case "$name" in rc-*) ;; *) log "restore-check-cleanup set=$set result=refused name=$name"; return 1 ;; esac
  k delete clusters.postgresql.cnpg.io -l "$RUN_LABEL=$RUN_ID" --wait=false --ignore-not-found >/dev/null 2>&1 || rc=1
  local i
  for i in $(seq 1 120); do
    left=$(k get clusters.postgresql.cnpg.io,pods,persistentvolumeclaims -l "cnpg.io/cluster=$name" -o name 2>/dev/null | wc -l | tr -d ' ')
    left=$((left + $(k get clusters.postgresql.cnpg.io -l "$RUN_LABEL=$RUN_ID" -o name 2>/dev/null | wc -l)))
    [ "$left" = 0 ] && break
    sleep 5
  done
  [ "$left" = 0 ] || rc=1
  k delete objectstores.barmancloud.cnpg.io -l "$RUN_LABEL=$RUN_ID" --wait=true --timeout=120s --ignore-not-found >/dev/null 2>&1 || rc=1
  if [ "$rc" = 0 ]; then log "restore-check-cleanup set=$set result=ok run=$RUN_ID"
  else log "restore-check-cleanup set=$set result=failed run=$RUN_ID left=${left:-?} (a human decision: a stuck finalizer is never removed by this job; the sweeper retries)"; fi
  CURRENT_NAME=""
  return "$rc"
}

# ---------------------------------------------------------------------------------------------------------------------------
# Set: keycloak (CloudNativePG + plugin-barman-cloud)
# ---------------------------------------------------------------------------------------------------------------------------

kc_pg() { # <db> <sql>: a read-only statement in the copy's primary, as the local superuser over the socket
  k exec "$KC_POD" -c postgres -- psql -X -At -v ON_ERROR_STOP=1 -U postgres -d "$1" -c "$2"
}
kc_live() { # <sql>: the same statement on the live database, run FROM the copy's pod; the password goes in on stdin
  printf '%s\n' "$LIVE_KEYCLOAK_PASSWORD" | k exec -i "$KC_POD" -c postgres -- bash -c \
    'IFS= read -r PGPASSWORD; export PGPASSWORD; exec psql -X -At -v ON_ERROR_STOP=1 -h "$1" -p "$2" -U "$3" -d "$4" -c "$5"' \
    _ "$LIVE_KEYCLOAK_HOST" "$LIVE_KEYCLOAK_PORT" "$LIVE_KEYCLOAK_USER" "$LIVE_KEYCLOAK_DBNAME" "$1"
}
kc_ready() { # <name>
  k get clusters.postgresql.cnpg.io "$1" -o json 2>/dev/null | jq -e '
    ([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length > 0)
    or (.status.phase == "Cluster in healthy state")' >/dev/null
}

# The end-of-recovery line PostgreSQL writes when WAL replay ends: "last completed transaction was at log time <timestamp>". CNPG
# replays the WAL in the recovery JOB's pod (the promoted instance pod starts a fresh postgres, so pg_last_xact_replay_timestamp() is
# NULL there), and deletes that pod once the copy is up: the line is read from the job's pod while the copy is coming up.
kc_extract_ts() { # stdin: log text -> the timestamp, or nothing
  grep -o 'last completed transaction was at log time [^"\\]*' | tail -1 \
    | sed 's/^last completed transaction was at log time //' \
    | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:.]+[+-][0-9]{2}(:?[0-9]{2})?$' || true
}
KC_JOB_TS=""     # the newest such timestamp seen in a recovery job's pod
KC_JOB_LINES=""  # its recovery-related lines, kept for the diagnostics
kc_capture_job() { # <name>: remember what the recovery job's pod says (called while the copy is not Ready)
  local p txt ts
  for p in $(k get pods -l "cnpg.io/cluster=$1" -o name 2>/dev/null | grep -- '-full-recovery-'); do
    txt=$(k logs "$p" --all-containers --tail=-1 2>/dev/null) || continue
    ts=$(kc_extract_ts <<<"$txt"); [ -z "$ts" ] || KC_JOB_TS=$ts
    KC_JOB_LINES=$(grep -iE 'redo|recovery|last completed|restored log file|consistent|promot' <<<"$txt" | cut -c1-300 | tail -25)
  done
}
kc_log_timestamp() { # <name> -> the timestamp, or nothing: the recovery job's, else any pod of the copy still there
  local p
  if [ -n "$KC_JOB_TS" ]; then printf '%s\n' "$KC_JOB_TS"; return; fi
  for p in $(k get pods -l "cnpg.io/cluster=$1" -o name 2>/dev/null); do k logs "$p" --all-containers --tail=-1 2>/dev/null; done | kc_extract_ts
}

# When no RPO source answers, say what the copy looked like so the cause can be read from the log: which pods ran, whether the
# instance was ever in recovery in its current process, and the recovery-related lines of its logs. Names and numbers only.
kc_diag() { # <name>
  local p
  k get pods -l "cnpg.io/cluster=$1" --no-headers 2>/dev/null | sed 's/^/restore-check-info diag pod /'
  kc_pg postgres "select 'in_recovery=' || pg_is_in_recovery() || ' postmaster_start=' || pg_postmaster_start_time() || ' wal_lsn=' || pg_current_wal_lsn() || ' timeline=' || (select timeline_id from pg_control_checkpoint())" 2>&1 | sed 's/^/restore-check-info diag /'
  for p in $(k get pods -l "cnpg.io/cluster=$1" -o name 2>/dev/null); do
    k logs "$p" --all-containers --tail=-1 2>/dev/null | grep -iE 'redo|recovery|last completed|restored log file|consistent|promot|archive' | cut -c1-300 | head -25 | sed "s#^#restore-check-info diag $p #"
  done
  printf '%s\n' "$KC_JOB_LINES" | sed 's/^/restore-check-info diag recovery-job /'
  k get jobs --no-headers 2>/dev/null | sed 's/^/restore-check-info diag job /' || true
}

run_set_keycloak() {
  local set=keycloak cfg name suffix store cluster timeout target db t0 out pod src epoch age live_on tol
  cfg=$(jq -c .sets.keycloak "$CONFIG")
  timeout=$(jq -r .readyTimeoutSeconds <<<"$cfg"); target=$(jq -r .rpoTargetSeconds <<<"$cfg")
  db=$(jq -r .database <<<"$cfg"); live_on=$(jq -r .live.enabled <<<"$cfg"); tol=$(jq -r .live.toleranceRows <<<"$cfg")
  suffix=${RUN_ID##*-}; name="rc-$set-$suffix"; CURRENT_NAME=$name

  store=$(jq -c --arg n "$name" --arg run "$RUN_ID" --arg l "$RUN_LABEL" \
    '.metadata.name = $n | .metadata.labels[$l] = $run' "$TEMPLATES/keycloak-objectstore.json") || { fail_set $set bad_template; return 1; }
  cluster=$(jq -c --arg n "$name" --arg run "$RUN_ID" --arg l "$RUN_LABEL" \
    '.metadata.name = $n | .metadata.labels[$l] = $run | .spec.externalClusters[0].plugin.parameters.barmanObjectName = $n' \
    "$TEMPLATES/keycloak-cluster.json") || { fail_set $set bad_template; return 1; }
  # The guard: a copy that archives would write into the live serverName's path. Refuse to create one.
  if ! jq -e --arg ns "$NS" '(.spec | has("plugins") | not) and (.spec | has("backup") | not)
        and (.metadata.name | startswith("rc-")) and (.metadata.namespace == $ns) and (.spec.instances == 1)' <<<"$cluster" >/dev/null; then
    fail_set $set refused_template "the scratch Cluster would archive or sit outside the scratch namespace"; return 1
  fi

  printf '%s' "$store" | k apply -f - >/dev/null || { fail_set $set create_failed objectstore; return 1; }
  t0=$(now)
  printf '%s' "$cluster" | k apply -f - >/dev/null || { fail_set $set create_failed cluster; return 1; }
  KC_JOB_TS=""; KC_JOB_LINES=""
  while ! kc_ready "$name"; do
    kc_capture_job "$name"
    if [ $(( $(now) - t0 )) -ge "$timeout" ]; then
      fail_set $set timeout "copy not Ready after ${timeout}s; phase: $(k get clusters.postgresql.cnpg.io "$name" -o jsonpath='{.status.phase}' 2>/dev/null)"
      k get pods -l "cnpg.io/cluster=$name" --no-headers 2>/dev/null | sed 's/^/restore-check-info pod /' || true
      return 1
    fi
    sleep 2
  done
  RTO=$(( $(now) - t0 ))

  pod=$(k get clusters.postgresql.cnpg.io "$name" -o jsonpath='{.status.currentPrimary}' 2>/dev/null)
  [ -n "$pod" ] || { fail_set $set no_primary; return 1; }
  KC_POD=$pod

  # RPO: the commit time of the last transaction replayed during recovery, read from the restored data, never from backup metadata.
  src=replay
  out=$(kc_pg postgres "select coalesce(floor(extract(epoch from pg_last_xact_replay_timestamp()))::bigint::text, ''), coalesce(floor(extract(epoch from now() - pg_last_xact_replay_timestamp()))::bigint::text, '')" 2>/dev/null) || out=""
  epoch=${out%%|*}; age=${out#*|}
  if ! [[ "$epoch" =~ ^[0-9]+$ && "$age" =~ ^-?[0-9]+$ ]]; then
    src=log; epoch=""; age=""
    local ts; ts=$(kc_log_timestamp "$name")
    if [ -n "$ts" ]; then
      out=$(kc_pg postgres "select floor(extract(epoch from '$ts'::timestamptz))::bigint, floor(extract(epoch from now() - '$ts'::timestamptz))::bigint" 2>/dev/null) || out=""
      epoch=${out%%|*}; age=${out#*|}
    fi
  fi
  if ! [[ "$epoch" =~ ^[0-9]+$ && "$age" =~ ^-?[0-9]+$ ]]; then
    fail_set $set rpo_unknown "no replay timestamp and no end-of-recovery log line"
    kc_diag "$name"
    return 1
  fi
  [ "$age" -ge 0 ] || age=0
  RPO=$age
  log "restore-check-info set=$set run=$RUN_ID rpo_source=$src replay_epoch=$epoch"

  # The checks: each count is a number, at least its minimum, and (when asked) consistent with the live database.
  local line="" n sql min v lv
  while IFS=$'\t' read -r n sql min; do
    v=$(kc_pg "$db" "$sql" 2>/dev/null) || v=""
    if ! [[ "$v" =~ ^[0-9]+$ ]]; then fail_set $set count_failed "$n"; return 1; fi
    if [ "$v" -lt "$min" ]; then fail_set $set count_below_min "$n=$v min=$min"; return 1; fi
    line="$line $n=$v"
    if [ "$live_on" = true ]; then
      lv=$(kc_live "$sql" 2>/dev/null) || lv=""
      if ! [[ "$lv" =~ ^[0-9]+$ ]]; then fail_set $set live_unreachable "$n"; return 1; fi
      if [ "$v" -gt "$lv" ] || [ $(( lv - v )) -gt "$tol" ]; then fail_set $set live_mismatch "$n restored=$v live=$lv tolerance=$tol"; return 1; fi
      line="$line live_$n=$lv"
    fi
  done < <(jq -r '.counts[] | [.name, .sql, (.min // 0)] | @tsv' <<<"$cfg")
  log "restore-check-counts set=$set run=$RUN_ID$line"

  log "restore-check-ok set=$set rto_seconds=$RTO rpo_seconds=$RPO run=$RUN_ID"
  if [ "$RPO" -gt "$target" ]; then
    log "restore-check-rpo-exceeded set=$set rpo_seconds=$RPO target_seconds=$target run=$RUN_ID"
    return 3
  fi
  return 0
}

# ---------------------------------------------------------------------------------------------------------------------------

make_run_id() { printf '%s-%s' "$(date -u +%Y%m%dt%H%M%Sz)" "$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"; }

on_exit() { [ -z "$CURRENT_NAME" ] || cleanup_run "${CURRENT_SET:-unknown}" || true; }
trap on_exit EXIT
trap 'exit 143' TERM INT

young_runs() { # the number of scratch Clusters that carry a run label and are younger than the TTL (a run in progress)
  local ttl; ttl=$(jq -r .ttlSeconds "$CONFIG")
  k get clusters.postgresql.cnpg.io -l "$RUN_LABEL" -o json 2>/dev/null \
    | jq --argjson ttl "$ttl" '[.items[] | select((now - (.metadata.creationTimestamp | fromdateiso8601)) <= $ttl)] | length'
}

mode_run() {
  local rc=0 set r busy
  busy=$(young_runs)
  if [ "${busy:-0}" != 0 ]; then log "restore-check-skipped reason=other_run_in_progress"; return 0; fi
  for set in ${SETS:?SETS is required}; do
    RUN_ID=$(make_run_id); CURRENT_SET=$set
    if ! declare -F "run_set_$set" >/dev/null; then fail_set "$set" unknown_set; rc=1; continue; fi
    "run_set_$set"; r=$?
    [ "$r" = 0 ] || rc=1
    cleanup_run "$set" || rc=1
  done
  return "$rc"
}

mode_sweep() {
  local ttl kind n found=0
  ttl=$(jq -r .ttlSeconds "$CONFIG")
  for kind in $KINDS; do
    for n in $(k get "$kind" -l "$RUN_LABEL" -o json 2>/dev/null \
        | jq -r --argjson ttl "$ttl" '.items[] | select(.metadata.name | startswith("rc-")) | select((now - (.metadata.creationTimestamp | fromdateiso8601)) > $ttl) | .metadata.name'); do
      k delete "$kind" "$n" --wait=false --ignore-not-found >/dev/null && { log "restore-check-swept kind=$kind name=$n"; found=1; }
    done
  done
  [ "$found" = 1 ] || log "restore-check-swept none"
}

case "${1:-}" in
  run) mode_run ;;
  sweep) mode_sweep ;;
  *) echo "usage: restore-check.sh run|sweep" >&2; exit 2 ;;
esac
