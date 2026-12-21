#!/usr/bin/env bash
# The orchestrator script's ClickHouse sets (audit, billing), as rendered into the chart's ConfigMap, against a fake kubectl that answers
# the statements the script sends into the throwaway pod. No cluster. Each failing scenario has its passing twin:
#   ok line; wrong row count; a ReplacingMergeTree table; a stale backup; a backup from a newer ClickHouse; no complete backup;
#   a read that hits its limit; a restore that hits its limit; a pod that never becomes Ready; a table missing from metadata.json;
#   and in every case the pod is deleted and every call stays in the scratch namespace.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; echo "     want: $3"; echo "     got:  $2"; fail=1; fi; }
contains() { if grep -qF -- "$3" <<<"$2"; then echo "ok   $1"; else echo "FAIL $1 (no '$3' in: $(head -c 300 <<<"$2"))"; fail=1; fi; }
lacks() { if grep -qF -- "$3" <<<"$2"; then echo "FAIL $1 ('$3' present)"; fail=1; else echo "ok   $1"; fi; }

cp -R "$repo/restore-check" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template rc "$work/chart" --namespace restore-check-system -f "$work/chart/ci/render-values.yaml" -f "$work/chart/ci/render-values-clickhouse.yaml" > "$work/rendered.yaml"
mkdir -p "$work/cfg"
for key in restore-check.sh config.json audit-pod.json billing-pod.json; do
  yq "select(.kind == \"ConfigMap\" and .metadata.name == \"restore-check\") | .data[\"$key\"]" "$work/rendered.yaml" > "$work/cfg/$key"
done
bash -n "$work/cfg/restore-check.sh" && echo "ok   the script parses" || { echo "FAIL the script does not parse"; fail=1; }

mkdir -p "$work/bin"
cat > "$work/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/calls"
[ "$1" = "-n" ] || echo "no -n: $*" >> "$FAKE/violations"
[ "$2" = restore-check-scratch ] || echo "namespace $2: $*" >> "$FAKE/violations"
shift 2
cmd=$1; shift
case "$cmd" in
  apply) cat > "$FAKE/applied.json"; echo applied ;;
  delete) echo deleted >/dev/null; : > "$FAKE/pod-gone" ;;
  wait) [ -z "${NEVER_READY:-}" ] || exit 1 ;;
  get) case "$*" in
         "pods -l"*"-o name"*) [ -f "$FAKE/pod-gone" ] || echo pod/rc-x ;;
         *"-o json"*) echo '{"items":[]}' ;;
       esac ;;
  exec)
    sql=$(cat)
    echo "$sql" >> "$FAKE/sql"
    case "$sql" in
      *"/metadata.json"*)
        [ -z "${READ_HANG:-}" ] || exit 124
        [ -z "${NO_BACKUP:-}" ] || exit 0
        printf '%s\n' "$META_LINE" ;;
      "CREATE DATABASE scratch"*) [ -z "${RESTORE_HANG:-}" ] || exit 124 ;;
      *"FROM system.tables"*) echo "${ENGINE:-MergeTree}" ;;
      *"toUnixTimestamp"*) echo "${NEWEST_EPOCH:-1797600000}" ;;
      *"SELECT count()"*) echo "${COUNT:-100}" ;;
    esac ;;
esac
exit 0
FAKE
chmod +x "$work/bin/kubectl"
cat > "$work/bin/date" <<'FAKEDATE'
#!/usr/bin/env bash
if [ -n "${FAKE_NOW:-}" ] && [ "$*" = "-u +%s" ]; then echo "$FAKE_NOW"; else exec /bin/date "$@"; fi
FAKEDATE
chmod +x "$work/bin/date"
# The default backup ended 2026-12-18T02:00:30Z = 1797559230; the fake clock is 1 hour later. audit's limit is 7200 s.
NOW=1797562830
meta() { # <end_time> <clickhouse_version> <rows_before> <rows_after> <exact>
  jq -nc --arg et "$1" --arg v "$2" --argjson b "$3" --argjson a "$4" --argjson x "$5" --arg t "${TBL:-exampledb.events}" \
    '{path: "bkt/pre/audit/c1/b2/metadata.json", line: ({set:"audit",chain:"c1",id:"b2",kind:"incremental",end_time:$et,clickhouse_version:$v,
       tables:{($t):{rows_before:$b,rows_after:$a,exact:$x}}} | tojson)}'
}
run() { # <set> [env...]
  local set=$1; shift
  : > "$work/calls"; : > "$work/sql"; rm -f "$work"/violations "$work"/applied.json "$work/pod-gone"
  env PATH="$work/bin:$PATH" FAKE="$work" FAKE_NOW="$NOW" CONFIG="$work/cfg/config.json" TEMPLATES="$work/cfg" SETS="$set" \
    META_LINE="$(meta 2026-12-18T02:00:30Z 26.1.2.3 100 100 true)" "$@" \
    bash "$work/cfg/restore-check.sh" run >"$work/out" 2>"$work/stderr"
  RC=$?
}
J() { jq -r "$1" "$work/out"; }

run audit
check "the passing run exits 0" "$RC" 0
check "result ok, reason none" "$(J '.result + "/" + .reason')" "ok/none"
check "the line names the backup and the newest record" "$(J '.backup_id + " " + .newest')" "b2 2026-12-18T13:20:00Z"
check "the RPO is the backup's age" "$(J '.rpo_seconds')" 3600
check "the line has an RTO" "$(J 'has("rto_seconds")')" true
contains "the key never appears as an argument: only the placeholders are sent" "$(cat "$work/sql")" "@@AK@@"
lacks "no call names a namespace but the scratch one" "$(cat "$work/violations" 2>/dev/null)" "namespace"
contains "the pod was applied under a run label and deleted after" "$(cat "$work/calls")" "delete pods -l restore-check.krateo.io/run="
contains "the metadata is listed with the s3 function over <url>/<set>/*/*/metadata.json" "$(cat "$work/sql")" "/audit/*/*/metadata.json"
contains "the restore reads the chosen backup's own directory" "$(cat "$work/sql")" "/audit/c1/b2/','@@AK@@'"
check "the pod is not the platform's: it is named rc-<set>-<suffix>" "$(jq -r .metadata.name "$work/applied.json" | cut -c1-9)" "rc-audit-"
check "the image is the chart's value" "$(jq -r '.spec.containers[0].image' "$work/applied.json")" "clickhouse/clickhouse-server:26.1.2.3"

run billing TBL=exampledb.records META_LINE="$(TBL=exampledb.records meta 2026-12-18T02:00:30Z 26.1.2.3 100 100 true)"
check "billing runs the same way (set name in the line)" "$(J '.set + "/" + .result')" "billing/ok"
contains "billing reads its own set directory" "$(cat "$work/sql")" "/billing/*/*/metadata.json"

run audit COUNT=99
check "a wrong exact row count is count_mismatch" "$(J '.result + "/" + .reason')" "failed/count_mismatch"
check "the pod is deleted after a failure too" "$(grep -c 'delete pods' "$work/calls")" 1
run audit COUNT=101
check "one row too many is count_mismatch" "$(J '.reason')" count_mismatch
run audit COUNT=150 META_LINE="$(meta 2026-12-18T02:00:30Z 26.1.2.3 100 200 false)"
check "a non-exact table inside [rows_before, rows_after] passes" "$(J '.result')" ok
run audit COUNT=250 META_LINE="$(meta 2026-12-18T02:00:30Z 26.1.2.3 100 200 false)"
check "a non-exact table above rows_after fails" "$(J '.reason')" count_mismatch
run audit COUNT=50 META_LINE="$(meta 2026-12-18T02:00:30Z 26.1.2.3 100 200 false)"
check "a non-exact table below rows_before fails" "$(J '.reason')" count_mismatch
run audit COUNT=1 ENGINE=ReplacingMergeTree META_LINE="$(meta 2026-12-18T02:00:30Z 26.1.2.3 100 100 true)"
check "a Replacing table follows its own rule (pending a merge-proof number: not empty)" "$(J '.result')" ok
run audit COUNT=0 ENGINE=ReplacingMergeTree META_LINE="$(meta 2026-12-18T02:00:30Z 26.1.2.3 100 100 true)"
check "an empty Replacing table of a non-empty backup fails" "$(J '.reason')" count_mismatch
run audit NEWEST_EPOCH=0
check "a newest record at the epoch is verify_failed" "$(J '.reason')" verify_failed

run audit FAKE_NOW=$((NOW + 100000))
check "a backup older than the set's limit is rpo_exceeded" "$(J '.result + "/" + .reason')" "failed/rpo_exceeded"
run audit META_LINE="$(meta 2026-12-18T02:00:30Z 27.0.0.1 100 100 true)"
check "a backup from a newer ClickHouse than the image is version_older_than_backup" "$(J '.reason')" version_older_than_backup
contains "and no restore was attempted" "$(cat "$work/sql")" "/metadata.json"
lacks "no RESTORE statement was sent" "$(cat "$work/sql")" "RESTORE TABLE"
run audit META_LINE="$(meta 2026-12-18T02:00:30Z 26.1.2.3-alpine 100 100 true)"
check "a version with a suffix of the same number is fine" "$(J '.result')" ok
run audit NO_BACKUP=1
check "no complete backup is download" "$(J '.reason')" download
run audit READ_HANG=1
check "a read that hits its limit is timeout" "$(J '.reason')" timeout
run audit RESTORE_HANG=1
check "a restore that hits its limit is timeout" "$(J '.reason')" timeout
check "and the pod is still deleted" "$(grep -c 'delete pods' "$work/calls")" 1
run audit NEVER_READY=1
check "a pod that never becomes Ready is timeout" "$(J '.reason')" timeout
run audit META_LINE="$(meta 2026-12-18T02:00:30Z 26.1.2.3 100 100 true | jq -c '.path = "bkt/pre/audit/c9/b2/metadata.json"')"
check "metadata.json read from another chain than it names is chain_mismatch" "$(J '.reason')" chain_mismatch
run audit META_LINE="$(meta 2026-12-18T02:00:30Z 26.1.2.3 100 100 true | jq -c '.line |= (fromjson | .tables = {} | tojson)')"
check "a configured table missing from metadata.json is verify_failed" "$(J '.reason')" verify_failed

# the sweeper deletes only expired, labelled, rc-named pods when a ClickHouse set is on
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
