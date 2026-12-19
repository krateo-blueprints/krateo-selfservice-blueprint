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

# --- 1. static: one kubectl call site, namespace pinned ---------------------------------------------------------------------
sites=$(grep -v '^[[:space:]]*#' "$work/cfg/restore-check.sh" | grep -c 'kubectl')
check "exactly one non-comment line names kubectl" "$sites" 1
contains "that line pins the scratch namespace" "$(grep -v '^[[:space:]]*#' "$work/cfg/restore-check.sh" | grep kubectl)" 'kubectl -n "$NS"'
bash -n "$work/cfg/restore-check.sh" && echo "ok   the script parses" || { echo "FAIL the script does not parse"; fail=1; }

# --- the fake kubectl --------------------------------------------------------------------------------------------------------
mkdir -p "$work/bin"
cat > "$work/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
# Records the call; answers from files in $FAKE (state) and env (scenario).
echo "$*" >> "$FAKE/calls"
[ "$1" = "-n" ] || { echo "fake kubectl: a call without -n: $*" >> "$FAKE/violations"; }
ns=$2; shift 2
[ "$ns" = restore-check-scratch ] || echo "fake kubectl: namespace $ns" >> "$FAKE/violations"
cmd=$1; shift
case "$cmd" in
  apply) cat > "$FAKE/applied-$(date +%s%N).json"; echo applied ;;
  delete) echo deleted ;;
  get)
    res=$1
    case "$*" in
      *"-o json"*)
        if [[ "$res" == clusters.postgresql.cnpg.io && "${2:-}" == "-l" ]]; then cat "${CLUSTERS_LIST:-$FAKE/empty.json}"
        elif [[ "$res" == objectstores.barmancloud.cnpg.io && "${2:-}" == "-l" ]]; then cat "${STORES_LIST:-$FAKE/empty.json}"
        elif [[ "$res" == clusters.postgresql.cnpg.io ]]; then echo '{"status":{"phase":"Cluster in healthy state","conditions":[{"type":"Ready","status":"True"}]}}'
        else echo '{}'; fi ;;
      *currentPrimary*) echo rc-keycloak-pod-1 ;;
      "pods -l"*"-o name"*) [ -z "${LOGS:-}" ] || echo pod/rc-keycloak-pod-1 ;;
      *) : ;;   # -o name lists, nothing left
    esac ;;
  exec)
    sql=${@: -1}
    case "$sql" in
      *pg_last_xact_replay_timestamp*) printf '%s\n' "${REPLAY:-}" ;;
      *"::timestamptz"*) echo "1790000000|50" ;;
      "select count(*) from realm") if [[ "$*" == *" -h "* ]]; then echo "${LIVE_REALMS:-1}"; else echo "${REALMS:-1}"; fi ;;
      "select count(*) from user_entity") if [[ "$*" == *" -h "* ]]; then echo "${LIVE_USERS:-10}"; else echo "${USERS:-10}"; fi ;;
      "select count(*) from client") echo "${CLIENTS:-5}" ;;
      *) echo 0 ;;
    esac
    case "$*" in *" -i "*) cat > /dev/null ;; esac ;;
  logs) printf '%s\n' "${LOGS:-}" ;;
esac
exit 0
FAKE
chmod +x "$work/bin/kubectl"
echo '{"items":[]}' > "$work/empty.json"

run() { # <mode> [env...]: runs the rendered script with the fake kubectl; prints its stdout; leaves rc in $RC
  local mode=$1; shift
  : > "$work/calls"; rm -f "$work"/violations "$work"/applied-*.json
  env PATH="$work/bin:$PATH" FAKE="$work" CONFIG="$work/cfg/config.json" TEMPLATES="$work/cfg" SETS=keycloak "$@" \
    bash "$work/cfg/restore-check.sh" "$mode" >"$work/out" 2>"$work/stderr"
  RC=$?
}

# --- 2. the sweeper -----------------------------------------------------------------------------------------------------------
old=$(date -u -d '-10 hours' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v-10H +%Y-%m-%dT%H:%M:%SZ)
young=$(date -u +%Y-%m-%dT%H:%M:%SZ)
cat > "$work/swept.json" <<EOF
{"items":[
 {"metadata":{"name":"rc-keycloak-old","creationTimestamp":"$old"}},
 {"metadata":{"name":"rc-keycloak-young","creationTimestamp":"$young"}},
 {"metadata":{"name":"keycloak-prod","creationTimestamp":"$old"}}
]}
EOF
run sweep CLUSTERS_LIST="$work/swept.json" STORES_LIST="$work/empty.json"; out=$(<"$work/out")
contains "the sweeper deletes the expired scratch Cluster" "$(cat "$work/calls")" "delete clusters.postgresql.cnpg.io rc-keycloak-old"
lacks "the sweeper keeps the young one" "$(cat "$work/calls")" "rc-keycloak-young"
lacks "the sweeper never deletes a name that does not start rc-" "$(cat "$work/calls")" "keycloak-prod"
contains "the sweeper reports what it swept" "$out" "restore-check-swept kind=clusters.postgresql.cnpg.io name=rc-keycloak-old"
check "every kubectl call of the sweeper is in the scratch namespace" "$(cat "$work/violations" 2>/dev/null)" ""
run sweep; out=$(<"$work/out"); contains "a sweep with nothing expired says so" "$out" "restore-check-swept none"

# --- 3. a run that works ------------------------------------------------------------------------------------------------------
run run REPLAY="1790000000|3600"; out=$(<"$work/out")
check "a good run exits 0" "$RC" 0
contains "it prints the success line" "$out" "restore-check-ok set=keycloak rto_seconds="
contains "the success line carries the RPO read from the data" "$out" " rpo_seconds=3600 run="
contains "it names the RPO source" "$out" "rpo_source=replay replay_epoch=1790000000"
contains "it prints the counts" "$out" "restore-check-counts set=keycloak"
lacks "no rpo-exceeded line when within target" "$out" "restore-check-rpo-exceeded"
contains "it cleaned up" "$out" "restore-check-cleanup set=keycloak result=ok"
check "every kubectl call is in the scratch namespace" "$(cat "$work/violations" 2>/dev/null)" ""
check "it applied exactly the ObjectStore and the Cluster" "$(ls "$work"/applied-*.json | wc -l | tr -d ' ')" 2
applied=$(cat "$work"/applied-*.json)
lacks "the applied objects have no plugins stanza" "$applied" '"plugins"'
contains "the applied Cluster is named rc-keycloak-<suffix>" "$applied" '"name":"rc-keycloak-'
contains "the applied objects carry the run label" "$applied" 'restore-check.krateo.io/run'
lacks "the placeholder name is gone" "$applied" 'RC_NAME'

# --- 4. the RPO target --------------------------------------------------------------------------------------------------------
run run REPLAY="1790000000|100000"; out=$(<"$work/out")
check "an RPO above the target exits non-zero" "$RC" 1
contains "it prints the success line (the restore worked)" "$out" "restore-check-ok set=keycloak"
contains "and the RPO-exceeded line with the target" "$out" "restore-check-rpo-exceeded set=keycloak rpo_seconds=100000 target_seconds=93600"

# --- 5. the checks ------------------------------------------------------------------------------------------------------------
run run REPLAY="1790000000|10" USERS=0; out=$(<"$work/out")
check "a count below its minimum fails the run" "$RC" 1
contains "with the reason and the count" "$out" "reason=count_below_min"
lacks "and prints no success line" "$out" "restore-check-ok"
contains "and still cleans up" "$out" "restore-check-cleanup set=keycloak result=ok"
run run REPLAY=""; out=$(<"$work/out")
check "no replay timestamp and no log line fails the run" "$RC" 1
contains "with reason rpo_unknown" "$out" "reason=rpo_unknown"
lacks "and prints no success line" "$out" "restore-check-ok"
run run REPLAY="" LOGS='{"msg":"x","record":{"message":"last completed transaction was at log time 2026-12-19 03:21:07.123456+00"}}'; out=$(<"$work/out")
contains "the end-of-recovery log line is the fallback RPO source" "$out" "rpo_source=log"

# --- 6. the live comparison ---------------------------------------------------------------------------------------------------
render --set sets.keycloak.live.enabled=true --set sets.keycloak.live.connectionSecret=ro --set sets.keycloak.live.toleranceRows=5; extract "$work/cfg"
live=(LIVE_KEYCLOAK_HOST=live.example.test LIVE_KEYCLOAK_PORT=5432 LIVE_KEYCLOAK_DBNAME=keycloak LIVE_KEYCLOAK_USER=ro LIVE_KEYCLOAK_PASSWORD=not-a-real-password-xyz)
run run REPLAY="1790000000|10" USERS=10 LIVE_USERS=12 "${live[@]}"; out=$(<"$work/out")
check "a copy within the tolerance of live passes" "$RC" 0
contains "and the counts show both sides" "$out" "users=10 live_users=12"
run run REPLAY="1790000000|10" USERS=10 LIVE_USERS=40 "${live[@]}"; out=$(<"$work/out")
check "a copy that lags live beyond the tolerance fails" "$RC" 1
contains "with reason live_mismatch" "$out" "reason=live_mismatch"
lacks "and prints no success line" "$out" "restore-check-ok"
run run REPLAY="1790000000|10" USERS=50 LIVE_USERS=12 "${live[@]}"; out=$(<"$work/out")
check "a copy with MORE rows than live fails (impossible without corruption or a wrong source)" "$RC" 1
contains "with reason live_mismatch" "$out" "reason=live_mismatch"
run run REPLAY="1790000000|10" USERS=10 LIVE_USERS=12 "${live[@]}" >/dev/null
lacks "the live password is never in a kubectl argument" "$(cat "$work/calls")" "not-a-real-password-xyz"
lacks "nor on stderr" "$(cat "$work/stderr")" "not-a-real-password-xyz"

# --- 7. the guard -------------------------------------------------------------------------------------------------------------
render; extract "$work/cfg"
jq '.spec.plugins = [{"name":"barman-cloud.cloudnative-pg.io","isWALArchiver":true}]' "$work/cfg/keycloak-cluster.json" > "$work/cfg/c.json" && mv "$work/cfg/c.json" "$work/cfg/keycloak-cluster.json"
run run REPLAY="1790000000|10"; out=$(<"$work/out")
check "a Cluster template with a plugins stanza is refused" "$RC" 1
contains "with reason refused_template" "$out" "reason=refused_template"
check "and nothing was applied" "$(ls "$work"/applied-*.json 2>/dev/null | wc -l | tr -d ' ')" 0
render; extract "$work/cfg"
jq '.spec.backup = {"target":"primary"}' "$work/cfg/keycloak-cluster.json" > "$work/cfg/c.json" && mv "$work/cfg/c.json" "$work/cfg/keycloak-cluster.json"
run run REPLAY="1790000000|10"; out=$(<"$work/out")
contains "a Cluster template with a backup stanza is refused" "$out" "reason=refused_template"
render; extract "$work/cfg"
run run REPLAY="1790000000|10"; out=$(<"$work/out")
check "the unmodified template (the passing twin) is accepted" "$RC" 0

# --- 8. another run in progress -----------------------------------------------------------------------------------------------
cat > "$work/busy.json" <<EOF
{"items":[{"metadata":{"name":"rc-keycloak-other","creationTimestamp":"$young"}}]}
EOF
run run CLUSTERS_LIST="$work/busy.json" REPLAY="1790000000|10"; out=$(<"$work/out")
check "a run does not start while another run's copy is young" "$RC" 0
contains "it says why" "$out" "restore-check-skipped reason=other_run_in_progress"
lacks "and creates nothing" "$(cat "$work/calls")" "apply"

exit $fail
