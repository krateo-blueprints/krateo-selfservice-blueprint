#!/usr/bin/env bash
# Controls for the gate rules (30 to 38) and the console rules (63 to 66) of the record guard (tests/kyverno/cases.json, the cases named g1-* and g2-*): each mutant of the RENDERED
# record guard is one deliberate defect and the g1 cases must fail on it. Needs the kyverno CLI on PATH. Mutations are literal replacements
# (hack/mutate.py); one that matches nothing is a failure.
#
# Shards: SHARD=<i>/<n> (default 0/1, all) runs only the mutants whose position in this file is congruent to i modulo n, so that every mutant is in
# exactly one shard. SHARD_JOB_INDEX, when set (the workflow sets it to the job's position in the matrix), must equal i, so the shards are exactly
# 0..n-1 and none runs twice. A shard also fails when the mutants it reached are not all the mutant lines of this file.
# LIST=1 prints the position and name of every mutant and stops.
set -euo pipefail
shard="${SHARD:-0/1}"; shard_i="${shard%/*}"; shard_n="${shard#*/}"
case "$shard_i$shard_n" in ''|*[!0-9]*) echo "FAIL: SHARD must be <i>/<n>, got '$shard'"; exit 1;; esac
[ "$shard_n" -ge 1 ] && [ "$shard_i" -lt "$shard_n" ] || { echo "FAIL: SHARD $shard is out of range"; exit 1; }
[ -z "${SHARD_JOB_INDEX:-}" ] || [ "$SHARD_JOB_INDEX" = "$shard_i" ] || { echo "FAIL: this is job $SHARD_JOB_INDEX of the matrix but SHARD names shard $shard_i"; exit 1; }
if [ "${LIST:-}" = 1 ]; then grep -E '^mutant "' "$0" | awk -F'"' '{printf "%d %s\n", NR-1, $2}'; exit 0; fi
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template blueprint-rollout "$work/chart" --show-only templates/policy.yaml > "$work/policy-native.yaml"
old='      expression: "oldObject"'
rns="$(helm show values "$work/chart" | sed -n 's/^recordNamespace: //p')"
rnew="      expression: 'dyn(resource.Get(\"v1\", \"configmaps\", \"${rns}\", \"previous-record\"))'"
inject() { # <in> <out>: the record guard reads its old state from a mocked ConfigMap (see hack/kyverno-test.sh)
  [ "$(grep -cxF "$old" "$1")" = 1 ] || { echo "FAIL: the record policy must have exactly one 'previous' expression"; exit 1; }
  while IFS= read -r line; do
    if [ "$line" = "$old" ]; then printf '%s\n' "$rnew"; else printf '%s\n' "$line"; fi
  done < "$1" > "$2"
}
helm template blueprint-rollout "$work/chart" --set 'reservedNames={openstack,snowplow}' --show-only templates/record-policy.yaml > "$work/record-native.yaml"
inject "$work/record-native.yaml" "$work/record-previous.yaml"
python3 - "$here/tests/kyverno/cases.json" "$work/g1-cases.json" <<'PY'
import json, sys
spec = json.load(open(sys.argv[1]))
spec["cases"] = [c for c in spec["cases"] if c["name"].startswith(("g1-", "g2-"))]
assert len(spec["cases"]) > 50, len(spec["cases"])
json.dump(spec, open(sys.argv[2], "w"))
PY
run() { # <native> <previous> <dir>
  mkdir -p "$3/cases"
  python3 "$here/hack/kyverno_cases.py" "$work/g1-cases.json" "$work/policy-native.yaml" "$work/policy-native.yaml" "$3/cases" "$1" "$2" > "$3/out.txt" 2>&1
}
run "$work/record-native.yaml" "$work/record-previous.yaml" "$work" || { echo "FAIL: the g1 cases do not pass on the unmutated policy"; cat "$work/out.txt"; exit 1; }
n=0; bad=0; ran=0
mutant() { # <name> <old> <new>
  local name="$1" k="$n" d; n=$((n+1))
  [ $((k % shard_n)) = "$shard_i" ] || return 0
  ran=$((ran+1)); d="$work/m$k"; mkdir -p "$d"
  if ! python3 "$here/hack/mutate.py" "$work/record-native.yaml" "$d/native.yaml" "$2" "$3"; then echo "FAIL  $name: the mutation does not apply"; bad=$((bad+1)); return; fi
  inject "$d/native.yaml" "$d/previous.yaml"
  if run "$d/native.yaml" "$d/previous.yaml" "$d"; then echo "FAIL  $name: SURVIVED (every case still passes)"; bad=$((bad+1)); else echo "ok    $name: killed"; fi
}
mutant "the gate shape is never refused"            '+ (!variables.gateOk' '+ (false && !variables.gateOk'
mutant "the empty list is not accepted"             'g == "[]" || (' 'false || ('
mutant "the earlier key order is not accepted"     '\\{\"capability\":' '\\{\"capabilities\":'
mutant "a list is not held to one key order"       '? g.matches(' '? g.startsWith("[{") || g.matches('
mutant "a gate of any length is matched"          'size(bytes(g)) <= 30000 && ' 'size(bytes(g)) <= 3000000 && '
mutant "an approved gate may disappear"            '+ (!variables.isCreate && (variables.verChanged || variables.appChanged)' '+ (false && (variables.verChanged || variables.appChanged)'
mutant "an approval may drop the gate"             '(variables.verChanged || variables.appChanged) && !(variables.old["approved.gate"]' 'variables.verChanged && !(variables.old["approved.gate"]'
mutant "a submission may drop the gate"            '(variables.verChanged || variables.appChanged) && !(variables.old["approved.gate"]' 'variables.appChanged && !(variables.old["approved.gate"]'
mutant "every write is asked for the gate"         '(variables.verChanged || variables.appChanged) && !(variables.old["approved.gate"]' '!(variables.old["approved.gate"]'
mutant "an empty approved gate counts as one"      '!(variables.old["approved.gate"] in ["", "[]"])' '!(variables.old["approved.gate"] in [""])'
mutant "a label may hold a semicolon"               '[^\";\\\\\\x00-\\x1f' '[^\"\\\\\\x00-\\x1f'
mutant "a label may hold DEL"                       '\\x7f\\x{2028}\\x{2029}]+' '\\x{2028}\\x{2029}]+'
mutant "a label may hold a line separator"          '\\x7f\\x{2028}\\x{2029}]+' '\\x7f\\x{2029}]+'
mutant "a label may hold a paragraph separator"     '\\x7f\\x{2028}\\x{2029}]+' '\\x7f\\x{2028}]+'
mutant "a label may be longer than 160"            'size(e.label) <= 160' 'size(e.label) <= 1600'
mutant "capabilities may repeat"                    'variables.gateLists[0][i - 1].capability < e.capability' 'variables.gateLists[0][i - 1].capability <= e.capability'
mutant "the groups shape is never refused"          '+ (!variables.groupsOk' '+ (false && !variables.groupsOk'
mutant "a forbidden group is never refused"         '+ (variables.gateForbidden' '+ (false && variables.gateForbidden'
mutant "the core group is allowed"                  'o.group == "" || ' ''
mutant "rbac is allowed"                            'o.group in ["rbac.authorization.k8s.io", ' 'o.group in ['
mutant "a star in a resource is allowed"           '|| o.resource.contains("*")' ''
mutant "a read verb is allowed"                     '["create", "update", "patch", "delete", "deletecollection", "connect"]' '["create", "update", "patch", "delete", "deletecollection", "connect", "get"]'
mutant "an operation need not be covered"           '+ (variables.gateUncovered' '+ (false && variables.gateUncovered'
mutant "a verb the capability lacks is covered"     'c.verbs.exists(w, w == "*" || w == v)' 'true'
mutant "another resource is covered"                'r == "*" || r == o.resource ||' 'true ||'
mutant "another group is covered"                   'c.groups.exists(g, g == "*" || g == o.group)' 'true'
mutant "operations may repeat or be unsorted"       'e.operations[j - 1].group + "/" + e.operations[j - 1].resource < o.group + "/" + o.resource' 'true'
mutant "verbs may repeat or be unsorted"            'k == 0 || o.verbs[k - 1] < v' 'true'
mutant "a gate may have no covers"                  '\"covers\":\\[' '\"cover\":\\['
mutant "a level outside the map is allowed"         '!(e.acr in variables.levelKeys)' 'false'
mutant "another blueprint's kind may be gated"      'o.resource.split("/")[0] == variables.new[["chart.resource", "approved.resource"][i]]' 'true'
mutant "a shipped CRD's plural is not pinned"       '(o.group + "/" + o.resource.split("/")[0]) in variables.groupLists[i]' 'true'
mutant "the own group may be a shipped CRD"         '!g.startsWith("composition.krateo.io/") && ' ''
mutant "the resource shape is never refused"        '+ (!variables.resourceOk' '+ (false && !variables.resourceOk'
mutant "approved.resource may differ"               '
        && variables.new["approved.resource"] == variables.new["chart.resource"]' ''
mutant "a new resource is not a new submission"     '
        || variables.old["chart.resource"] != variables.new["chart.resource"]' ''
mutant "the approved shape is never refused"        '+ (!variables.appGateOk || !variables.appGroupsOk' '+ (false && !variables.appGateOk'
mutant "approved.gate may change alone"             'variables.appGateChanged && !variables.appChanged' 'false'
mutant "the approval need not carry the gate"       'variables.new["approved.gate"] == variables.new["chart.gate"] && variables.new["approved.groups"] == variables.new["chart.groups"]' 'true'
mutant "a gate change is not a new submission"      '|| variables.gateChanged' '|| false'
mutant "a delegated credential may approve"         ' && !("krateo:principal:delegated" in request.userInfo.groups)' ''
mutant "submittedBy may change alone"               'variables.old["approved.submittedBy"] != variables.new["approved.submittedBy"] && !variables.appChanged' 'false'
mutant "submittedBy may differ from chart.by"       ' && variables.new["approved.submittedBy"] != variables.new["chart.by"]' ' && false'
mutant "a reason may be shorter than 10"            '{10,500}' '{1,500}'
mutant "a reason may be longer than 500"            '{10,500}' '{10,900}'
mutant "a reason may hold a newline"                '[^\\x00-\\x1f\\x7f' '[^\\x0b-\\x1f\\x7f'
mutant "a reason may hold DEL"                      '\\x7f\\x{2028}\\x{2029}]{10,500}' '\\x{2028}\\x{2029}]{10,500}'
mutant "a reason may hold a line separator"         '\\x7f\\x{2028}\\x{2029}]{10,500}' '\\x7f\\x{2029}]{10,500}'
mutant "the submitter may reject"                   'variables.new["rejected.by"] == variables.new["chart.by"])' 'false)'
mutant "a non-approver may reject"                  '(!variables.isApprover || variables.new["rejected.by"] != variables.user' '(false || variables.new["rejected.by"] != variables.user'
mutant "rejected.by may be someone else"            '|| variables.new["rejected.by"] != variables.user ||' '|| false ||'
mutant "a rejection may be for another digest"      '&& variables.new["rejected.digest"] == variables.pin)' ')'
mutant "a rejection may be for another version"     'variables.new["rejected.version"] == variables.new["chart.version"] &&' ''
mutant "an approved digest may be rejected"         'variables.rejAdded && variables.new["approved.digest"] != ""' 'false'
mutant "a rejection may change in place"            'variables.rejChanged && !variables.rejAdded && !variables.rejRemoved' 'false'
mutant "a rejected digest may be approved"          'variables.appChanged && !variables.appMissing && variables.rejNew' 'false'
mutant "removing a rejection is not a new submission" 'variables.rejRemoved || ["chart.version"' '["chart.version"'
mutant "the same bytes again may change by and at alone" '!variables.isCreate && !variables.verChanged && variables.subChanged' 'false'
mutant "an approval may be removed while a rejection is added" 'variables.appChanged && variables.appMissing' 'false'
mutant "a submission need not be by its author"     '!variables.isCreate && variables.verChanged && variables.new["chart.by"] != variables.user' 'false'
mutant "a submission need not carry a new time"     '(variables.new["chart.at"] == "" || variables.new["chart.at"] == variables.old["chart.at"])' 'false'
mutant "a reserved group is never named"            'size(hit) > 0 ? hit[0] : ""' '""'
mutant "no suffix group is reserved"                '.exists(x, g.endsWith(x))' '.exists(x, false)'
mutant "no exact group is reserved"                 'names.filter(g, g in ' 'names.filter(g, false && g in '
mutant "every krateo.io group is reserved"          'names.filter(g, g in ' 'names.filter(g, g.endsWith(".krateo.io") || g in '
mutant "an approved version may change its digest"  '!variables.isCreate && variables.new["approved.version"] != "" && variables.new["chart.version"]' 'false && variables.new["chart.version"]'
mutant "a console's shape is not checked"           '["chart.console", "approved.console"].all(k, variables.new[k] == "" ||' '["chart.console", "approved.console"].all(k, true ||'
mutant "a console's level may be unknown"           '&& !(json.unmarshal(variables.new[k]).requiresAcr in variables.levelKeys))' '&& false)'
mutant "approved.console may change without an approval" 'variables.old["approved.console"] != variables.new["approved.console"]' 'false'
mutant "an approval need not carry the console"     'variables.new["approved.console"] == variables.new["chart.console"]' 'true'
declared="$(grep -cE '^mutant "' "$0")"
echo "shard $shard_i/$shard_n: $ran of $n mutants run, $bad survived"
[ "$n" = "$declared" ] || { echo "FAIL: $n mutants were reached but the file declares $declared"; exit 1; }
[ "$bad" = 0 ]
