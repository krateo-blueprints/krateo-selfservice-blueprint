#!/bin/sh
# Reads what the gate writer did and what the platform shows, and prints JSON lines (evaluate.jq), then exactly one run line. Needs kubectl, jq
# and timeout. READ ONLY: get and list, nothing written to the cluster. Rights: see templates/check-rbac.yaml.
#   KUBECTL, WORK_DIR, EVALUATE_JQ   as in the other checks of this repo
#   GW_NS            the namespace of the gate writer (its status and releases ConfigMaps)
#   REC_NS, REC_PREFIX   where the records are, and the prefix of their names
#   SLOTS            how many slots there are (names krateo-bp-gate-slot-01 ...)
#   ABSTAIN_AFTER    seconds of abstaining that are a fault (default 600)
#   STALE_AFTER      seconds since the status' own time after which it is stale, never ok (default 300)
#   CONSOLE_NS       where the console reports are, one ConfigMap per customer (default krateo-system)
#   REPORTS_POLICY   the spec of the policy for who may write a report, as the chart renders it (JSON); empty: there is none, and no report is verified
#   CONSOLE_LEVELS_NS  where the ConfigMap blueprint-console-levels is (the program writes it); empty: it is switched off and not read
#   LEVELS_JSON      the platform's levels map as JSON
#   RUN_ID           an id of this run, in every line (default: the host name and the time)
#   KUBECTL_TIMEOUT  seconds each kubectl call may take (default 60), applied from outside
#   NOW_EPOCH        replaces the clock (tests)
# The run line is ALWAYS written: result success when every read worked (a thing that is not installed is an answer), unknown when one
# could not be read (the lines then carry result unreadable for that part; the exit status stays 0 so the Alerts read the lines).
KUBECTL="${KUBECTL:-kubectl}"; WORK_DIR="${WORK_DIR:-/tmp/work}"; EVALUATE_JQ="${EVALUATE_JQ:-/scripts/evaluate.jq}"
GW_NS="${GW_NS:-}"; REC_NS="${REC_NS:-krateo-blueprint-records}"; REC_PREFIX="${REC_PREFIX:-blueprint-record-}"
CONSOLE_NS="${CONSOLE_NS:-krateo-system}"; SLOTS="${SLOTS:-20}"; LEVELS_JSON="${LEVELS_JSON:-}"; [ -n "${LEVELS_JSON}" ] || LEVELS_JSON="{}"; ABSTAIN_AFTER="${ABSTAIN_AFTER:-600}"; STALE_AFTER="${STALE_AFTER:-300}"; KUBECTL_TIMEOUT="${KUBECTL_TIMEOUT:-60}"
mkdir -p "${WORK_DIR}" || exit 1
WRITTEN=""
run_line() { WRITTEN=yes; jq -nc --arg r "$1" --arg d "$2" --arg run "${RUN_ID:-${HOSTNAME:-run}}" '{event:"krateo.gate.run",run:$run,result:$r} + (if $d != "" then {detail:$d} else {} end)'; }
trap '[ -n "${WRITTEN}" ] || run_line unknown interrupted' EXIT
k() { timeout "${KUBECTL_TIMEOUT}" "${KUBECTL}" "$@"; }
notfound() { grep -q "NotFound\|not found" "$1" 2>/dev/null; }
unreadable_parts=""

# the writer's status and releases (own namespace)
w='{"read":"unreadable","status":null}'
if k -n "${GW_NS}" get configmap gate-writer-status -o json >"${WORK_DIR}/status.json" 2>"${WORK_DIR}/status.err"; then
  w="$(jq -c '{read:"ok", status: (try (.data.status | fromjson) catch null)}' "${WORK_DIR}/status.json")" || w='{"read":"unreadable","status":null}'
elif notfound "${WORK_DIR}/status.err"; then w='{"read":"absent","status":null}'; fi
rel='{"read":"unreadable","keys":[]}'
if k -n "${GW_NS}" get configmap gate-writer-releases -o json >"${WORK_DIR}/rel.json" 2>"${WORK_DIR}/rel.err"; then
  rel="$(jq -c '{read:"ok", keys: ((.data // {}) | keys), reason: ((.data.all // "") | [explode[] | if . < 32 or (. >= 127 and . <= 160) or . == 8232 or . == 8233 then 32 else . end] | implode | [splits("[[:space:]]+") | select(. != "")] | join(" ") | .[0:200])} | . + {all: (.reason != "")}' "${WORK_DIR}/rel.json")" || rel='{"read":"unreadable","keys":[]}'
elif notfound "${WORK_DIR}/rel.err"; then rel='{"read":"ok","keys":[]}'; fi

# the slots, one get by name each: only the owner mark is kept
: >"${WORK_DIR}/slots.jsonl"; i=1
while [ "${i}" -le "${SLOTS}" ]; do
  n="$(printf 'krateo-bp-gate-slot-%02d' "${i}")"
  if k get validatingadmissionpolicy "${n}" -o json >"${WORK_DIR}/slot.json" 2>"${WORK_DIR}/slot.err"; then
    jq -c --arg n "${n}" '{name:$n, read:"ok", owner:(.metadata.annotations["krateo.io/gate-owner"] // "")}' "${WORK_DIR}/slot.json" >>"${WORK_DIR}/slots.jsonl"
  elif notfound "${WORK_DIR}/slot.err"; then printf '{"name":"%s","read":"missing","owner":""}\n' "${n}" >>"${WORK_DIR}/slots.jsonl"
  else printf '{"name":"%s","read":"unreadable","owner":""}\n' "${n}" >>"${WORK_DIR}/slots.jsonl"; fi
  i=$((i+1))
done

# the records: only name and data are kept
rec='{"read":"unreadable","items":[]}'
if k -n "${REC_NS}" get configmaps -o json >"${WORK_DIR}/rec.json" 2>"${WORK_DIR}/rec.err"; then
  rec="$(jq -c --arg p "${REC_PREFIX}" '{read:"ok", items: [.items[] | select(.metadata.name | startswith($p)) | {name: (.metadata.name | ltrimstr($p)), data: (.data // {})}]}' "${WORK_DIR}/rec.json")" \
    || rec='{"read":"unreadable","items":[]}'
fi

# the console state of each customer: the small ConfigMap the selfservice chart writes per customer (label krateo.io/purpose=console-state). ONLY the four
# strings, the blueprint and the console it reports on, the name of the customer's namespace and the cluster name are kept; any other key of the object is dropped. No right on other kinds.
con='{"read":"unreadable","items":[]}'
if k -n "${CONSOLE_NS}" get configmaps -l krateo.io/purpose=console-state -o json >"${WORK_DIR}/con.json" 2>"${WORK_DIR}/con.err"; then
  con="$(jq -c '{read:"ok", items: [.items[] | {namespace: (.metadata.labels["selfservice.krateo.io/customer-namespace"] // "?"), name: (.metadata.labels["selfservice.krateo.io/cluster"] // "?"),
      created: (.metadata.creationTimestamp // ""), blueprint: (.data.blueprint // ""), consoleName: (.data.console // ""),
      console: ((.data // {}) | {clientId, found, written, confirmed} | tojson)}]}' "${WORK_DIR}/con.json")" || con='{"read":"unreadable","items":[]}'
fi

# the rule for who may write a report: the live policy and its binding, by name (evaluate.jq compares them with the chart's)
guard='{"read":"ok","expected":null}'
if [ -n "${REPORTS_POLICY:-}" ]; then
  gr=ok
  for g in validatingadmissionpolicy validatingadmissionpolicybinding; do
    if k get "${g}" krateo-console-reports-writers -o json >"${WORK_DIR}/${g}.json" 2>"${WORK_DIR}/${g}.err"; then :
    elif notfound "${WORK_DIR}/${g}.err"; then echo null >"${WORK_DIR}/${g}.json"
    else gr=unreadable; echo null >"${WORK_DIR}/${g}.json"; fi
  done
  guard="$(jq -nc --arg r "${gr}" --argjson e "${REPORTS_POLICY}" --slurpfile p "${WORK_DIR}/validatingadmissionpolicy.json" --slurpfile b "${WORK_DIR}/validatingadmissionpolicybinding.json" \
    'def part: if . == null then null else {created: .metadata.creationTimestamp, deleted: .metadata.deletionTimestamp, spec} end; {read:$r, expected:$e, policy:($p[0] | part), binding:($b[0] | part)}')" \
    || guard='{"read":"unreadable","expected":null}'
fi

# what the program says about the consoles, for the portal: per record only the verdict and its time are kept
lev='{"read":"off","items":[]}'
if [ -n "${CONSOLE_LEVELS_NS:-}" ]; then
  lev='{"read":"unreadable","items":[]}'
  if k -n "${CONSOLE_LEVELS_NS}" get configmap blueprint-console-levels -o json >"${WORK_DIR}/lev.json" 2>"${WORK_DIR}/lev.err"; then
    lev="$(jq -c '{read:"ok", items: [(.data // {}) | to_entries[] | (try (.value | fromjson) catch null) as $v | {record: .key} + (if ($v | type) == "object" then $v | {enforced, checkedAt} else {} end)]}' "${WORK_DIR}/lev.json")" || lev='{"read":"unreadable","items":[]}'
  elif notfound "${WORK_DIR}/lev.err"; then lev='{"read":"absent","items":[]}'; fi
fi

now="${NOW_EPOCH:-$(date +%s)}"; run="${RUN_ID:-${HOSTNAME:-run}-$now}"
jq -nc --argjson now "${now}" --arg run "${run}" --argjson ab "${ABSTAIN_AFTER}" --argjson st "${STALE_AFTER}" --argjson w "${w}" --argjson rel "${rel}" --argjson rec "${rec}" --argjson con "${con}" --argjson guard "${guard}" --argjson lev "${lev}" --argjson levels "${LEVELS_JSON}" \
  --slurpfile slots "${WORK_DIR}/slots.jsonl" \
  '{now:$now, run:$run, params:{abstainAfterSeconds:$ab, staleAfterSeconds:$st}, writer:$w, releases:$rel, slots:$slots, records:$rec, levels:$levels, consoles:$con, guard:$guard, consoleLevels:$lev}' >"${WORK_DIR}/input.json" || { run_line unknown input; exit 1; }
# the lines of the run, ending with the run line (evaluate.jq writes it: result, and the facts the Alerts count, one line per run)
jq -c -f "${EVALUATE_JQ}" "${WORK_DIR}/input.json" >"${WORK_DIR}/lines.jsonl" || { run_line unknown evaluate; exit 1; }
cat "${WORK_DIR}/lines.jsonl"; WRITTEN=yes
