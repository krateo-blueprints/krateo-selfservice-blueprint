#!/usr/bin/env bash
# The orchestrator script's ClickHouse sets (audit, billing), as rendered into the chart's ConfigMap, against a fake kubectl that answers
# the statements the script sends into the throwaway pod. No cluster. Each failing scenario has its passing twin:
#   ok line; plain and FINAL counts (exact, range, not compared); a stale backup; a version the set does not list; a second listed version
#   (the pod is replaced); a base made by another version (mixed versions); a Replicated table (its definition read from the backup, the two
#   STOP statements first, create_table = 'must-exist'); no complete backup; each limit; and in every case the pod is deleted and every
#   call stays in the scratch namespace.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; echo "     want: $3"; echo "     got:  $2"; fail=1; fi; }
contains() { if grep -qF -- "$3" <<<"$2"; then echo "ok   $1"; else echo "FAIL $1 (no '$3' in: $(head -c 300 <<<"$2"))"; fail=1; fi; }
lacks() { if grep -qF -- "$3" <<<"$2"; then echo "FAIL $1 ('$3' present)"; fail=1; else echo "ok   $1"; fi; }

D1=sha256:1111111111111111111111111111111111111111111111111111111111111111
D2=sha256:2222222222222222222222222222222222222222222222222222222222222222
cp -R "$repo/restore-check" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
render() { # <dir> [helm args]: the ConfigMap's files into <dir>
  helm template rc "$work/chart" --namespace restore-check-system -f "$work/chart/ci/render-values.yaml" -f "$work/chart/ci/render-values-clickhouse.yaml" "${@:2}" > "$work/rendered.yaml"
  mkdir -p "$1"
  for key in restore-check.sh config.json audit-pod.json billing-pod.json ; do
    yq "select(.kind == \"ConfigMap\" and .metadata.name == \"restore-check\") | .data[\"$key\"]" "$work/rendered.yaml" > "$1/$key"
  done
}
render "$work/cfg"
render "$work/cfg2" --set-json "sets.audit.clickhouse.images={\"26.1.2.3\":\"$D1\",\"25.8.1.1\":\"$D2\"}" --set-json "sets.billing.clickhouse.images={\"26.1.2.3\":\"$D1\",\"25.8.1.1\":\"$D2\"}"
bash -n "$work/cfg/restore-check.sh" && echo "ok   the script parses" || { echo "FAIL the script does not parse"; fail=1; }

mkdir -p "$work/bin"
cat > "$work/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/calls"
if [ "$*" = "-n krateo-system get configmap krateo-audit-worm-scripts -o json" ]; then
  [ -z "${NO_SCRIPTS:-}" ] || { echo "Error from server (Forbidden)" >&2; exit 1; }
  jq -n '{data: {"verify.sh": "echo verify", "lib.sh": "echo lib", "verify-chain.sql": "select 1", "extra.sh": "echo extra"}} | if env.NO_VERIFY_SQL == "1" then del(.data["verify-chain.sql"]) else . end'
  exit 0
fi
[ "$1" = "-n" ] || echo "no -n: $*" >> "$FAKE/violations"
[ "$2" = restore-check-scratch ] || echo "namespace $2: $*" >> "$FAKE/violations"
shift 2
cmd=$1; shift
case "$cmd" in
  apply) cat > "$FAKE/applied.json"; cat "$FAKE/applied.json" >> "$FAKE/applied-all.json"; echo >> "$FAKE/applied-all.json"; rm -f "$FAKE/pod-gone" ;;
  delete) : > "$FAKE/pod-gone" ;;
  wait) [ -z "${NEVER_READY:-}" ] || exit 1 ;;
  get) case "$*" in
         "pods -l"*"-o name"*) [ -f "$FAKE/pod-gone" ] || echo pod/rc-x ;;
         *"-o json"*) echo '{"items":[]}' ;;
       esac ;;
  exec)
    execargs=("$@")
    case "$*" in
      *'cat > "/scripts/$1"'*) cat >/dev/null; printf '%s\n' "${execargs[$((${#execargs[@]}-1))]}" >> "$FAKE/placed"; exit 0 ;;
      *"/scripts/verify.sh"*) echo "ran: $*" >> "$FAKE/verify-ran"; [ -z "${VERIFY_HANG:-}" ] || exit 124; exit 0 ;;
      *"cat /tmp/verify.out"*) if [ -n "${VERIFY_LINE:-}" ]; then printf '%s\n' "$VERIFY_LINE"; else echo '{"attributes":{"krateo.audit.status":"unprotected","krateo.audit.checked_seals":"100","krateo.audit.problem_seals":"","krateo.audit.problem_seal_count":"0"}}'; fi; exit 0 ;;
      *"/tmp/verify.err"*) echo "verify.sh: boom" ; exit 0 ;;
    esac
    sql=$(cat)
    echo "$sql" >> "$FAKE/sql"
    # which way the pod is called: with the key replacement and --multiquery (ours only), or as one plain statement (text from the bucket)
    case "$*" in *--multiquery*) m=multi ;; *) m=one ;; esac
    printf '%s\t%s\n' "$m" "$(head -n1 <<<"$sql")" >> "$FAKE/modes"
    # a pod whose client prints the whole failed query: run the REAL script of the call, with a stub client and the key in its environment
    if { [ -n "${LEAKY_RESTORE:-}" ] && [[ "$sql" == *"RESTORE TABLE"* ]]; } || { [ -n "${LEAKY_READ:-}" ] && [[ "$sql" == *"/metadata.json"* ]]; }; then
      for i in "${!execargs[@]}"; do [ "${execargs[$i]}" = "--" ] && break; done
      script=${execargs[$((i+3))]}; secs=${execargs[$((i+5))]}
      printf '%s' "$sql" | env PATH="$FAKE/stub:$PATH" S3_AK=AKEYAKEY1 S3_SK=SKEYSKEY2 bash -c "$script" _ "$secs"
      exit $?
    fi
    case "$sql" in
      *"/c1/c1/metadata.json"*) printf '%s\n' "$BASE_LINE" ;;
      *"/metadata.json"*)
        [ -z "${READ_HANG:-}" ] || exit 124
        [ -z "${NO_BACKUP:-}" ] || exit 0
        printf '%s\n' "$META_LINE" ;;
      *"CHECK TABLE"*)
        [ -z "${CHECK_HANG:-}" ] || exit 124
        [ -z "${CHECK_ERR:-}" ] || { echo "Code: 40. DB::Exception: Checksum doesn't match: SECRETPARTDETAIL (CHECKSUM_DOESNT_MATCH)" >&2; exit 1; }
        echo "${CHECK_RESULT:-1}" ;;
      *"/metadata/"*".sql"*)
        if [ -n "${DEF_MISSING_IN:-}" ] && [[ "$sql" == *"$DEF_MISSING_IN"* ]]; then echo "Code: 499. DB::Exception: Failed to get object info: No response body.. HTTP response code: 404" >&2; exit 1; fi
        [ -z "${DEF_ERR:-}" ] || { echo "Code: 243. DB::Exception: Access denied" >&2; exit 1; }
        printf '%s\n' "$DEF" ;;
      *"SYSTEM STOP MERGES"*) [ -z "${RESTORE_HANG:-}" ] || exit 124 ;;
      *"FINAL"*) echo "${FINAL_COUNT:-100}" ;;
      *"minIf("*) echo "${OLDEST_EPOCH:-1797555600}" ;;
      *"countIf(toUnixTimestamp(event_time) = 0)"*) echo "${ZERO_ROWS:-0}" ;;
      *"countIf(toUnixTimestamp(event_time) > "*) echo "${FUTURE_ROWS:-1}" ;;
      *"min(event_time)"*) echo "${OLDEST_EPOCH:-1797555600}" ;;
      *"toUnixTimestamp"*) echo "${NEWEST_EPOCH:-1797559200}" ;;
      *"SELECT count()"*) echo "${COUNT:-100}" ;;
    esac ;;
esac
exit 0
FAKE
chmod +x "$work/bin/kubectl"
mkdir -p "$work/stub"
cat > "$work/stub/timeout" <<'STUB'
#!/usr/bin/env bash
shift 3; exec "$@"
STUB
cat > "$work/stub/clickhouse-client" <<'STUB'
#!/usr/bin/env bash
q=$(cat); echo "Code: 499. DB::Exception: Access denied. (S3_ERROR) (query: $q)" >&2; exit 1
STUB
chmod +x "$work/stub/timeout" "$work/stub/clickhouse-client"
cat > "$work/bin/date" <<'FAKEDATE'
#!/usr/bin/env bash
if [ -n "${FAKE_NOW:-}" ] && [ "$*" = "-u +%s" ]; then echo "$FAKE_NOW"; else exec /bin/date "$@"; fi
FAKEDATE
chmod +x "$work/bin/date"
# The default backup ended 2026-12-18T02:00:30Z = 1797559230; the fake clock is 1 hour later. audit's limit is 7200 s.
NOW=1797562830
ENTRY_PLAIN='{"engine":"MergeTree","row_ttl":false,"merges_rows":false,"rows_before":100,"rows_after":100,"exact":true,"rows_final_before":null,"rows_final_after":null,"final_exact":null,"note":null}'
ENTRY_REPL='{"engine":"ReplacingMergeTree","row_ttl":false,"merges_rows":true,"rows_before":100,"rows_after":100,"exact":false,"rows_final_before":80,"rows_final_after":80,"final_exact":true,"note":null}'
meta() { # <version> <table entry JSON> [table] [kind] [base]
  jq -nc --arg v "$1" --argjson e "$2" --arg t "${3:-exampledb.events}" --arg k "${4:-full}" --arg b "${5:-c1}" \
    '{path: "bkt/pre/audit/c1/b2/metadata.json", line: ({set:"audit",chain:"c1",id:"b2",kind:$k,base:$b,end_time:"2026-12-18T02:00:30Z",clickhouse_version:$v,tables:{($t):$e}} | tojson)}'
}
DEF_REPL="ATTACH TABLE _ UUID 'abc'
(
    \`ts\` DateTime,
    \`k\` UInt32
)
ENGINE = ReplicatedMergeTree('/clickhouse/tables/{uuid}/{shard}', '{replica}')
ORDER BY ts"
DEF_PLAIN="ATTACH TABLE _ UUID 'abc'
(
    \`ts\` DateTime,
    \`k\` UInt32
)
ENGINE = MergeTree
ORDER BY ts"
# the line numbers, in the statements sent, of: create, stop merges, stop ttl merges, restore for one table; "yes" when they are in that order
order_ok() { # <db.table>
  awk -v t="$1" 'index($0,"CREATE TABLE " t)==1{c=NR} index($0,"SYSTEM STOP MERGES " t ";")==1{m=NR} index($0,"SYSTEM STOP TTL MERGES " t ";")==1{l=NR} index($0,"RESTORE TABLE " t " ")==1{r=NR} END{print (c&&m&&l&&r&&c<m&&m<l&&l<r)?"yes":"no"}' "$work/sql"
}
run() { # <set> [env...]
  local set=$1; shift
  : > "$work/calls"; : > "$work/sql"; : > "$work/modes"; : > "$work/applied-all.json"; rm -f "$work"/violations "$work"/applied.json "$work/pod-gone"
  env PATH="$work/bin:$PATH" FAKE="$work" FAKE_NOW="$NOW" CONFIG="$work/${CFGDIR:-cfg}/config.json" TEMPLATES="$work/${CFGDIR:-cfg}" SETS="$set" \
    META_LINE="$(meta 26.1.2.3 "$ENTRY_PLAIN")" DEF="$DEF_PLAIN" "$@" \
    bash "$work/cfg/restore-check.sh" run >"$work/out" 2>"$work/stderr"
  RC=$?
}
J() { jq -r "$1" "$work/out"; }
sqlall() { cat "$work/sql"; }

run audit
check "the passing run exits 0" "$RC" 0
check "result ok, reason none" "$(J '.result + "/" + .reason')" "ok/none"
check "the line names the backup, the newest record and the comparison" "$(J '.backup_id + " " + .newest + " " + .comparison')" "b2 2026-12-18T02:00:00Z exact"
check "the RPO is the backup's age" "$(J '.rpo_seconds')" 3600
check "the line has an RTO" "$(J 'has("rto_seconds")')" true
contains "the key never appears as an argument: only the placeholders are sent" "$(sqlall)" "@@AK@@"
lacks "no call names a namespace but the scratch one" "$(cat "$work/violations" 2>/dev/null)" "namespace"
contains "the pod was deleted after" "$(cat "$work/calls")" "delete pods -l restore-check.krateo.io/run="
contains "the metadata is listed with the s3 function over <url>/<set>/*/*/metadata.json" "$(sqlall)" "/audit/*/*/metadata.json"
contains "the restore reads the chosen backup's own directory" "$(sqlall)" "/audit/c1/b2/','@@AK@@'"
check "the image is the one listed for the backup's version, repository:version@digest" "$(jq -r '.spec.containers[0].image' "$work/applied.json")" "clickhouse/clickhouse-server:26.1.2.3@$D1"
contains "merges are stopped for the table" "$(sqlall)" "SYSTEM STOP MERGES exampledb.events;"
contains "and so is the TTL clean-up" "$(sqlall)" "SYSTEM STOP TTL MERGES exampledb.events;"
check "per table: create, stop merges, stop TTL merges, restore, in that order" "$(order_ok exampledb.events)" yes
check "a definition runs alone: as one plain statement, no key replacement, no --multiquery" "$(grep -c '^one.CREATE TABLE exampledb.events' "$work/modes")" 1
check "our statements (stops and restore) are the ones sent with the key" "$(grep -c '^multi.SYSTEM STOP MERGES exampledb.events' "$work/modes")" 1
lacks "no definition goes through the key call" "$(grep '^multi' "$work/modes")" "CREATE TABLE"
lacks "no server-wide stop (it would miss tables the restore creates)" "$(sqlall)" "SYSTEM STOP MERGES;"
contains "a plain table is created from its own definition, as it is" "$(sqlall)" "ENGINE = MergeTree"
contains "and restored into the existing table" "$(sqlall)" "SETTINGS create_table = 'must-exist';"
lacks "without the different-definition setting, which only an edited engine needs" "$(sqlall)" "allow_different_table_def"
run billing FINAL_COUNT=80 META_LINE="$(meta 26.1.2.3 "$ENTRY_REPL" exampledb.records)"
check "billing runs the same way (set name in the line)" "$(J '.set + "/" + .result')" "billing/ok"
contains "a merging table is also counted with FINAL" "$(sqlall)" "FINAL"

# the comparison, one function
run audit COUNT=99
check "a plain count below the exact one is count_mismatch" "$(J '.result + "/" + .reason')" "failed/count_mismatch"
check "the pod is deleted after a failure too" "$(grep -c 'delete pods' "$work/calls")" 1
run audit COUNT=101
check "one row too many is count_mismatch" "$(J '.reason')" count_mismatch
RANGE=$(jq -c '.rows_before = 100 | .rows_after = 200 | .exact = false' <<<"$ENTRY_PLAIN")
run audit COUNT=150 META_LINE="$(meta 26.1.2.3 "$RANGE")"
check "a table written during the backup passes inside the range and says so" "$(J '.result + "/" + .comparison')" "ok/range"
run audit COUNT=250 META_LINE="$(meta 26.1.2.3 "$RANGE")"
check "above the range fails" "$(J '.reason')" count_mismatch
run audit COUNT=50 META_LINE="$(meta 26.1.2.3 "$RANGE")"
check "below the range fails" "$(J '.reason')" count_mismatch
FALL=$(jq -c '.rows_before = 200 | .rows_after = 100 | .exact = false' <<<"$ENTRY_PLAIN")
run audit COUNT=150 META_LINE="$(meta 26.1.2.3 "$FALL")"
check "rows that FELL during the backup (before 200, after 100) pass inside the range" "$(J '.result + "/" + .comparison')" "ok/range"
run audit COUNT=250 META_LINE="$(meta 26.1.2.3 "$FALL")"
check "above the larger of the two fails" "$(J '.reason')" count_mismatch
run audit COUNT=99 META_LINE="$(meta 26.1.2.3 "$FALL")"
check "below the smaller of the two fails" "$(J '.reason')" count_mismatch
FALLF=$(jq -c '.rows_final_before = 90 | .rows_final_after = 70 | .final_exact = false' <<<"$ENTRY_REPL")
run billing FINAL_COUNT=80 META_LINE="$(meta 26.1.2.3 "$FALLF" exampledb.records)"
check "a falling FINAL pair (90 then 70) passes at 80" "$(J '.result')" ok
run billing FINAL_COUNT=95 META_LINE="$(meta 26.1.2.3 "$FALLF" exampledb.records)"
check "and fails above the larger" "$(J '.reason')" count_mismatch
run billing FINAL_COUNT=80 META_LINE="$(meta 26.1.2.3 "$ENTRY_REPL" exampledb.records)"
check "FINAL equal to the recorded one passes" "$(J '.result')" ok
run billing FINAL_COUNT=79 META_LINE="$(meta 26.1.2.3 "$ENTRY_REPL" exampledb.records)"
check "FINAL off the recorded one is count_mismatch" "$(J '.reason')" count_mismatch
NOFINAL=$(jq -c '.rows_final_before = null | .rows_final_after = null | .final_exact = null | .note = "FINAL skipped above the limit"' <<<"$ENTRY_REPL")
run billing META_LINE="$(meta 26.1.2.3 "$NOFINAL" exampledb.records)"
check "no FINAL count recorded: the run passes and says not_compared, never exact" "$(J '.result + "/" + .comparison')" "ok/not_compared"
contains "and the reason is in the log" "$(cat "$work/stderr")" "FINAL skipped above the limit"
NOPLAIN=$(jq -c '.rows_before = null | .rows_after = null | .exact = null | .note = "count failed"' <<<"$ENTRY_PLAIN")
run audit META_LINE="$(meta 26.1.2.3 "$NOPLAIN")"
check "no plain count recorded is verify_failed, not a pass" "$(J '.reason')" verify_failed
run audit NEWEST_EPOCH=0
check "a newest record at the epoch is verify_failed" "$(J '.reason')" verify_failed

# The oldest and the newest record, and the seal chain of the restored tables.
check "the line carries the oldest record too" "$(run audit; J .oldest)" "2026-12-18T01:00:00Z"
run audit OLDEST_EPOCH=1797600000
check "an oldest record later than the newest is verify_failed" "$(J '.result + "/" + .reason')" "failed/verify_failed"
run audit NEWEST_EPOCH=1797560000
check "a newest record later than the end of the backup that holds it is verify_failed" "$(J '.result + "/" + .reason')" "failed/verify_failed"
run audit ZERO_ROWS=3
check "rows without a time are left out of the oldest value and counted: the run passes" "$(J '.result + "/" + (.rows_without_time|tostring)')" "ok/3"
contains "and the log says which table and column" "$(cat "$work/stderr")" "3 rows of exampledb.events have no time in event_time"
run audit ZERO_ROWS=0
check "no such row: the field is left out" "$(J 'has("rows_without_time")')" false
run audit NEWEST_EPOCH=0 ZERO_ROWS=7
check "ALL rows without a time is red, and says so" "$(J '.reason')" verify_failed
contains "with the sentence about every row" "$(cat "$work/stderr")" "every row of exampledb.events has no time"
run audit NEWEST_EPOCH=1797560000 FUTURE_ROWS=4
contains "rows beyond the backup's end are counted and the distance of the newest is named" "$(cat "$work/stderr")" "4 rows of exampledb.events are later than the end of the backup that holds them; the newest value of event_time is 770 s after that end"
render "$work/cfgc" --set sets.audit.sealChain.enabled=true --set sets.audit.sealChain.sealTable=default.krateo_audit_seal --set sets.audit.sealChain.wormTable=default.krateo_audit_worm \
  --set 'sets.audit.tables={exampledb.events,default.krateo_audit_seal,default.krateo_audit_worm}'
META3=$(jq -nc --argjson e "$ENTRY_PLAIN" '{path: "bkt/pre/audit/c1/b2/metadata.json", line: ({set:"audit",chain:"c1",id:"b2",kind:"full",base:"c1",end_time:"2026-12-18T02:00:30Z",clickhouse_version:"26.1.2.3",tables:{"exampledb.events":$e,"default.krateo_audit_seal":$e,"default.krateo_audit_worm":$e}} | tojson)}')
vline() { jq -nc --arg st "$1" --arg c "$2" --arg pc "$3" --arg ps "$4" '{attributes:{"krateo.audit.status":$st,"krateo.audit.checked_seals":$c,"krateo.audit.problem_seals":$ps,"krateo.audit.problem_seal_count":$pc}}'; }
SECRETLINE='krateo.audit.status'
CFGDIR=cfgc run audit META_LINE="$META3"
check "a set with a seal chain: ok, and the line says how many seals were verified" "$(J '.result + "/" + (.chain_seals|tostring)')" "ok/100"
check "every file of the ConfigMap was placed in the pod (not three by name)" "$(sort "$work/placed" | tr '\n' ' ')" "extra.sh lib.sh verify-chain.sql verify.sh "
contains "verify.sh ran in the pod with the restored server's own address and database" "$(cat "$work/verify-ran")" "CH_DB=default"
contains "told it is a restored copy (AUDIT_VERIFY_RESTORED=true)" "$(cat "$work/verify-ran")" "AUDIT_VERIFY_RESTORED=true"
contains "without the storage key in its environment" "$(cat "$work/verify-ran")" "-u S3_AK -u S3_SK"
lacks "the verifier's JSON line is nowhere in the output" "$(cat "$work/out")" "$SECRETLINE"
lacks "nor in the log" "$(cat "$work/stderr")" "$SECRETLINE"
contains "the log says PASS" "$(cat "$work/stderr")" "seal chain PASS"
contains "the ConfigMap was read with get, in its namespace" "$(cat "$work/calls")" "-n krateo-system get configmap krateo-audit-worm-scripts -o json"
for okst in ok stale unsealed unprotected; do
  CFGDIR=cfgc run audit META_LINE="$META3" VERIFY_LINE="$(vline $okst 100 0 '')"
  check "status $okst passes" "$(J .result)" ok
done
CFGDIR=cfgc run audit META_LINE="$META3" VERIFY_LINE="$(vline tampered 100 0 '')"
check "CONTROL 1: a changed row (the verifier says tampered, no seal problem) is chain_broken" "$(J '.result + "/" + .reason')" "failed/chain_broken"
lacks "and the line is not in the output" "$(cat "$work/stderr")$(cat "$work/out")" "$SECRETLINE"
CFGDIR=cfgc run audit META_LINE="$META3" VERIFY_LINE="$(vline tampered 100 2 '2:segment 3:linkage')"
check "CONTROL 2: a deleted seal in the middle (problem seals) is chain_broken" "$(J '.result + "/" + .reason')" "failed/chain_broken"
contains "and the seals and rules are named for people" "$(cat "$work/stderr")" "2:segment 3:linkage"
CFGDIR=cfgc run audit META_LINE="$META3" VERIFY_LINE="$(vline ok 100 1 '2:segment')"
check "a problem seal under a status of ok is still chain_broken" "$(J '.reason')" chain_broken
CFGDIR=cfgc run audit META_LINE="$META3" COUNT=100 VERIFY_LINE="$(vline ok 99 0 '')"
check "fewer checked seals than the table holds is chain_broken" "$(J '.reason')" chain_broken
CFGDIR=cfgc run audit META_LINE="$META3" VERIFY_LINE="$(vline ok 0 0 '')"
check "no seal checked is verify_failed, never a pass" "$(J '.reason')" verify_failed
CFGDIR=cfgc run audit META_LINE="$META3" VERIFY_LINE="$(vline mystery 100 0 '')"
check "a status the contract does not list is chain_broken" "$(J '.reason')" chain_broken
CFGDIR=cfgc run audit META_LINE="$META3" VERIFY_LINE='garbage'
check "an unreadable answer is verify_failed" "$(J '.reason')" verify_failed
CFGDIR=cfgc run audit META_LINE="$META3" NO_SCRIPTS=1
check "scripts that cannot be read are verify_failed" "$(J '.result + "/" + .reason')" "failed/verify_failed"
CFGDIR=cfgc run audit META_LINE="$META3" NO_VERIFY_SQL=1
check "a ConfigMap without one of the three scripts is verify_failed" "$(J '.reason')" verify_failed
CFGDIR=cfgc run audit META_LINE="$META3" VERIFY_HANG=1
check "a verifier that hangs is verify_failed" "$(J '.reason')" verify_failed
CFGDIR=cfgc run audit META_LINE="$META3" COUNT=99
check "a wrong expected count per table still fails first: count_mismatch" "$(J '.reason')" count_mismatch
check "the pod is deleted after a chain failure too" "$(grep -c 'delete pods' "$work/calls")" 1
run audit
check "without sealChain the ConfigMap is never read" "$(grep -c 'krateo-system' "$work/calls")" 0

# The age limit belongs to the backup's schedule: a nightly backup is checked against 26 h (93600 s)
render "$work/cfg26" --set rpoTargetSeconds.audit=93600
CFGDIR=cfg26 run audit FAKE_NOW=$((1797559230 + 25 * 3600))
check "a backup 25 h old passes the 26 h limit" "$(J '.result + "/" + (.rpo_seconds|tostring)')" "ok/90000"
CFGDIR=cfg26 run audit FAKE_NOW=$((1797559230 + 27 * 3600))
check "a backup 27 h old fails it: rpo_exceeded" "$(J '.result + "/" + .reason')" "failed/rpo_exceeded"
run audit FAKE_NOW=$((1797559230 + 25 * 3600))
check "CONTROL: the same 25 h old backup fails the 2 h limit of the other config" "$(J '.reason')" rpo_exceeded

# age, version
run audit FAKE_NOW=$((NOW + 100000))
check "a backup older than the set's limit is rpo_exceeded" "$(J '.result + "/" + .reason')" "failed/rpo_exceeded"
run audit META_LINE="$(meta 27.0.0.1 "$ENTRY_PLAIN")"
check "a backup made by a version the set does not list is version_unlisted" "$(J '.reason')" version_unlisted
contains "and says which" "$(cat "$work/stderr")" "backup made by ClickHouse 27.0.0.1, no image listed for it"
lacks "no RESTORE statement was sent, and no other version was tried" "$(sqlall)" "RESTORE TABLE"
CFGDIR=cfg2 run audit META_LINE="$(meta 25.8.1.1 "$ENTRY_PLAIN")"
check "an older listed version is started" "$(J '.result')" ok
check "the pod was replaced by the older image" "$(jq -r '.spec.containers[0].image' "$work/applied.json")" "clickhouse/clickhouse-server:25.8.1.1@$D2"
check "two pods were applied (reader, then the restore pod)" "$(grep -c '"kind":"Pod"' "$work/applied-all.json")" 2
run audit META_LINE="$(meta 26.1.2.3 "$ENTRY_PLAIN")"
check "the newest listed version is the reader and is kept when it is the backup's" "$(grep -c '"kind":"Pod"' "$work/applied-all.json")" 1
CFGDIR=cfg2 run audit META_LINE="$(meta 26.1.2.3 "$ENTRY_PLAIN" exampledb.events incremental c1)" BASE_LINE="$(meta 25.8.1.1 "$ENTRY_PLAIN" | jq -c '.path = "bkt/pre/audit/c1/c1/metadata.json"')"
check "an incremental whose base was made by another version runs the newer and says mixed_versions" "$(J '.result + "/" + (.mixed_versions|tostring)')" "ok/true"
check "the newer image is the one started" "$(jq -r '.spec.containers[0].image' "$work/applied.json")" "clickhouse/clickhouse-server:26.1.2.3@$D1"

# a Replicated table
run audit DEF="$DEF_REPL" META_LINE="$(meta 26.1.2.3 "$(jq -c '.engine = "ReplicatedMergeTree"' <<<"$ENTRY_PLAIN")")"
check "a Replicated table passes" "$(J '.result')" ok
contains "its definition is read from the backup's metadata directory" "$(sqlall)" "/audit/c1/b2/metadata/exampledb/events.sql"
contains "it is created with the same columns and a plain engine" "$(sqlall)" "CREATE TABLE exampledb.events"
contains "the engine lost its Replicated prefix and path arguments" "$(grep -A8 'CREATE TABLE exampledb.events' "$work/sql" | tr '\n' ' ')" "ENGINE = MergeTree()"
lacks "no ATTACH and no UUID is left in the CREATE" "$(grep -A8 'CREATE TABLE exampledb.events' "$work/sql")" "ATTACH"
lacks "no Replicated engine is created" "$(grep -A8 'CREATE TABLE exampledb.events' "$work/sql")" "ReplicatedMergeTree"
check "the same order for it" "$(order_ok exampledb.events)" yes
contains "the restore goes into the existing table" "$(sqlall)" "SETTINGS create_table = 'must-exist', allow_different_table_def = 1"
REPL_META="$(meta 26.1.2.3 "$(jq -c '.engine = "ReplicatedMergeTree"' <<<"$ENTRY_PLAIN")")"
run audit DEF="ATTACH TABLE _ UUID 'a'
(\`ts\` DateTime)
ENGINE = ReplicatedMergeTree(\"/p\", \"{replica}\")
ORDER BY ts" META_LINE="$REPL_META"
check "an engine written in a form the edit does not match is definition_unrecognised, not run unedited" "$(J '.reason')" definition_unrecognised
lacks "and no RESTORE was sent" "$(sqlall)" "RESTORE TABLE"
run audit DEF="ATTACH TABLE _ UUID 'a'
(\`ts\` DateTime, \`x\` String COMMENT 'ReplicatedMergeTree')
ENGINE = ReplicatedMergeTree('/p', '{replica}')
ORDER BY ts" META_LINE="$REPL_META"
check "two matches of a Replicated engine are definition_unrecognised" "$(J '.reason')" definition_unrecognised
run audit DEF="ATTACH TABLE _ UUID 'a'
(\`ts\` DateTime)
ENGINE = SomeOtherEngine()
ORDER BY ts" META_LINE="$REPL_META"
check "no Replicated engine in the definition of a Replicated table is definition_unrecognised" "$(J '.reason')" definition_unrecognised
run audit DEF="" META_LINE="$(meta 26.1.2.3 "$(jq -c '.engine = "ReplicatedMergeTree"' <<<"$ENTRY_PLAIN")")"
check "a definition that cannot be read from the backup is reason restore, not a guess" "$(J '.reason')" restore

# a plain table whose definition holds a Replicated engine the metadata does not name
run audit DEF="$DEF_REPL"
check "a definition holding a Replicated engine the metadata does not name is definition_unrecognised" "$(J '.reason')" definition_unrecognised
lacks "and no RESTORE was sent" "$(sqlall)" "RESTORE TABLE"

# an incremental holds only the definitions that changed: an unchanged one is read from its base, and only "not found" goes on
BASE_FULL="$(meta 26.1.2.3 "$ENTRY_PLAIN" exampledb.events full c1 | jq -c '.path = "bkt/pre/audit/c1/c1/metadata.json"')"
INCR="$(meta 26.1.2.3 "$ENTRY_PLAIN" exampledb.events incremental c1)"
run audit META_LINE="$INCR" BASE_LINE="$BASE_FULL" DEF_MISSING_IN="/c1/b2/metadata/"
check "a definition missing from the incremental is read from its base" "$(J '.result')" ok
contains "the incremental was tried first" "$(sqlall)" "/audit/c1/b2/metadata/exampledb/events.sql"
contains "then the base" "$(sqlall)" "/audit/c1/c1/metadata/exampledb/events.sql"
contains "the restore itself still runs from the incremental" "$(sqlall)" "/audit/c1/b2/','@@AK@@','@@SK@@') SETTINGS create_table"
run audit META_LINE="$INCR" BASE_LINE="$BASE_FULL"
check "a definition found in the incremental is not looked for further" "$(grep -c 'c1/c1/metadata/exampledb' "$work/sql")" 0
run audit META_LINE="$INCR" BASE_LINE="$BASE_FULL" DEF_MISSING_IN="/metadata/exampledb"
check "a definition found nowhere is reason restore" "$(J '.reason')" restore
contains "and the message names the backups looked at" "$(cat "$work/stderr")" "b2 c1"
run audit META_LINE="$INCR" BASE_LINE="$BASE_FULL" DEF_ERR=1
check "any other error stays an error" "$(J '.reason')" restore
check "and the base is not tried" "$(grep -c 'c1/c1/metadata/exampledb' "$work/sql")" 0

# ch_one, the one-statement call, run for real against a stand-in for the server's HTTP interface
run audit
check "the definition call has the key variables removed from its environment" "$(grep -c 'env -u S3_AK -u S3_SK timeout -k 5 [0-9]* bash -c' "$work/calls")" 1
check "and goes to the HTTP interface on 127.0.0.1:8123" "$(grep -c '/dev/tcp/127.0.0.1/${1:-8123}' "$work/calls")" 1
python3 - "$work/http.port" "$work/http.body" <<'PY' &
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(s):
        b = s.rfile.read(int(s.headers["Content-Length"]))
        open(sys.argv[2], "ab").write(b + b"\n---\n")
        bad = b";" in b
        out = b"Code: 62. multi-statements are not allowed\n" if bad else b"Ok.\n"
        s.send_response(400 if bad else 200); s.send_header("Content-Length", str(len(out))); s.end_headers(); s.wfile.write(out)
    def log_message(*a): pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(srv.server_port))
srv.serve_forever()
PY
HTTP_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$work/http.port" ] && break; sleep 0.5; done
ONE_SCRIPT=$(sed -n "/^CH_ONE_SCRIPT='/,/^ch_one()/p" "$work/cfg/restore-check.sh" | sed '$d' | sed "1s/^CH_ONE_SCRIPT='//" | sed '$s/'"'"'$//')
printf 'CREATE TABLE exampledb.t (a Int)\nENGINE = MergeTree ORDER BY a' | S3_AK=AKEYAKEY1 bash -c "$ONE_SCRIPT" _ "$(cat "$work/http.port")" 2>"$work/one.err"
check "one statement is sent as the body and accepted" "$?" 0
check "the body is exactly the statement" "$(head -n2 "$work/http.body" | tr '\n' '|')" "CREATE TABLE exampledb.t (a Int)|ENGINE = MergeTree ORDER BY a|"
printf 'CREATE TABLE exampledb.t (a Int); CREATE TABLE exampledb.planted (b Int)' | bash -c "$ONE_SCRIPT" _ "$(cat "$work/http.port")" 2>"$work/one.err"
check "a second statement is refused by the server and the call fails" "$?" 1
contains "with the server's message on stderr" "$(cat "$work/one.err")" "multi-statements"
kill "$HTTP_PID" 2>/dev/null; wait "$HTTP_PID" 2>/dev/null

# a definition from the bucket cannot carry the key placeholder, nor a second statement
run audit DEF="CREATE TABLE exampledb.events (ts DateTime, k String DEFAULT '@@AK@@') ENGINE = MergeTree ORDER BY ts"
check "a definition holding @@ is definition_unrecognised" "$(J '.reason')" definition_unrecognised
lacks "and nothing was created or restored" "$(sqlall)" "RESTORE TABLE"
lacks "and the definition was never sent" "$(cat "$work/modes")" "CREATE TABLE"

# the key never leaves the pod: a client that prints the whole failed query, in the restore and in a read
run audit LEAKY_RESTORE=1
check "a failed restore is reason restore" "$(J '.reason')" restore
lacks "its text has no access key" "$(cat "$work/out" "$work/stderr")" "AKEYAKEY1"
lacks "and no secret key" "$(cat "$work/out" "$work/stderr")" "SKEYSKEY2"
contains "the key values are replaced by [hidden]" "$(cat "$work/out" "$work/stderr")" "[hidden]"
run audit LEAKY_READ=1
check "a failed read is reason download" "$(J '.reason')" download
lacks "its text has no access key" "$(cat "$work/out" "$work/stderr")" "AKEYAKEY1"
lacks "and no secret key" "$(cat "$work/out" "$work/stderr")" "SKEYSKEY2"

# the rest
run audit NO_BACKUP=1
check "no complete backup is download" "$(J '.reason')" download
run audit READ_HANG=1
check "a read that hits its limit is timeout" "$(J '.reason')" timeout
contains "with the network rule on, the message says what the rule allows and which values to set" "$(cat "$work/stderr")" "networkPolicy.allowPrivate / networkPolicy.storePorts"
run audit RESTORE_HANG=1
check "a restore that hits its limit is timeout" "$(J '.reason')" timeout
check "and the pod is still deleted" "$(grep -c 'delete pods' "$work/calls")" 1
run audit
contains "every restored table is checked (CHECK TABLE) and the time is logged" "$(sqlall)" "CHECK TABLE"
contains "the check line is in the log" "$(cat "$work/stderr")" "check_table tables="
run audit CHECK_RESULT=0
check "CONTROL: a restored table that fails CHECK TABLE (result 0) is data_corrupt" "$(J '.result + "/" + .reason')" "failed/data_corrupt"
contains "and stderr names the table" "$(cat "$work/stderr")" "restored table"
run audit CHECK_ERR=1
check "CONTROL: CHECK TABLE that errors (checksum mismatch) is data_corrupt" "$(J '.reason')" data_corrupt
lacks "and the server's text (part names) is not in the output" "$(cat "$work/stderr")$(cat "$work/out")" "SECRETPARTDETAIL"
run audit CHECK_HANG=1
check "a CHECK TABLE that hits its limit is check_timeout (not data_corrupt)" "$(J '.reason')" check_timeout
run audit NEVER_READY=1
check "a pod that never becomes Ready is timeout" "$(J '.reason')" timeout
run audit META_LINE="$(meta 26.1.2.3 "$ENTRY_PLAIN" | jq -c '.path = "bkt/pre/audit/c9/b2/metadata.json"')"
check "metadata.json read from another chain than it names is chain_mismatch" "$(J '.reason')" chain_mismatch
run audit META_LINE="$(meta 26.1.2.3 "$ENTRY_PLAIN" exampledb.other)"
check "a configured table missing from metadata.json is verify_failed" "$(J '.reason')" verify_failed

# the daily light check: the same rule for the newest backup, no restore
prun() { # <set> [env...]
  local set=$1; shift
  : > "$work/calls"; : > "$work/sql"; : > "$work/applied-all.json"; rm -f "$work"/violations "$work"/applied.json "$work/pod-gone"
  env PATH="$work/bin:$PATH" FAKE="$work" FAKE_NOW="$NOW" CONFIG="$work/cfg/config.json" TEMPLATES="$work/cfg" SETS="$set" \
    META_LINE="$(meta 26.1.2.3 "$ENTRY_PLAIN")" DEF="$DEF_REPL" "$@" \
    bash "$work/cfg/restore-check.sh" probe >"$work/out" 2>"$work/stderr"
  RC=$?
}
prun audit
check "the light check passes on a fresh backup, with its own event" "$(J '.event + " " + .result + " " + .backup_id')" "krateo.backup.backup_probe ok b2"
check "it exits 0" "$RC" 0
lacks "it sends no RESTORE" "$(sqlall)" "RESTORE TABLE"
lacks "and no STOP MERGES" "$(sqlall)" "SYSTEM STOP"
contains "it finds the backup with the same query as the restore" "$(sqlall)" "/audit/*/*/metadata.json"
contains "and removes its pod" "$(cat "$work/calls")" "delete pods -l restore-check.krateo.io/run="
prun audit NO_BACKUP=1
check "backups hidden from the key: download, a failed line" "$(J '.result + "/" + .reason')" "failed/download"
prun audit FAKE_NOW=$((NOW + 100000))
check "a backup older than the limit: rpo_exceeded" "$(J '.reason')" rpo_exceeded
prun audit READ_HANG=1
check "a list that hangs: timeout" "$(J '.reason')" timeout
check "the pod is removed after every failure" "$(grep -c 'delete pods' "$work/calls")" 1
prun billing META_LINE="$(meta 26.1.2.3 "$ENTRY_REPL" exampledb.records)"
check "the light check of billing" "$(J '.set + "/" + .result')" "billing/ok"
prun keycloak
check "the light check ignores a set that is not a ClickHouse set" "$(wc -c < "$work/out" | tr -d ' ')" 0

old=$(date -u -d '-10 hours' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v-10H +%Y-%m-%dT%H:%M:%SZ)
cat > "$work/bin/kubectl" <<FAKE
#!/usr/bin/env bash
echo "\$*" >> "$work/calls"
case "\$*" in
  *"get pods -l"*) echo '{"items":[{"metadata":{"name":"rc-audit-old","creationTimestamp":"$old"}},{"metadata":{"name":"other-old","creationTimestamp":"$old"}}]}' ;;
  *"get "*) echo '{"items":[]}' ;;
esac
exit 0
FAKE
: > "$work/calls"
env PATH="$work/bin:$PATH" CONFIG="$work/cfg/config.json" bash "$work/cfg/restore-check.sh" sweep >/dev/null 2>"$work/stderr"
contains "the sweeper deletes the expired scratch pod" "$(cat "$work/calls")" "delete pods rc-audit-old"
lacks "the sweeper never deletes a pod that is not rc-named" "$(cat "$work/calls")" "other-old"
exit "$fail"
