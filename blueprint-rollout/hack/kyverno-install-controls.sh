#!/usr/bin/env bash
# Controls for the install rules (52 to 61) of the record guard (tests/kyverno/cases.json, the cases named i1-*): each mutant of the RENDERED
# record guard is one deliberate defect and the i1 cases must fail on it. Needs the kyverno CLI on PATH. Mutations are literal replacements
# (hack/mutate.py); one that matches nothing is a failure.
set -euo pipefail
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
python3 - "$here/tests/kyverno/cases.json" "$work/i1-cases.json" <<'PY'
import json, sys
spec = json.load(open(sys.argv[1]))
spec["cases"] = [c for c in spec["cases"] if c["name"].startswith("i1-")]
assert len(spec["cases"]) > 30, len(spec["cases"])
json.dump(spec, open(sys.argv[2], "w"))
PY
run() { # <native> <previous> <dir>
  mkdir -p "$3/cases"
  python3 "$here/hack/kyverno_cases.py" "$work/i1-cases.json" "$work/policy-native.yaml" "$work/policy-native.yaml" "$3/cases" "$1" "$2" > "$3/out.txt" 2>&1
}
run "$work/record-native.yaml" "$work/record-previous.yaml" "$work" || { echo "FAIL: the i1 cases do not pass on the unmutated policy"; cat "$work/out.txt"; exit 1; }
n=0; bad=0
mutant() { # <name> <old> <new>
  local name="$1" d="$work/m$n"; n=$((n+1)); mkdir -p "$d"
  if ! python3 "$here/hack/mutate.py" "$work/record-native.yaml" "$d/native.yaml" "$2" "$3"; then echo "FAIL  $name: the mutation does not apply"; bad=$((bad+1)); return; fi
  inject "$d/native.yaml" "$d/previous.yaml"
  if run "$d/native.yaml" "$d/previous.yaml" "$d"; then echo "FAIL  $name: SURVIVED (every case still passes)"; bad=$((bad+1)); else echo "ok    $name: killed"; fi
}
mutant "rule 52 is never enforced"          '? ["52\u0001' '&& false ? ["52\u0001'
mutant "rule 53 is never enforced"          '? ["53\u0001' '&& false ? ["53\u0001'
mutant "rule 54 is never enforced"          '? ["54\u0001' '&& false ? ["54\u0001'
mutant "rule 55 is never enforced"          '? ["55\u0001' '&& false ? ["55\u0001'
mutant "rule 56 is never enforced"          '? ["56\u0001' '&& false ? ["56\u0001'
mutant "rule 57 is never enforced"          '? ["57\u0001' '&& false ? ["57\u0001'
mutant "rule 58 is never enforced"          '? ["58\u0001' '&& false ? ["58\u0001'
mutant "rule 59 is never enforced"          '? ["59\u0001' '&& false ? ["59\u0001'
mutant "rule 60 is never enforced"          '? ["60\u0001' '&& false ? ["60\u0001'
mutant "rule 61 is never enforced"          '? ["61\u0001' '&& false ? ["61\u0001'
mutant "targets may be unsorted"                    'variables.newTargets[i - 1] < t' 'true'
mutant "a target list may be longer than 64"        'size(variables.newTargets) <= 64' 'size(variables.newTargets) <= 640'
mutant "removing a target needs no other person"    ' || variables.targetsRemoved' ''
mutant "removing the keys needs no other person"    'variables.insRemoved || variables.new["install.state"] == "removed"' 'variables.new["install.state"] == "removed"'
mutant "none to a list is not a removal"            '(variables.old["install.targets"] == "" && variables.new["install.targets"] != "")' 'false'
mutant "Automatic may be kept when made present"    '|| (variables.insNew && variables.insTransition && variables.new["install.upgradePolicy"] == "Automatic")' ''
mutant "a list to none is a removal"                '(variables.new["install.targets"] != "" && variables.oldTargets.exists' '(variables.oldTargets.exists'
mutant "removed needs no other person"              ' || variables.new["install.state"] == "removed"' ''
mutant "Automatic may come with present"            'variables.old["install.state"] != "present" || variables.old["install.presentBy"] == variables.user' 'variables.old["install.presentBy"] == variables.user'
mutant "Automatic needs no other person"           'variables.old["install.state"] != "present" || variables.old["install.presentBy"] == variables.user' 'variables.old["install.state"] != "present"'
mutant "a present after removed is not a transition" 'variables.new["install.state"] == "present" && variables.old["install.state"] != "present"' 'variables.new["install.state"] == "present" && variables.old["install.state"] == ""'
mutant "presentBy may be someone else"             'variables.new["install.presentBy"] != variables.user || variables.new["install.presentAt"] == variables.old["install.presentAt"]' 'variables.new["install.presentAt"] == variables.old["install.presentAt"]'
mutant "presentAt may be unchanged on a transition" ' || variables.new["install.presentAt"] == variables.old["install.presentAt"]' ''
mutant "by may be someone else"                     'variables.new["install.by"] != variables.user || ' ''
mutant "at may be unchanged"                        ' || variables.new["install.at"] == variables.old["install.at"])' ')'
mutant "any state value is accepted"                'variables.new["install.state"] in ["present", "removed"]' 'true'
mutant "any upgrade policy is accepted"             'variables.new["install.upgradePolicy"] in ["", "Manual", "Automatic"]' 'true'
mutant "the refused accounts are not read"          'exists(u, u == variables.user)' 'exists(u, false)'
mutant "a delegated credential may write install.*" 'variables.insChanged && !variables.isApprover' 'variables.insChanged && false'
echo "$n mutants, $bad survived"
[ "$bad" = 0 ]
