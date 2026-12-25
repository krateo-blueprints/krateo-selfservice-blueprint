#!/usr/bin/env bash
# restore-check: restore each enabled backup set into a throwaway copy, check it, print one structured line, delete the copy.
#
#   restore-check.sh run     the weekly test (CronJob restore-check)
#   restore-check.sh probe   the daily light check of the ClickHouse sets: newest complete backup, its age, no restore (CronJob restore-check-probe)
#   restore-check.sh sweep   delete scratch objects older than the TTL (CronJob restore-check-sweeper)
#
# What it prints: on STDOUT, ONE JSON object per set per run, closed-set values only, no free text (the Alerts read it):
#   {"event":"krateo.backup.restore_check","set":"keycloak","result":"ok|failed","reason":"none|download|restore|count_mismatch|
#    chain_mismatch|chain_broken|data_corrupt|check_timeout|verify_failed|live_unreachable|timeout|rpo_exceeded|rpo_unknown","backup_id":"..","newest":"RFC 3339 UTC","rto_seconds":N,
#    "rpo_seconds":N,"run_id":".."}
# A field that is not known is OMITTED (never 0 or -1): no rto_seconds when the copy never became Ready, no rpo_seconds and no newest
# when the RPO could not be read, no backup_id when the locked copy's inventory could not be read. Everything else (progress, diagnostics, the
# cleanup outcome, what the sweeper deleted) goes to STDERR as free text for people.
#
# Rules this script keeps (the chart's tests assert them):
#   * Three kubectl call sites: `k`, which pins the namespace to the scratch namespace, `kr`, which can only `get` the source Cluster
#     (its image), in the SOURCE namespace, and `ksc`, which can only `get` one named ConfigMap (the audit verifier's scripts). No other kubectl line.
#   * It creates and deletes only objects whose name starts `rc-` and that carry the run label.
#   * The scratch Cluster it applies has no `plugins` and no `backup` stanza (it would write into the live serverName's path).
#   * It reads no Secret and prints no credential. The live comparison's password travels on stdin, never in an argument.
#
# A new backup set is a function run_set_<name> below plus its templates and values in the chart: it sets RTO and RPO (seconds),
# returns 0 when its copy checked out, and otherwise calls fail_set <reason> and returns 1. Cleanup is common (cleanup_run).
set -uo pipefail
SEAL_NS=""; SEAL_CM=""
SRC_NS=$(jq -r '.sets.keycloak.source.namespace // empty' "${CONFIG:?CONFIG is required}")
kr() { kubectl -n "$SRC_NS" get "$@"; }   # READ-ONLY, in the source namespace: a call that leaves the scratch namespace
ksc() { kubectl -n "$SEAL_NS" get configmap "$SEAL_CM" -o json; }   # READ-ONLY, ONE ConfigMap (krateo-audit-worm's scripts), only when a set has sealChain

CONFIG=${CONFIG:?CONFIG is required}
TEMPLATES=${TEMPLATES:-/config}
NS=$(jq -r .scratchNamespace "$CONFIG")
case "$NS" in restore-check-?*) ;; *) echo "restore-check-failed reason=bad_scratch_namespace"; exit 2 ;; esac
RUN_LABEL=restore-check.krateo.io/run
KINDS="clusters.postgresql.cnpg.io objectstores.barmancloud.cnpg.io"

k() { kubectl -n "$NS" "$@"; }
now() { date -u +%s; }
# STDOUT is for the one JSON line per set (fd 3); everything else is for people, on stderr.
exec 3>&1 1>&2
log() { printf '%s\n' "$*"; }

CH_POD=""        # the throwaway ClickHouse pod of the set being run, "" when there is none
RUN_ID=""        # the run being made, for the label and the lines
CURRENT_NAME=""  # the name of the scratch objects being made (rc-<set>-<suffix>)
# What is known of the run so far; "" means unknown and the field is left out of the line.
RTO=""; RPO=""; NEWEST=""; OLDEST=""; BACKUP_ID=""; CMP=""; MIXED=""; SEALS=""; DATA_CHECKSUMS=""; NOTIME=""
EVENT=krateo.backup.restore_check   # the daily light check prints krateo.backup.backup_probe

emit() { # <set> <result> <reason>
  jq -nc --arg set "$1" --arg result "$2" --arg reason "$3" --arg run "$RUN_ID" --arg bid "$BACKUP_ID" --arg newest "$NEWEST" \
    --arg rto "$RTO" --arg rpo "$RPO" --arg cmp "$CMP" --arg mixed "$MIXED" --arg ev "$EVENT" --arg oldest "$OLDEST" --arg seals "$SEALS" --arg dcs "$DATA_CHECKSUMS" --arg nt "$NOTIME" \
    '{event: $ev, set: $set, result: $result, reason: $reason}
     + (if $bid != "" then {backup_id: $bid} else {} end)
     + (if $newest != "" then {newest: $newest} else {} end)
     + (if $rto != "" then {rto_seconds: ($rto | tonumber)} else {} end)
     + (if $rpo != "" then {rpo_seconds: ($rpo | tonumber)} else {} end)
     + (if $cmp != "" then {comparison: $cmp} else {} end)
     + (if $mixed != "" then {mixed_versions: true} else {} end)
     + (if $oldest != "" then {oldest: $oldest} else {} end)
     + (if $seals != "" then {chain_seals: ($seals | tonumber)} else {} end)
     + (if $dcs != "" then {data_checksums: $dcs} else {} end)
     + (if $nt != "" then {rows_without_time: ($nt | tonumber)} else {} end)
     + {run_id: $run}' >&3
}
fail_set() { # <set> <reason> [detail for people, on stderr]
  [ -z "${3:-}" ] || log "restore-check: $1 failed ($2): $3"
  emit "$1" failed "$2"
}

# cfg_error <label selector>: when a pod of this run cannot start because a Secret it reads is not in the scratch namespace, or lacks a key,
# prints ONE sentence naming the Secret and the namespace and returns 0; else returns 1. Without it the pod sits in CreateContainerConfigError
# until the timeout, and the timeout says nothing about why. Only the kubelet's message is read (a Secret name, never a value) and nothing is read
# from a Secret: the pod's own status is enough.
cfg_error() {
  local msg name key
  msg=$(k get pods -l "$1" -o json 2>/dev/null | jq -r '[.items[]? | (.status.containerStatuses[]?, .status.initContainerStatuses[]?) | select(.state.waiting.reason == "CreateContainerConfigError") | .state.waiting.message] | first // empty') || return 1
  [ -n "$msg" ] || return 1
  # The kubelet says either `secret "NAME" not found` or `couldn't find key KEY in Secret NAMESPACE/NAME`: two causes, two sentences.
  key=$(sed -n "s/.*couldn't find key \([^ ]*\) in Secret.*/\1/p" <<<"$msg" | head -1)
  name=$(sed -n 's/.*secret "\([^"]*\)" not found.*/\1/p; s/.*in Secret [^ \/]*\/\([^ ]*\).*/\1/p' <<<"$msg" | head -1)
  [ -n "$name" ] || name=$(jq -r '.r.secretName // empty' "$CONFIG" 2>/dev/null)
  if [ -n "$key" ]; then
    printf 'the Secret %s in the scratch namespace %s has no key %s that the pod reads: add the key (README, Credentials), the pod cannot start without it\n' "${name:-with the read-only key}" "$NS" "$key"
  else
    printf 'the Secret %s is not in the scratch namespace %s: create it there (README, Credentials), the pod cannot start without it\n' "${name:-with the read-only key}" "$NS"
  fi
}

# cleanup_run: delete this run's copy (Cluster first, then its ObjectStore) and prove the disks are gone. Always runs.
cleanup_run() { # <set>
  local set=$1 name=$CURRENT_NAME rc=0 left
  [ -n "$name" ] || return 0
  case "$name" in rc-*) ;; *) log "restore-check-cleanup set=$set result=refused name=$name"; return 1 ;; esac
  local i
  if [ -n "$CH_POD" ]; then   # a ClickHouse set: its throwaway server is a Pod, gone when none carries the run label
    k delete pods -l "$RUN_LABEL=$RUN_ID" --wait=false --ignore-not-found >/dev/null 2>&1 || rc=1
    for i in $(seq 1 60); do
      left=$(k get pods -l "$RUN_LABEL=$RUN_ID" -o name 2>/dev/null | wc -l | tr -d ' ')
      [ "$left" = 0 ] && break
      sleep 2
    done
    [ "${left:-1}" = 0 ] || rc=1
    CH_POD=""
    if [ "$rc" = 0 ]; then log "restore-check-cleanup set=$set result=ok run=$RUN_ID"
    else log "restore-check-cleanup set=$set result=failed run=$RUN_ID left=${left:-?} (the sweeper retries)"; fi
    CURRENT_NAME=""
    return "$rc"
  fi
  k delete clusters.postgresql.cnpg.io -l "$RUN_LABEL=$RUN_ID" --wait=false --ignore-not-found >/dev/null 2>&1 || rc=1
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
KC_JOB_LSN=""    # the LSN of its "redo done at <lsn>" line: how far the archive was replayed (set even when the database is idle)
KC_JOB_LINES=""  # its recovery-related lines, kept for the diagnostics
kc_capture_job() { # <name>: remember what the recovery job's pod says (called while the copy is not Ready)
  local p txt ts lsn
  for p in $(k get pods -l "cnpg.io/cluster=$1" -o name 2>/dev/null | grep -- '-full-recovery-'); do
    txt=$(k logs "$p" --all-containers --tail=-1 2>/dev/null) || continue
    ts=$(kc_extract_ts <<<"$txt"); [ -z "$ts" ] || KC_JOB_TS=$ts
    lsn=$(grep -o 'redo done at [0-9A-F]*/[0-9A-F]*' <<<"$txt" | tail -1 | sed 's/^redo done at //' || true); [ -z "$lsn" ] || KC_JOB_LSN=$lsn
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

# What is restorable, read from the LOCKED COPY ITSELF and not from the live cluster: the inventory step (`backup-copier inventory`, an
# init container with the read-only restore credential) lists the copy's base/ and wals/ and writes one JSON line to INVENTORY_FILE:
# the newest DONE backup (its backup.info exists, and the copier writes that last), its end_xlog, end_time and begin_time, the oldest
# DONE backup's begin_time, and the newest WAL segment. Sets BACKUP_ID, SRC_END_LSN, SRC_STOP (the newest backup's end_time),
# SRC_FIRST (the oldest backup's begin_time), INV_WAL (24 hex digits) and INV_WHY (why the inventory is unusable, "" if usable).
SRC_STOP=""; SRC_FIRST=""; SRC_END_LSN=""; SRC_IMAGE=""; INV_WAL=""; INV_WHY=""
kc_read_source() { # <source cluster>
  local inv
  BACKUP_ID=""; SRC_STOP=""; SRC_FIRST=""; SRC_END_LSN=""; SRC_IMAGE=""; INV_WAL=""; INV_WHY=""
  # The copy runs the source's own image (status.image): a Cluster with no image gets the operator's current default, and a physical
  # restore onto another major version fails. This is the one thing read from the live cluster (get on its Cluster).
  SRC_IMAGE=$(kr clusters.postgresql.cnpg.io "$1" -o json 2>/dev/null | jq -r '.status.image // empty') || SRC_IMAGE=""
  [[ "$SRC_IMAGE" =~ ^[A-Za-z0-9._/:@-]+$ ]] || SRC_IMAGE=""
  if ! inv=$(jq -c . "${INVENTORY_FILE:-/nonexistent}" 2>/dev/null) || [ -z "$inv" ]; then
    INV_WHY="no inventory of the locked copy (the inventory step did not write one)"; return 0
  fi
  if [ "$(jq -r '.event' <<<"$inv")" != krateo.backup.inventory ] || [ "$(jq -r '.result' <<<"$inv")" != ok ]; then
    INV_WHY="the inventory of the locked copy failed: reason $(jq -r '.reason // "unknown"' <<<"$inv" | tr -cd 'a-z_')"; return 0
  fi
  BACKUP_ID=$(jq -r '.backup_id // empty' <<<"$inv")
  SRC_END_LSN=$(jq -r '.end_xlog // empty' <<<"$inv")
  SRC_STOP=$(jq -r '.end_time // empty | fromdateiso8601? // empty' <<<"$inv")
  SRC_FIRST=$(jq -r '.oldest_begin_time // empty | fromdateiso8601? // empty' <<<"$inv")
  INV_WAL=$(jq -r '.newest_wal // empty' <<<"$inv")
  [[ "$SRC_END_LSN" =~ ^[0-9A-F]+/[0-9A-F]+$ ]] || { SRC_END_LSN=""; INV_WHY="the newest backup's end_xlog is not an LSN"; }
  [[ "$SRC_STOP" =~ ^[0-9]+$ ]] || { SRC_STOP=""; INV_WHY="the newest backup's end_time is unreadable"; }
  [[ "$SRC_FIRST" =~ ^[0-9]+$ ]] || { SRC_FIRST=""; INV_WHY="the oldest backup's begin_time is unreadable"; }
  [[ "$INV_WAL" =~ ^[0-9A-F]{24}$ ]] || { INV_WAL=""; INV_WHY="the newest WAL segment name is unreadable"; }
  [ -n "$BACKUP_ID" ] || INV_WHY="the newest backup has no id"
  return 0
}

# Integrity of the restored copy. A successful recovery does not prove intact data: a changed byte in a base backup restores without an
# error and is noticed only when the page is read, and only with data checksums on. So, on the copy, in this order:
#   1. SHOW data_checksums, on or off, goes into the result line (data_checksums). Off is said plainly (below), never hidden.
#   2. A complete read: pg_dump of EVERY database to /dev/null (all rows, TOAST included; `select count(*)` can skip columns and TOAST).
#      With checksums on, a damaged page fails here. The dump goes nowhere: it is sign-in data, and it never reaches a log or a file.
#   3. pg_amcheck --all --heapallindexed: pg_dump does not read indexes, and with checksums off this is the only check of structure.
# Any failure is data_corrupt, naming the database and the table (identifiers only). ONE time budget (integrityTimeoutSeconds) for all
# of it; running out is check_timeout. A missing tool (exit 127) is verify_failed, not corruption.
KC_AM_FILTER='sed -nE "s/^(heap table|btree index) \"([^\"]*)\".*/\1 \2/p"' # pg_amcheck prints: heap table "db.schema.relation", block 0, offset 1:
# Every command in the pod ends by printing its OWN exit code as the last line (rc=N). kubectl exec returns 1 for a dropped connection, an evicted
# or killed pod and the like, which says nothing about the data: no rc line = the command did not finish there = verify_failed ("the
# connection to the copy was lost"), never data_corrupt. data_corrupt needs EVIDENCE: a relation named by pg_amcheck, or the server's own words
# for damage in pg_dump's error, read INSIDE the pod and passed out only as the fixed word DAMAGE (never as text).
KC_DAMAGE_WORDS='page verification failed|invalid page|could not read block|missing chunk number|unexpected chunk number|could not open file|invalid memory alloc request size|XX[0-9]{3}'
KC_DUMP_ALL='pg_dump -U postgres -d "$1" >/dev/null 2>/run/dump.err; rc=$?; if [ "$rc" -ne 0 ] && grep -qE "'$KC_DAMAGE_WORDS'" /run/dump.err 2>/dev/null; then echo DAMAGE; fi; rm -f /run/dump.err; echo rc=$rc'
KC_DUMP_TABLE='pg_dump -U postgres -d "$1" -t "$2" >/dev/null 2>/run/dump.err; rc=$?; if [ "$rc" -ne 0 ] && grep -qE "'$KC_DAMAGE_WORDS'" /run/dump.err 2>/dev/null; then echo DAMAGE; fi; rm -f /run/dump.err; echo rc=$rc'
kc_exec() { # <seconds> <script> [args]: KC_OUT = the output without the rc line, KC_RC = the pod shell's own exit code ("" = never finished), KC_S = the exec status
  local left=$1 script=$2 raw last; shift 2
  raw=$(k exec "$KC_POD" -c postgres -- timeout -k 5 "$left" sh -c "$script" _ "$@" 2>/dev/null); KC_S=$?
  last=$(printf '%s\n' "$raw" | tail -n 1); KC_RC=""; KC_OUT=$raw
  if [[ "$last" =~ ^rc=([0-9]+)$ ]]; then KC_RC=${BASH_REMATCH[1]}; KC_OUT=$(printf '%s\n' "$raw" | sed '$d'); fi
  return 0
}
kc_lost() { fail_set "$1" verify_failed "the connection to the copy was lost while $2 (exec exit $KC_S, no result from inside the pod): the data was not judged"; }
KC_AM_SCRIPT=': >/run/amcheck.out 2>/dev/null || { echo rc=125; exit 0; }; pg_amcheck -U postgres --all --heapallindexed --install-missing >/run/amcheck.out 2>/run/amcheck.err; rc=$?; '"$KC_AM_FILTER"' /run/amcheck.out | head -5; grep "^pg_amcheck:" /run/amcheck.err | grep -v "DETAIL\|)=(\|Key (" | head -3 | cut -c1-200 | sed "s/^/TOOL /"; cat /run/amcheck.out /run/amcheck.err | grep -v "DETAIL\|)=(\|Key (" | head -4 | cut -c1-200 | sed "s/^/RAW /"; rm -f /run/amcheck.out /run/amcheck.err; echo rc=$rc'
kc_integrity() { # <set>: sets DATA_CHECKSUMS; 0 = intact, 1 = failed (fail_set already printed)
  local set=$1 budget c0 left dbs d t tabs bad s
  budget=$(jq -r '.sets.keycloak.integrityTimeoutSeconds // 1800' "$CONFIG"); c0=$(now)
  DATA_CHECKSUMS=$(kc_pg postgres "show data_checksums" 2>/dev/null) || DATA_CHECKSUMS=""
  case "$DATA_CHECKSUMS" in on|off) ;; *) DATA_CHECKSUMS=""; fail_set "$set" verify_failed "SHOW data_checksums of the copy is unreadable"; return 1 ;; esac
  if [ "$DATA_CHECKSUMS" = off ]; then
    log "restore-check: $set data_checksums=off: pages carry no checksum, so a changed byte inside ROW DATA (not in the page structure) is NOT noticed by this check; structural damage is, by pg_amcheck"
  else
    log "restore-check: $set data_checksums=on"
  fi
  dbs=$(kc_pg postgres "select datname from pg_database where datallowconn and datname <> 'template0' order by 1" 2>/dev/null) || dbs=""
  [ -n "$dbs" ] || { fail_set "$set" verify_failed "the databases of the copy could not be listed"; return 1; }
  while IFS= read -r d; do
    [[ "$d" =~ ^[A-Za-z0-9_.-]+$ ]] || { fail_set "$set" verify_failed "a database of the copy has a name this check does not read"; return 1; }
    left=$(( budget - ($(now) - c0) )); [ "$left" -ge 1 ] || { fail_set "$set" check_timeout "the integrity check took more than ${budget}s (at database $d)"; return 1; }
    kc_exec "$left" "$KC_DUMP_ALL" "$d"
    if [ -z "$KC_RC" ]; then
      if [ "$KC_S" = 124 ]; then fail_set "$set" check_timeout "the complete read of database $d took more than ${budget}s"; else kc_lost "$set" "reading database $d"; fi
      return 1
    fi
    [ "$KC_RC" = 127 ] && { fail_set "$set" verify_failed "pg_dump is not in the copy's image"; return 1; }
    if [ "$KC_RC" != 0 ]; then
      if ! grep -qx DAMAGE <<<"$KC_OUT"; then
        fail_set "$set" verify_failed "pg_dump of database $d exited $KC_RC without saying the data is damaged (no server error of the damage kind): not judged as corruption"; return 1
      fi
      # the server said so. Which table: the same read one table at a time, for the failure only; names only
      bad=""
      tabs=$(kc_pg "$d" "select format('%I.%I', schemaname, tablename) from pg_tables where schemaname not in ('pg_catalog','information_schema') order by 1" 2>/dev/null) || tabs=""
      while IFS= read -r t; do
        [ -n "$t" ] || continue
        [[ "$t" =~ ^[A-Za-z0-9_.\"-]+$ ]] || continue
        left=$(( budget - ($(now) - c0) )); [ "$left" -ge 1 ] || break
        kc_exec "$left" "$KC_DUMP_TABLE" "$d" "$t"
        if [ -z "$KC_RC" ]; then
          if [ "$KC_S" = 124 ]; then fail_set "$set" check_timeout "finding the damaged table of database $d took more than ${budget}s (no table is named)"; else kc_lost "$set" "locating the damage in database $d"; fi
          return 1
        fi
        if [ "$KC_RC" != 0 ] && grep -qx DAMAGE <<<"$KC_OUT"; then bad=$t; break; fi
      done <<<"$tabs"
      fail_set "$set" data_corrupt "the complete read (pg_dump) of database $d fails with the server's own damage error${bad:+ at table $bad}: the backup holds damaged data"; return 1
    fi
  done <<<"$dbs"
  left=$(( budget - ($(now) - c0) )); [ "$left" -ge 1 ] || { fail_set "$set" check_timeout "the integrity check took more than ${budget}s (before pg_amcheck)"; return 1; }
  # Out of the pod come only: relation names (heap table / btree index, as db.schema.name), the tool's own messages (lines that start with
  # "pg_amcheck:", which say why it could not run) and the exit code; the rest of its output (it can quote values) stays in files that are removed.
  kc_exec "$left" "$KC_AM_SCRIPT"
  if [ -z "$KC_RC" ]; then
    if [ "$KC_S" = 124 ]; then fail_set "$set" check_timeout "pg_amcheck took more than the ${budget}s budget"; else kc_lost "$set" "running pg_amcheck"; fi
    return 1
  fi
  s=$KC_RC
  if [ "$s" = 127 ]; then fail_set "$set" verify_failed "pg_amcheck is not in the copy's image"; return 1; fi
  if [ "$s" = 125 ]; then fail_set "$set" verify_failed "the copy's pod has no writable /run for pg_amcheck's own output"; return 1; fi
  if [ "$s" != 0 ]; then
    if grep -qE '^(heap table|btree index) ' <<<"$KC_OUT"; then
      fail_set "$set" data_corrupt "pg_amcheck (exit $s) finds damage in the restored copy: $(grep -E '^(heap table|btree index) ' <<<"$KC_OUT" | tr '\n' ';')"; return 1
    fi
    fail_set "$set" verify_failed "pg_amcheck exited $s and named no relation: not judged as corruption${KC_OUT:+ ($(grep -v '^RAW ' <<<"$KC_OUT" | head -2 | tr '\n' ';'))}"; return 1
  fi
  log "restore-check: $set integrity ok: complete read of $(grep -c . <<<"$dbs") database(s), pg_amcheck clean, data_checksums=$DATA_CHECKSUMS"
  return 0
}

run_set_keycloak() {
  local set=keycloak cfg name suffix store cluster timeout target db t0 out pod src epoch age live_on tol
  RTO=""; RPO=""; NEWEST=""; BACKUP_ID=""; DATA_CHECKSUMS=""
  cfg=$(jq -c .sets.keycloak "$CONFIG")
  timeout=$(jq -r .readyTimeoutSeconds <<<"$cfg"); target=$(jq -r --arg s "$set" '.rpoTargetSeconds[$s]' "$CONFIG")
  db=$(jq -r .database <<<"$cfg"); live_on=$(jq -r .live.enabled <<<"$cfg"); tol=$(jq -r .live.toleranceRows <<<"$cfg")
  suffix=${RUN_ID##*-}; name="rc-$set-$suffix"; CURRENT_NAME=$name
  kc_read_source "$(jq -r .source.cluster <<<"$cfg")"

  if [ -n "$INV_WHY" ]; then
    fail_set $set verify_failed "$INV_WHY: there is nothing to restore from or to check the copy against"; return 1
  fi
  if [ -z "$SRC_IMAGE" ]; then
    fail_set $set restore "the source Cluster's status.image could not be read: the copy must run the source's own image, never a default"; return 1
  fi

  store=$(jq -c --arg n "$name" --arg run "$RUN_ID" --arg l "$RUN_LABEL" \
    '.metadata.name = $n | .metadata.labels[$l] = $run' "$TEMPLATES/keycloak-objectstore.json") || { fail_set $set restore "bad template"; return 1; }
  cluster=$(jq -c --arg n "$name" --arg run "$RUN_ID" --arg l "$RUN_LABEL" --arg img "$SRC_IMAGE" \
    '.spec.imageName = $img | .metadata.name = $n | .metadata.labels[$l] = $run | .spec.externalClusters[0].plugin.parameters.barmanObjectName = $n' \
    "$TEMPLATES/keycloak-cluster.json") || { fail_set $set restore "bad template"; return 1; }
  # The guard: a copy that archives would write into the live serverName's path. Refuse to create one.
  if ! jq -e --arg ns "$NS" '(.spec | has("plugins") | not) and (.spec | has("backup") | not)
        and (.metadata.name | startswith("rc-")) and (.metadata.namespace == $ns) and (.spec.instances == 1)' <<<"$cluster" >/dev/null; then
    fail_set $set restore "the scratch Cluster would archive or sit outside the scratch namespace"; return 1
  fi

  # The copy holds password hashes, code-app seeds and signing keys: it never starts without its network rule (restore-check-keycloak, part
  # of the chart's scratch namespace). The copy is created only with its network rule.
  if [ "$(jq -r '(.networkPolicy.enabled // false) and (.networkPolicy.keycloak.enabled // false)' "$CONFIG")" = true ]; then
    if ! k get networkpolicies.networking.k8s.io restore-check-keycloak -o name >/dev/null 2>&1; then
      fail_set $set restore "the network rule restore-check-keycloak is not in the scratch namespace: the copy is not created without it"; return 1
    fi
  fi
  printf '%s' "$store" | k apply -f - >/dev/null || { fail_set $set restore "create objectstore"; return 1; }
  t0=$(now)
  printf '%s' "$cluster" | k apply -f - >/dev/null || { fail_set $set restore "create cluster"; return 1; }
  KC_JOB_TS=""; KC_JOB_LSN=""; KC_JOB_LINES=""
  while ! kc_ready "$name"; do
    kc_capture_job "$name"
    if msg=$(cfg_error "cnpg.io/cluster=$name"); then fail_set $set restore "$msg"; return 1; fi
    if [ $(( $(now) - t0 )) -ge "$timeout" ]; then
      fail_set $set timeout "copy not Ready after ${timeout}s; phase: $(k get clusters.postgresql.cnpg.io "$name" -o jsonpath='{.status.phase}' 2>/dev/null)"
      k get pods -l "cnpg.io/cluster=$name" --no-headers 2>/dev/null | sed 's/^/restore-check-info pod /' || true
      return 1
    fi
    sleep 2
  done
  RTO=$(( $(now) - t0 ))
  kc_capture_job "$name"   # the recovery job's pod may still be there: read its log once more

  pod=$(k get clusters.postgresql.cnpg.io "$name" -o jsonpath='{.status.currentPrimary}' 2>/dev/null)
  [ -n "$pod" ] || { fail_set $set restore "no primary"; return 1; }
  KC_POD=$pod

  # The copy must run the SOURCE's PostgreSQL major: a physical restore cannot cross majors. The image is the source's own, so this
  # holds unless the image tag names another major than the server that came up; say so plainly instead of failing on a later count.
  local want_major got_ver
  want_major=$(sed -nE 's#^.*:([0-9]+)([.@-].*)?$#\1#p' <<<"$SRC_IMAGE")
  if [ -n "$want_major" ]; then
    got_ver=$(kc_pg postgres "show server_version_num" 2>/dev/null) || got_ver=""
    [ -n "$got_ver" ] || got_ver=unknown
    if ! [[ "$got_ver" =~ ^[0-9]+$ ]] || [ $(( got_ver / 10000 )) -ne "$want_major" ]; then
      fail_set $set restore "PostgreSQL major mismatch: the source is major $want_major, the copy reports server_version_num=$got_ver"; return 1
    fi
  fi

  # The copy's data is read back completely before anything else is said about it (see kc_integrity).
  kc_integrity "$set" || return 1

  # What the copy holds, read from the restored data and the recovery job's own log, never from backup metadata:
  #  - the commit time of the last transaction replayed (pg_last_xact_replay_timestamp(), else the "last completed transaction" log
  #    line). It is evidence of what was replayed; an idle database has an old one, so it is NOT the RPO.
  #  - the LSN the recovery replayed to ("redo done at"), which is how far along the archive the copy got whether or not anyone wrote.
  src=replay
  out=$(kc_pg postgres "select coalesce(floor(extract(epoch from pg_last_xact_replay_timestamp()))::bigint::text, '')" 2>/dev/null) || out=""
  epoch=$out
  if ! [[ "$epoch" =~ ^[0-9]+$ ]]; then
    src=log; epoch=""
    local ts; ts=$(kc_log_timestamp "$name")
    if [ -n "$ts" ]; then
      out=$(kc_pg postgres "select floor(extract(epoch from '$ts'::timestamptz))::bigint" 2>/dev/null) || out=""
      epoch=$out
    fi
  fi
  [[ "$epoch" =~ ^[0-9]+$ ]] || epoch=""
  local lsn=""; [[ "$KC_JOB_LSN" =~ ^[0-9A-F]+/[0-9A-F]+$ ]] && lsn=$KC_JOB_LSN
  log "restore-check: $set evidence replay_source=$src last_commit_epoch=${epoch:-none} redo_lsn=${lsn:-none} backup_end_lsn=${SRC_END_LSN:-none}"

  # The success criteria, from the locked copy's own inventory: the copy has everything up to the newest DONE backup in it, and has
  # consumed the newest WAL segment in it, and the recovered point lies inside [oldest backup's begin, now]. There is no weaker
  # criterion to fall back to: an LSN that cannot be read fails.
  if [ -z "$lsn" ]; then
    fail_set $set verify_failed "the recovery's \"redo done at\" LSN is unreadable: cannot show the copy reaches the newest backup"; kc_diag "$name"; return 1
  fi
  local reached walok
  reached=$(kc_pg postgres "select pg_wal_lsn_diff('$lsn', '$SRC_END_LSN') >= 0" 2>/dev/null) || reached=""
  [ "$reached" = t ] || { fail_set $set verify_failed "the copy replayed to $lsn, short of the newest backup's end $SRC_END_LSN (or the comparison failed)"; return 1; }
  # The newest WAL segment of the locked copy: the segment name is the timeline (8 digits) then the position (16 digits); the copy's
  # redo position, as a segment name of its own server (its segment size), must not be before the copy's newest segment.
  walok=$(kc_pg postgres "select substr(pg_walfile_name('$lsn'), 9) >= '${INV_WAL:8}'" 2>/dev/null) || walok=""
  [ "$walok" = t ] || { fail_set $set verify_failed "the copy replayed to $lsn, before the newest WAL segment $INV_WAL of the locked copy (or the comparison failed)"; return 1; }
  # The newest point the copy proves it holds: the later of its last commit and the newest backup's stop (the copy has everything up to
  # that backup). RPO is measured from it to now, against the backup chain: a quiet database does not age it.
  local point=$SRC_STOP
  [ -z "$epoch" ] || [ "$epoch" -le "$point" ] || point=$epoch
  if [ "$point" -lt "$SRC_FIRST" ] || [ "$point" -gt "$(now)" ]; then
    fail_set $set verify_failed "the recovered point ($point) is outside the recoverability window [$SRC_FIRST, now]"; return 1
  fi
  RPO=$(( $(now) - point ))
  NEWEST=$(jq -rn --argjson e "$point" '$e | todate')
  log "restore-check: $set newest=$NEWEST backup_id=${BACKUP_ID:-unknown}"

  # The checks: each count is a number, at least its minimum, and (when asked) consistent with the live database.
  local line="" n sql min v lv
  while IFS=$'\t' read -r n sql min; do
    v=$(kc_pg "$db" "$sql" 2>/dev/null) || v=""
    if ! [[ "$v" =~ ^[0-9]+$ ]]; then fail_set $set verify_failed "count $n"; return 1; fi
    if [ "$v" -lt "$min" ]; then fail_set $set verify_failed "count $n=$v below min $min"; return 1; fi
    line="$line $n=$v"
    if [ "$live_on" = true ]; then
      lv=$(kc_live "$sql" 2>/dev/null) || lv=""
      if ! [[ "$lv" =~ ^[0-9]+$ ]]; then
        fail_set $set live_unreachable "the copy restored and passed its own checks (integrity and counts above); only the live database could not be read for count $n. Check networkPolicy.keycloak.livePeers and livePorts, the connection Secret named in sets.keycloak.live.connectionSecret and that its role can SELECT. This is not shown to be a broken backup"; return 1
      fi
      if [ "$v" -gt "$lv" ] || [ $(( lv - v )) -gt "$tol" ]; then fail_set $set count_mismatch "$n restored=$v live=$lv tolerance=$tol"; return 1; fi
      line="$line live_$n=$lv"
    fi
  done < <(jq -r '.counts[] | [.name, .sql, (.min // 0)] | @tsv' <<<"$cfg")
  log "restore-check: $set counts$line"

  if [ "$RPO" -gt "$target" ]; then
    fail_set $set rpo_exceeded "rpo $RPO s over the target $target s"
    return 3
  fi
  emit $set ok none
  return 0
}

# ---------------------------------------------------------------------------------------------------------------------------
# Sets: audit and billing (ClickHouse tables written by BACKUP ... TO S3; objects <url>/<set>/<chain>/<backup>/ with metadata.json)
# ---------------------------------------------------------------------------------------------------------------------------
# Everything runs in a throwaway ClickHouse pod of its own in the scratch namespace, listening on localhost: the platform's own
# ClickHouse is never touched, and ClickHouse itself lists and reads the storage (the s3 function), so the only credential is the
# read-only key, which reaches the pod as environment and is substituted INSIDE the pod: this script never reads it.
# Steps that are not settled are one small function each: ch_restore_stmt (the RESTORE statement of a table) and the count rules.

# ch_sql <seconds> : OUR statements on stdin (never text from the bucket), @@AK@@ / @@SK@@ replaced by the key inside the pod, run by
# clickhouse-client under a limit. Exit 124 = the limit was reached (an untrusted storage certificate makes ClickHouse retry for minutes
# instead of failing). clickhouse-client prints a failed query with its error, and after the replacement that text holds the real key, so
# stderr leaves the pod only with both key values replaced by [hidden].
ch_sql() {
  k exec -i "$CH_POD" -c clickhouse -- bash -c '
    shopt -u patsub_replacement 2>/dev/null
    sql=$(cat); sql=${sql//@@AK@@/$S3_AK}; sql=${sql//@@SK@@/$S3_SK}
    e=$(mktemp); printf "%s" "$sql" | timeout -k 5 "$1" clickhouse-client --multiquery 2>"$e"; rc=$?
    err=$(cat "$e"); rm -f "$e"
    [ -z "$S3_AK" ] || err=${err//"$S3_AK"/[hidden]}; [ -z "$S3_SK" ] || err=${err//"$S3_SK"/[hidden]}
    [ -z "$err" ] || printf "%s\n" "$err" >&2
    exit $rc' _ "$1"
}
# ch_one <seconds> : ONE statement that came from the bucket (a table definition), body on stdin. It goes to the server's HTTP interface
# on 127.0.0.1:8123 from inside the pod, which takes exactly one statement per request and has no client-side features (clickhouse-client
# runs several statements and can read the client's own files, whose environment holds the key). The pod's bash does the HTTP itself
# (/dev/tcp), so nothing is installed; the body comes from stdin, nothing of the definition is in an argument, and the key variables
# are removed from the environment of the call anyway. A status other than 200 is a failure and the server's message goes to stderr.
CH_ONE_SCRIPT='
f=$(mktemp) || exit 1; cat >"$f"; n=$(wc -c <"$f" | tr -d " ")
exec 3<>/dev/tcp/127.0.0.1/${1:-8123} || exit 1
printf "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: %s\r\nConnection: close\r\n\r\n" "$n" >&3
cat "$f" >&3; rm -f "$f"
resp=$(cat <&3); exec 3>&-
status=$(printf "%s" "$resp" | head -n 1 | cut -d" " -f2)
[ "$status" = 200 ] && exit 0
body=$(printf "%s" "$resp" | tr -d "\r" | sed "1,/^$/d")
printf "HTTP %s: %s\n" "$status" "$body" | head -c 600 >&2; exit 1'
ch_one() {
  k exec -i "$CH_POD" -c clickhouse -- env -u S3_AK -u S3_SK timeout -k 5 "$1" bash -c "$CH_ONE_SCRIPT" _ 8123
}

# The statements that restore one table into the throwaway server, ONE way for every table of every set (measured by the backup chart's own
# tests on a server WITHOUT Keeper): 1. the table is created first, from its definition READ FROM THE BACKUP (never written in this chart;
# a Replicated engine is edited to the plain engine of the same family, every other definition is created exactly as it is); 2. merges and
# row-TTL clean-up are stopped for THAT table (a server-wide stop before the restore reaches only tables that already exist, so a table
# created by the RESTORE could merge before the counts); 3. RESTORE TABLE into it with create_table = 'must-exist' (and
# allow_different_table_def = 1 only where the engine was edited). One function, so a change of the order is one place.
ch_restore_stmt() { # <db.table> <backup url> <edited: 1|0>; the statements after the create
  local t=$1 u=$2 edited=${3:-0} extra=""
  [ "$edited" = 1 ] && extra=", allow_different_table_def = 1"
  printf 'SYSTEM STOP MERGES %s;\nSYSTEM STOP TTL MERGES %s;\n' "$t" "$t"
  printf "RESTORE TABLE %s FROM S3('%s','@@AK@@','@@SK@@') SETTINGS create_table = 'must-exist'%s;\n" "$t" "$u" "$extra"
}
# A definition file of the backup (ATTACH TABLE _ UUID '..' (columns) ENGINE = ReplicatedMergeTree('path', 'replica'[, args]) ...) as a CREATE
# of <db.table> with a plain engine of the same family; nothing else in it changes.
ch_plain_definition() { # <db.table>, the definition on stdin
  sed -E -e "s/^(ATTACH|CREATE) TABLE [^ ]+( UUID '[^']*')?/CREATE TABLE $1/" \
         -e "s/Replicated([A-Za-z]*MergeTree)\\('[^']*', *'[^']*'(, *)?/\\1(/" \
         -e "s/Replicated([A-Za-z]*MergeTree)( |\$)/\\1\\2/"
}

# The comparison, ONE function: <plain count> <final count or ""> <the table's entry of metadata.json>. Merges are stopped on the throwaway
# server, so nothing changes between the restore and the count. It sets CMP_KIND to exact, range or not_compared and CMP_WHY, returns 0 when
# nothing disagrees. A count the backup could not take (null) is not compared: never a pass of that comparison and never zero.
#   plain count:   between rows_before and rows_after (equal bounds = exact)
#   FINAL count:   only for a merging engine, between rows_final_before and rows_final_after, when both are recorded
#   neither recorded: the plain count has nothing to be compared with, which is a failure (verify_failed upstream)
CMP_KIND=""; CMP_WHY=""
ch_compare() {
  local n=$1 f=$2 e=$3 b a fb fa merges lo hi kind=exact
  b=$(jq -r '.rows_before // empty' <<<"$e"); a=$(jq -r '.rows_after // empty' <<<"$e")
  fb=$(jq -r '.rows_final_before // empty' <<<"$e"); fa=$(jq -r '.rows_final_after // empty' <<<"$e")
  merges=$(jq -r '.merges_rows // false' <<<"$e")
  CMP_WHY=$(jq -r '.note // empty' <<<"$e")
  if [[ "$b" =~ ^[0-9]+$ && "$a" =~ ^[0-9]+$ ]]; then
    lo=$(( b < a ? b : a )); hi=$(( b < a ? a : b ))
    [ "$lo" = "$hi" ] || kind=range
    if [ "$n" -lt "$lo" ] || [ "$n" -gt "$hi" ]; then CMP_KIND=$kind; CMP_WHY="plain count $n outside [$lo, $hi]"; return 1; fi
  else
    CMP_KIND=not_compared; CMP_WHY="the backup has no plain count${CMP_WHY:+: $CMP_WHY}"; return 2
  fi
  if [ "$merges" = true ]; then
    if [[ "$fb" =~ ^[0-9]+$ && "$fa" =~ ^[0-9]+$ && "$f" =~ ^[0-9]+$ ]]; then
      lo=$(( fb < fa ? fb : fa )); hi=$(( fb < fa ? fa : fb ))
      [ "$lo" = "$hi" ] || kind=range
      if [ "$f" -lt "$lo" ] || [ "$f" -gt "$hi" ]; then CMP_KIND=$kind; CMP_WHY="FINAL count $f outside [$lo, $hi]"; return 1; fi
    else
      kind=not_compared; CMP_WHY="FINAL count not compared${CMP_WHY:+: $CMP_WHY}"
    fi
  fi
  CMP_KIND=$kind
  return 0
}

ch_version_gt() { # <a> <b>: version a is newer than version b
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ]
}

ch_image() { # <version> -> the image reference for it, or nothing when the set lists none
  jq -r --arg v "$1" '.imageRepository as $r | .images[$v] // empty | "\($r):\($v)@\(.)"' <<<"$cfg"
}
ch_start_pod() { # <name> <image>: apply the throwaway pod and wait for it; return 1 (and say why) on failure
  local pod
  pod=$(jq -c --arg n "$1" --arg run "$RUN_ID" --arg l "$RUN_LABEL" --arg img "$2" \
      '.metadata.name = $n | .metadata.labels[$l] = $run | .spec.containers[0].image = $img' "$TEMPLATES/$set-pod.json") || return 1
  # The guard: the throwaway server is named rc-*, sits in the scratch namespace, has no host access and mounts no Secret volume.
  jq -e --arg ns "$NS" '(.metadata.name | startswith("rc-")) and (.metadata.namespace == $ns)
        and ((.spec | has("hostNetwork") | not) and (.spec | has("hostPID") | not))
        and ([.spec.volumes[]? | select(has("secret") or has("hostPath"))] | length == 0)' <<<"$pod" >/dev/null || return 1
  CH_POD=$1
  printf '%s' "$pod" | k apply -f - >/dev/null || return 1
  # Waited for in slices, so that a pod that cannot read its Secret is told at once and not after ${ready}s (CH_CFG_ERR names the Secret and the namespace).
  CH_CFG_ERR=""
  local t0=$SECONDS
  until k wait --for=condition=Ready "pod/$1" --timeout=5s >/dev/null 2>&1; do
    if CH_CFG_ERR=$(cfg_error "$RUN_LABEL=$RUN_ID"); then return 1; fi
    CH_CFG_ERR=""
    [ $((SECONDS - t0)) -lt "$ready" ] || return 1
  done
}
ch_pod_failed() { # <set> <detail when the pod was only slow>: a pod that could not read its Secret says so, whatever else is to say
  if [ -n "${CH_CFG_ERR:-}" ]; then fail_set "$1" restore "$CH_CFG_ERR"; else fail_set "$1" timeout "$2"; fi
}
ch_meta_at() { # <read url glob or file> -> the first metadata line (path and JSON) on stdout; returns ch_sql's status
  printf "SELECT _path AS path, line FROM s3('%s','@@AK@@','@@SK@@','JSONAsString','line String') ORDER BY path DESC LIMIT 1 FORMAT JSONEachRow;\n" "$1" | ch_sql "$rd" 2>"${TMPDIR:-/tmp}/ch-err"
}

# The backups to look in for a table definition: the newest one and, while it is an incremental, its base, on to the full backup. An
# incremental stores only the files that differ from its base, so an unchanged definition lies in a backup further down the chain. Ids
# are checked by pattern before they reach a path; a base that is not readable ends the list (the definition is then "not found").
# Sets CHAIN_IDS (space separated, newest first).
ch_chain_ids() { # <url> <set> <chain> <id> <the newest backup's metadata JSON>
  local url=$1 bset=$2 chain=$3 id=$4 m=$5 base out depth=0
  CHAIN_IDS=$id
  while [ "$(jq -r '.kind // empty' <<<"$m")" = incremental ] && [ "$depth" -lt 100 ]; do
    base=$(jq -r '.base // empty' <<<"$m")
    [[ "$base" =~ ^[A-Za-z0-9._-]+$ ]] || return 0
    case " $CHAIN_IDS " in *" $base "*) return 0 ;; esac
    out=$(ch_meta_at "$url/$bset/$chain/$base/metadata.json") && [ -n "$out" ] || return 0
    m=$(jq -c '.line | fromjson' <<<"$(head -n 1 <<<"$out")" 2>/dev/null) || return 0
    CHAIN_IDS="$CHAIN_IDS $base"; depth=$((depth + 1))
  done
}
# One table's definition, from the newest backup of CHAIN_IDS that holds it. Only "not found" (HTTP 404 / NoSuchKey) goes on to the next
# backup; any other error stays an error. Sets RAW; returns 0 found, 1 not found anywhere, 2 another error, 3 the limit was reached.
ch_read_definition() { # <url>/<set>/<chain> <db> <table>
  local base=$1 id s; RAW=""; DEF_WHY=""; DEF_FROM=""
  for id in $CHAIN_IDS; do
    RAW=$(printf "SELECT raw FROM s3('%s/%s/metadata/%s/%s.sql','@@AK@@','@@SK@@','RawBLOB','raw String') FORMAT TSVRaw;\n" "$base" "$id" "$2" "$3" | ch_sql "$rd" 2>"${TMPDIR:-/tmp}/ch-err"); s=$?
    [ "$s" != 124 ] || return 3
    [ "$s" != 0 ] || { DEF_FROM=$id; return 0; }
    grep -qE 'HTTP response code: 404|NoSuchKey|does not exist' "${TMPDIR:-/tmp}/ch-err" || { DEF_WHY=$(head -c 200 "${TMPDIR:-/tmp}/ch-err" | tr -d '\n'); return 2; }
  done
  return 1
}

# The ONE rule for "the newest complete backup of a set", used by the weekly restore and by the daily light check: ClickHouse lists
# <url>/<set>/*/*/metadata.json (list and read only). A backup without it is not in the answer, the .lock objects and their delete markers
# are not matched, and the greatest path is the newest chain's newest backup. Needs a running throwaway server ($CH_POD), $cfg, $rd, $set.
# Sets meta, chain, bid, mver, BACKUP_ID and RPO (the backup's age in seconds); on a failure it prints the result line and returns 1.
ch_newest_backup() {
  local out s line path_ e np=""
  # When the chart's network rule is on, a store it does not allow (a private address, another port) looks like a storage fault: say so.
  if [ "$(jq -r '.networkPolicy.enabled // false' "$CONFIG")" = true ]; then
    np=" (the throwaway pod may only reach DNS and TCP port(s) $(jq -r '.networkPolicy.storePorts | map(tostring) | join(",")' "$CONFIG") on $([ "$(jq -r '.networkPolicy.allowPrivate' "$CONFIG")" = true ] && echo 'any address' || echo 'non-private addresses') by the network policy; if the store is in the cluster, on a private network or on another port, set networkPolicy.allowPrivate / networkPolicy.storePorts, see the README)"
  fi
  out=$(ch_meta_at "$url/$bset/*/*/metadata.json"); s=$?
  if [ "$s" = 124 ]; then fail_set "$set" timeout "reading the backup's metadata.json took more than ${rd}s$np"; return 1; fi
  if [ "$s" != 0 ]; then fail_set "$set" download "the backup could not be listed or read: $(head -c 300 "${TMPDIR:-/tmp}/ch-err" | tr -d '\n')$np"; return 1; fi
  line=$(head -n 1 <<<"$out")
  if [ -z "$line" ]; then fail_set "$set" download "no complete backup (no metadata.json) under $bset"; return 1; fi
  path_=$(jq -r '.path' <<<"$line"); meta=$(jq -c '.line | fromjson' <<<"$line" 2>/dev/null) || meta=""
  [ -n "$meta" ] || { fail_set "$set" verify_failed "metadata.json is not JSON"; return 1; }
  chain=$(jq -r '.chain // empty' <<<"$meta"); bid=$(jq -r '.id // empty' <<<"$meta"); mver=$(jq -r '.clickhouse_version // empty' <<<"$meta")
  [[ "$chain" =~ ^[A-Za-z0-9._-]+$ && "$bid" =~ ^[A-Za-z0-9._-]+$ ]] || { fail_set "$set" verify_failed "metadata.json has no usable chain and id"; return 1; }
  BACKUP_ID=$bid
  case "$path_" in */"$chain/$bid/metadata.json") ;; *) fail_set "$set" chain_mismatch "metadata.json says $chain/$bid but it was read from $path_"; return 1 ;; esac
  e=$(jq -r '(.end_time // empty) | fromdateiso8601? // empty' <<<"$meta")
  [[ "$e" =~ ^[0-9]+$ ]] || { fail_set "$set" verify_failed "metadata.json has no readable end_time"; return 1; }
  RPO=$(( $(now) - e )); [ "$RPO" -ge 0 ] || RPO=0
  return 0
}

# ch_seal_chain <set> <cfg>: the seal chain of the RESTORED audit tables, checked with krateo-audit-worm's own verify.sh. Its scripts
# (verify.sh, lib.sh, verify-chain.sql) are read at run time from the ConfigMap that chart made (`ksc`: get of that one ConfigMap), written into the
# throwaway pod, run there against the restored server, and the one JSON line verify.sh prints goes to a FILE in the pod, never to this
# script's output: the platform's log collectors would read it as a live "audit trail unprotected" incident. Only PASS or FAIL is printed.
# PASS needs all of: problem_seal_count = 0, problem_seals empty, checked_seals > 0 and equal to the rows of the seal table, status one of
# ok, unprotected (normal on restored data: the copying view is not part of a backup), stale, unsealed. "tampered" and anything else fail.
# Sets SEALS. 0 = verified; 1 = failed (fail_set already printed): chain_broken, or verify_failed when the check could not be made.
ch_seal_chain() {
  local set=$1 cfg=$2 seal worm db cm f files body line st pc ps cs rows
  seal=$(jq -r '.sealChain.sealTable // empty' <<<"$cfg"); worm=$(jq -r '.sealChain.wormTable // empty' <<<"$cfg")
  SEAL_NS=$(jq -r '.sealChain.scripts.namespace // empty' <<<"$cfg"); SEAL_CM=$(jq -r '.sealChain.scripts.configMap // empty' <<<"$cfg")
  [[ "$seal" =~ ^[A-Za-z_][A-Za-z0-9_]*\.[A-Za-z_][A-Za-z0-9_]*$ && "$worm" =~ ^[A-Za-z_][A-Za-z0-9_]*\.[A-Za-z_][A-Za-z0-9_]*$ ]] \
    || { fail_set "$set" verify_failed "sealChain names no usable seal and WORM table"; return 1; }
  [[ "$SEAL_NS" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ && "$SEAL_CM" =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ ]] \
    || { fail_set "$set" verify_failed "sealChain.scripts names no usable ConfigMap"; return 1; }
  db=${seal%%.*}
  cm=$(ksc 2>"${TMPDIR:-/tmp}/ch-err") || { fail_set "$set" verify_failed "the scripts ConfigMap $SEAL_NS/$SEAL_CM could not be read: $(head -c 300 "${TMPDIR:-/tmp}/ch-err" | tr -d '\n')"; return 1; }
  # EVERY file of the ConfigMap goes into /scripts (a later version of that chart splits its check over more files), and the three the
  # current version needs must be among them.
  files=$(jq -r '.data // {} | keys[]' <<<"$cm")
  for f in verify.sh lib.sh verify-chain.sql; do
    grep -qx -- "$f" <<<"$files" || { fail_set "$set" verify_failed "the scripts ConfigMap has no $f"; return 1; }
  done
  while IFS= read -r f; do
    [[ "$f" =~ ^[A-Za-z0-9._-]+$ ]] || { fail_set "$set" verify_failed "the scripts ConfigMap has a file with an unusable name"; return 1; }
    body=$(jq -r --arg f "$f" '.data[$f]' <<<"$cm")
    printf '%s\n' "$body" | k exec -i "$CH_POD" -c clickhouse -- sh -c 'cat > "/scripts/$1"' _ "$f" 2>"${TMPDIR:-/tmp}/ch-err" \
      || { fail_set "$set" verify_failed "could not place $f in the pod: $(head -c 300 "${TMPDIR:-/tmp}/ch-err" | tr -d '\n')"; return 1; }
  done <<<"$files"
  # The JSON line and the script's own diagnostics stay in files of the pod; this call prints nothing.
  k exec -i "$CH_POD" -c clickhouse -- env -u S3_AK -u S3_SK CH_HOST=127.0.0.1 CH_PORT=9000 CH_USER=default CH_PASSWORD= AUDIT_VERIFY_RESTORED=true "CH_DB=$db" \
    timeout -k 5 300 sh -c 'sh /scripts/verify.sh >/tmp/verify.out 2>/tmp/verify.err; echo $? >/tmp/verify.rc' >/dev/null 2>"${TMPDIR:-/tmp}/ch-err" \
    || { fail_set "$set" verify_failed "the verification script did not run to its end: $(head -c 300 "${TMPDIR:-/tmp}/ch-err" | tr -d '\n')"; return 1; }
  line=$(k exec "$CH_POD" -c clickhouse -- cat /tmp/verify.out 2>/dev/null | tail -n 1)
  # Read as data only: one jq, closed values out. The line itself is never echoed.
  # one value per line (a tab-separated read would swallow the empty problem list)
  { IFS= read -r st; IFS= read -r pc; IFS= read -r ps; IFS= read -r cs; } < <(jq -r '(.attributes["krateo.audit.status"] // ""), (.attributes["krateo.audit.problem_seal_count"] // ""), (.attributes["krateo.audit.problem_seals"] // "" | gsub("\n"; " ")), (.attributes["krateo.audit.checked_seals"] // "")' <<<"$line" 2>/dev/null)
  if ! [[ "$pc" =~ ^[0-9]+$ && "$cs" =~ ^[0-9]+$ && "$st" =~ ^[a-z]+$ ]]; then
    fail_set "$set" verify_failed "the verification script gave no readable result (status '${st:-none}'; its stderr: $(k exec "$CH_POD" -c clickhouse -- head -c 300 /tmp/verify.err 2>/dev/null | tr -d '\n'))"; return 1
  fi
  rows=$(printf 'SELECT count() FROM %s;\n' "$seal" | ch_sql 60 2>/dev/null) || rows=""
  [[ "$rows" =~ ^[0-9]+$ ]] || { fail_set "$set" verify_failed "the seals of $seal could not be counted"; return 1; }
  if [ "$rows" = 0 ] || [ "$cs" = 0 ]; then fail_set "$set" verify_failed "the restored $seal holds no seal: there is no chain to verify"; return 1; fi
  SEALS=$cs
  log "restore-check: $set chain verdict pending: status=$st checked_seals=$cs seal_rows=$rows problem_seals=$pc"
  if [ "$cs" != "$rows" ]; then fail_set "$set" chain_broken "verify checked $cs seals but the restored table holds $rows"; return 1; fi
  if [ "$pc" != 0 ] || [ -n "$ps" ]; then fail_set "$set" chain_broken "the verifier lists (problem seals: $pc): $(head -c 300 <<<"$ps")"; return 1; fi
  case "$st" in
    ok|unprotected|stale|unsealed) ;;
    *) fail_set "$set" chain_broken "the audit verifier says: $st"; return 1 ;;
  esac
  log "restore-check: $set seal chain PASS ($cs seals)"
  return 0
}

run_set_clickhouse() { # <set>
  local set=$1 name suffix url bset t0 out meta path_ line mver bver chain bid table rows eng e n s ready rd rs target col
  local img rimg rver def raw tdb tbl worst=exact f final o bend z
  RTO=""; RPO=""; NEWEST=""; OLDEST=""; BACKUP_ID=""; CMP=""; MIXED=""; SEALS=""; NOTIME=""
  cfg=$(jq -c --arg s "$set" '.sets[$s]' "$CONFIG")
  url=$(jq -r .url <<<"$cfg"); bset=$(jq -r .backupSet <<<"$cfg")
  ready=$(jq -r .readyTimeoutSeconds <<<"$cfg"); rd=$(jq -r .readTimeoutSeconds <<<"$cfg"); rs=$(jq -r .restoreTimeoutSeconds <<<"$cfg")
  suffix=${RUN_ID##*-}; name="rc-$set-$suffix"; CURRENT_NAME=$name; CH_POD=$name
  t0=$(now)

  # 1. A reader: the newest version the set lists, only to list and read metadata.json (which version the BACKUP needs is in it).
  rver=$(jq -r '.images | keys[]' <<<"$cfg" | sort -V | tail -1)
  rimg=$(ch_image "$rver")
  [ -n "$rimg" ] || { fail_set "$set" restore "no ClickHouse image is listed for the set"; return 1; }
  if ! ch_start_pod "$name" "$rimg"; then
    ch_pod_failed "$set" "the throwaway ClickHouse was not Ready after ${ready}s"
    k get pod "$name" --no-headers 2>/dev/null | sed 's/^/restore-check-info pod /' || true
    return 1
  fi

  # 2. The newest COMPLETE backup (ch_newest_backup, the one rule of the weekly restore and the daily light check).
  ch_newest_backup || return 1

  # 3. The version to start is the one the backup names, from the set's list, never another: an incremental restores through its base, so
  #    the base's version counts too, and when they differ the newer one is started and the run says so (untested territory).
  [[ "$mver" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { fail_set "$set" verify_failed "metadata.json has no usable clickhouse_version"; return 1; }
  rver=$mver
  if [ "$(jq -r '.kind // empty' <<<"$meta")" = incremental ]; then
    local base; base=$(jq -r '.base // empty' <<<"$meta")
    if [[ "$base" =~ ^[A-Za-z0-9._-]+$ ]] && out=$(ch_meta_at "$url/$bset/$chain/$base/metadata.json") && [ -n "$out" ]; then
      bver=$(jq -r '.line | fromjson | .clickhouse_version // empty' <<<"$(head -n 1 <<<"$out")" 2>/dev/null)
      if [[ "$bver" =~ ^[0-9]+(\.[0-9]+)*$ ]] && [ "$bver" != "$mver" ]; then
        MIXED=1; log "restore-check: $set mixed versions: base $bver, increment $mver (untested)"
        ! ch_version_gt "$bver" "$mver" || rver=$bver
      fi
    fi
  fi
  img=$(ch_image "$rver")
  if [ -z "$img" ]; then fail_set "$set" version_unlisted "backup made by ClickHouse $rver, no image listed for it"; return 1; fi
  if [ "$img" != "$rimg" ]; then   # another version than the reader: replace the pod
    k delete pod "$name" --wait=true --timeout=120s --ignore-not-found >/dev/null 2>&1 || true
    name="$name-r"; CURRENT_NAME=$name
    if ! ch_start_pod "$name" "$img"; then ch_pod_failed "$set" "the throwaway ClickHouse $rver was not Ready after ${ready}s"; return 1; fi
  fi

  # 4. Per table: create it from the backup's definition, stop its merges and row-TTL clean-up, then restore into it, so nothing changes
  #    between the restore and the counts. One
  #    RESTORE per table (tables, never views; an incremental restores its whole state in one RESTORE), in a database named as in the source.
  #    The definition comes from the bucket, so it runs alone (ch_one: one statement, no key); only our own statements carry the key.
  local tables=() burl="$url/$bset/$chain/$bid" edited
  ch_chain_ids "$url" "$bset" "$chain" "$bid" "$meta"

  while IFS= read -r table; do
    jq -e --arg t "$table" '.tables[$t]' <<<"$meta" >/dev/null 2>&1 || { fail_set "$set" verify_failed "table $table is not in the backup's metadata.json"; return 1; }
    tables+=("$table"); tdb=${table%%.*}; tbl=${table#*.}
    eng=$(jq -r --arg t "$table" '.tables[$t].engine // empty' <<<"$meta")
    edited=0
    ch_read_definition "$url/$bset/$chain" "$tdb" "$tbl"; s=$?
    case "$s" in
      0) ;;
      1) fail_set "$set" restore "the definition of $table was not found in the backups looked at: $CHAIN_IDS"; return 1 ;;
      3) fail_set "$set" timeout "reading the definition of $table took more than ${rd}s"; return 1 ;;
      *) fail_set "$set" restore "the definition of $table could not be read from the backup: $DEF_WHY"; return 1 ;;
    esac
    raw=$RAW
    log "restore-check: $set definition of $table read from backup $DEF_FROM"
    case "$raw" in *"@@"*) fail_set "$set" definition_unrecognised "the definition of $table holds a key placeholder"; return 1 ;; esac
    case "$raw" in "ATTACH TABLE"*|"CREATE TABLE"*) ;; *) fail_set "$set" restore "the definition of $table could not be read from the backup: $(head -c 200 "${TMPDIR:-/tmp}/ch-err" | tr -d '\n')"; return 1 ;; esac
    # A Replicated engine is edited by text, so the edit must be exactly the one expected: one Replicated engine in the definition and none
    # left after it. Anything else (an engine this does not know, two matches, another quoting) is its own failure, and the unedited
    # statement is never run. Any other table is created as it is and must hold no Replicated engine.
    nrep=$(grep -oE 'Replicated[A-Za-z]*MergeTree' <<<"$raw" | wc -l | tr -d ' ')
    if [[ "$eng" == Replicated* ]]; then
      [ "$nrep" = 1 ] || { fail_set "$set" definition_unrecognised "the definition of $table does not hold exactly one Replicated MergeTree-family engine"; return 1; }
      edited=1
    elif [ "$nrep" != 0 ]; then
      fail_set "$set" definition_unrecognised "the definition of $table holds a Replicated engine the metadata does not name"; return 1
    fi
    def=$(ch_plain_definition "$table" <<<"$raw")
    case "$def" in "CREATE TABLE $table"*) ;; *) fail_set "$set" definition_unrecognised "the definition of $table does not start as a table definition"; return 1 ;; esac
    if grep -q 'Replicated' <<<"$def"; then fail_set "$set" definition_unrecognised "the engine of $table was not edited as expected (still Replicated)"; return 1; fi
    printf 'CREATE DATABASE IF NOT EXISTS %s;\n' "$tdb" | ch_sql 60 >/dev/null 2>"${TMPDIR:-/tmp}/ch-err" || { fail_set "$set" restore "the database $tdb could not be created: $(head -c 300 "${TMPDIR:-/tmp}/ch-err" | tr -d '\n')"; return 1; }
    printf '%s' "$def" | ch_one 60 >/dev/null 2>"${TMPDIR:-/tmp}/ch-err" || { fail_set "$set" restore "the table $table could not be created: $(head -c 300 "${TMPDIR:-/tmp}/ch-err" | tr -d '\n')"; return 1; }
    ch_restore_stmt "$table" "$burl/" "$edited" | ch_sql "$rs" >/dev/null 2>"${TMPDIR:-/tmp}/ch-err"; s=$?
    if [ "$s" = 124 ]; then fail_set "$set" timeout "the restore of $table took more than ${rs}s"; return 1; fi
    if [ "$s" != 0 ]; then fail_set "$set" restore "RESTORE failed: $(head -c 300 "${TMPDIR:-/tmp}/ch-err" | tr -d '\n')"; return 1; fi
  done < <(jq -r '.tables[]' <<<"$cfg")
  RTO=$(( $(now) - t0 ))

  # 4b. A successful RESTORE does not prove intact data: one flipped byte in a stored part restores without an error and only reading it
  #     fails (CHECKSUM_DOESNT_MATCH). CHECK TABLE reads every part of the restored table and checks it against its checksums. Result 1 = intact.
  #     A failure names the TABLE only; neither the data nor the server's text (it can hold part names and values) goes to the log.
  #     The time is bounded: ONE budget (restoreTimeoutSeconds) for all tables together, because a damaged table can take minutes to fail
  #     (an intact one is read in a fraction of a second). Running out of it is `check_timeout`, not data_corrupt and not an endless run;
  #     the pod's own deadline holds this budget on top of the restore's. The statement is read as ONE value: 1 only when every part of the
  #     table passes (several parts, one damaged: 0), and a server that raises the checksum error instead is treated the same way.
  CHECK_SECONDS=0
  for table in "${tables[@]}"; do
    left=$(( rs - CHECK_SECONDS )); [ "$left" -ge 1 ] || { fail_set "$set" check_timeout "CHECK TABLE of the restored tables took more than ${rs}s together (at $table)"; return 1; }
    c0=$(now)
    n=$(printf 'CHECK TABLE %s SETTINGS check_query_single_value_result = 1;\n' "$table" | ch_sql "$left" 2>/dev/null); s=$?
    CHECK_SECONDS=$(( CHECK_SECONDS + $(now) - c0 ))
    if [ "$s" = 124 ]; then fail_set "$set" check_timeout "CHECK TABLE of $table did not end within the ${rs}s budget for all tables"; return 1; fi
    if [ "$s" != 0 ] || [ "$n" != 1 ]; then fail_set "$set" data_corrupt "the restored table $table does not pass CHECK TABLE: the backup holds damaged data"; return 1; fi
  done
  log "restore-check: $set check_table tables=${#tables[@]} seconds=$CHECK_SECONDS"

  # 5. The counts against metadata.json (ch_compare). Merges are still stopped.
  line=""
  for table in "${tables[@]}"; do
    n=$(printf 'SELECT count() FROM %s;\n' "$table" | ch_sql 60 2>/dev/null) || n=""
    [[ "$n" =~ ^[0-9]+$ ]] || { fail_set "$set" verify_failed "count of $table is unreadable"; return 1; }
    e=$(jq -c --arg t "$table" '.tables[$t]' <<<"$meta")
    final=""
    if [ "$(jq -r '.merges_rows // false' <<<"$e")" = true ] && [ -n "$(jq -r '.rows_final_after // empty' <<<"$e")" ]; then
      f=$(printf 'SELECT count() FROM %s FINAL;\n' "$table" | ch_sql 300 2>/dev/null) || f=""
      final=$f
    fi
    ch_compare "$n" "$final" "$e"; s=$?
    if [ "$s" = 2 ]; then fail_set "$set" verify_failed "$table: $CMP_WHY"; return 1; fi
    if [ "$s" != 0 ]; then fail_set "$set" count_mismatch "$table: $CMP_WHY (restored plain=$n final=${final:-none}, backup=$e)"; return 1; fi
    case "$CMP_KIND" in not_compared) worst=not_compared; log "restore-check: $set $table: $CMP_WHY" ;; range) [ "$worst" = not_compared ] || worst=range ;; esac
    line="$line $table=$n"
  done
  CMP=$worst
  log "restore-check: $set counts$line comparison=$CMP"

  # 5b. The seal chain of the restored tables, when the set has one (sealChain).
  if [ "$(jq -r '.sealChain.enabled // false' <<<"$cfg")" = true ]; then ch_seal_chain "$set" "$cfg" || return 1; fi

  # 6. The one meaningful query: the oldest and the newest record of the set (a time column of one table). Rows without a time (ClickHouse
  #    fills a missing DateTime with 1970-01-01) are left out of the minimum and counted (rows_without_time in the result line); the run is red
  #    only when ALL rows are like that. The newest must not be the epoch, the oldest must not be later than it, and the newest must not be
  #    later than the backup's own end time (five minutes of slack); rows beyond it are counted and the distance of the newest is named.
  table=$(jq -r .newest.table <<<"$cfg"); col=$(jq -r .newest.column <<<"$cfg")
  n=$(printf 'SELECT toUnixTimestamp(max(%s)) FROM %s;\n' "$col" "$table" | ch_sql 60 2>/dev/null) || n=""
  if ! [[ "$n" =~ ^[0-9]+$ ]]; then fail_set "$set" verify_failed "the newest value of $table.$col is unreadable"; return 1; fi
  if [ "$n" -le 0 ]; then fail_set "$set" verify_failed "every row of $table has no time in $col (the epoch), or the table is empty: there is no newest record"; return 1; fi
  z=$(printf 'SELECT countIf(toUnixTimestamp(%s) = 0) FROM %s;\n' "$col" "$table" | ch_sql 60 2>/dev/null) || z=""
  [[ "$z" =~ ^[0-9]+$ ]] || { fail_set "$set" verify_failed "the rows of $table without a time in $col could not be counted"; return 1; }
  o=$(printf 'SELECT toUnixTimestamp(minIf(%s, toUnixTimestamp(%s) > 0)) FROM %s;\n' "$col" "$col" "$table" | ch_sql 60 2>/dev/null) || o=""
  if ! [[ "$o" =~ ^[0-9]+$ ]] || [ "$o" -le 0 ] || [ "$o" -gt "$n" ]; then fail_set "$set" verify_failed "the oldest value of $table.$col ($o) is unreadable, the epoch or later than the newest ($n)"; return 1; fi
  bend=$(jq -r '(.end_time // empty) | fromdateiso8601? // empty' <<<"$meta")
  if [[ "$bend" =~ ^[0-9]+$ ]] && [ "$n" -gt $(( bend + 300 )) ]; then
    f=$(printf 'SELECT countIf(toUnixTimestamp(%s) > %s) FROM %s;\n' "$col" "$(( bend + 300 ))" "$table" | ch_sql 60 2>/dev/null) || f="?"
    fail_set "$set" verify_failed "$f rows of $table are later than the end of the backup that holds them; the newest value of $col is $(( n - bend )) s after that end"; return 1
  fi
  [ "$z" = 0 ] || { NOTIME=$z; log "restore-check: $set $z rows of $table have no time in $col (left out of the oldest value)"; }
  NEWEST=$(jq -rn --argjson e "$n" '$e | todate'); OLDEST=$(jq -rn --argjson e "$o" '$e | todate')
  log "restore-check: $set oldest=$OLDEST newest=$NEWEST backup_id=$BACKUP_ID"

  target=$(jq -r --arg s "$set" '.rpoTargetSeconds[$s]' "$CONFIG")
  if [ "$RPO" -gt "$target" ]; then fail_set "$set" rpo_exceeded "the newest complete backup is $RPO s old, the limit is $target s"; return 3; fi
  emit "$set" ok none
  return 0
}

# The daily light check: no restore, no version list, no counts. It only finds the newest complete backup of the set (the same rule as the
# weekly restore), reads its metadata.json and checks its age against the set's limit. Reason: a holder of the backup writer's key could
# hide every backup while the backup job still reports success, and a week is too long to notice. Any ClickHouse image listed will do
# (the newest listed one), because only the s3 function is used.
probe_set_clickhouse() { # <set>
  local set=$1 name suffix url bset out meta chain bid mver rd ready rimg target rver
  RTO=""; RPO=""; NEWEST=""; BACKUP_ID=""; CMP=""; MIXED=""; EVENT=krateo.backup.backup_probe
  cfg=$(jq -c --arg s "$set" '.sets[$s]' "$CONFIG")
  url=$(jq -r .url <<<"$cfg"); bset=$(jq -r .backupSet <<<"$cfg")
  ready=$(jq -r .readyTimeoutSeconds <<<"$cfg"); rd=$(jq -r .readTimeoutSeconds <<<"$cfg")
  suffix=${RUN_ID##*-}; name="rc-$set-$suffix"; CURRENT_NAME=$name; CH_POD=$name
  rver=$(jq -r '.images | keys[]' <<<"$cfg" | sort -V | tail -1); rimg=$(ch_image "$rver")
  [ -n "$rimg" ] || { fail_set "$set" restore "no ClickHouse image is listed for the set"; return 1; }
  if ! ch_start_pod "$name" "$rimg"; then ch_pod_failed "$set" "the throwaway ClickHouse was not Ready after ${ready}s"; return 1; fi
  ch_newest_backup || return 1
  target=$(jq -r --arg s "$set" '.rpoTargetSeconds[$s]' "$CONFIG")
  if [ "$RPO" -gt "$target" ]; then fail_set "$set" rpo_exceeded "the newest complete backup is $RPO s old, the limit is $target s"; return 3; fi
  emit "$set" ok none
  return 0
}
run_set_audit() { run_set_clickhouse audit; }
run_set_billing() { run_set_clickhouse billing; }

# ---------------------------------------------------------------------------------------------------------------------------

has_ch() { jq -e '[.sets[]? | select(.kind == "clickhouse")] | length > 0' "$CONFIG" >/dev/null 2>&1; }

make_run_id() { printf '%s-%s' "$(date -u +%Y%m%dt%H%M%Sz)" "$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"; }

on_exit() { [ -z "$CURRENT_NAME" ] || cleanup_run "${CURRENT_SET:-unknown}" || true; }
trap on_exit EXIT
trap 'exit 143' TERM INT

young_runs() { # the number of scratch Clusters that carry a run label and are younger than the TTL (a run in progress)
  local ttl; ttl=$(jq -r .ttlSeconds "$CONFIG")
  { k get clusters.postgresql.cnpg.io -l "$RUN_LABEL" -o json 2>/dev/null
    has_ch && k get pods -l "$RUN_LABEL" -o json 2>/dev/null; true; } \
    | jq -s --argjson ttl "$ttl" '[.[].items[]? | select((now - (.metadata.creationTimestamp | fromdateiso8601)) <= $ttl)] | length'
}

mode_run() {
  local rc=0 set r busy
  busy=$(young_runs)
  if [ "${busy:-0}" != 0 ]; then log "restore-check-skipped reason=other_run_in_progress"; return 0; fi
  for set in ${SETS:?SETS is required}; do
    RUN_ID=$(make_run_id); CURRENT_SET=$set
    if ! declare -F "run_set_$set" >/dev/null; then fail_set "$set" restore "unknown set"; rc=1; continue; fi
    "run_set_$set"; r=$?
    [ "$r" = 0 ] || rc=1
    cleanup_run "$set" || rc=1
  done
  return "$rc"
}

mode_probe() {
  local rc=0 set r busy
  busy=$(young_runs)
  if [ "${busy:-0}" != 0 ]; then log "restore-check-skipped reason=other_run_in_progress"; return 0; fi
  for set in ${SETS:?SETS is required}; do
    RUN_ID=$(make_run_id); CURRENT_SET=$set
    if ! declare -F "probe_set_clickhouse" >/dev/null || [ "$(jq -r --arg s "$set" '.sets[$s].kind // empty' "$CONFIG")" != clickhouse ]; then continue; fi
    probe_set_clickhouse "$set"; r=$?
    [ "$r" = 0 ] || rc=1
    cleanup_run "$set" || rc=1
  done
  return "$rc"
}

mode_sweep() {
  local ttl kind n found=0
  ttl=$(jq -r .ttlSeconds "$CONFIG")
  ! has_ch || KINDS="$KINDS pods"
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
  probe) mode_probe ;;
  *) echo "usage: restore-check.sh run|probe|sweep" >&2; exit 2 ;;
esac
