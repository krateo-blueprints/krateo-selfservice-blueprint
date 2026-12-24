#!/usr/bin/env bash
# Controls for the rule number every refusal of the record guard ends with (" [rule 18b]"): each mutant of the RENDERED record guard is one
# deliberate defect and the refusal cases (every case named i1-fail-* or s1-fail-*, each of which asserts its whole message) must fail on it. Needs the kyverno CLI on PATH. Mutations are literal replacements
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
python3 - "$here/tests/kyverno/cases.json" "$work/number-cases.json" <<'PY'
import json, sys
spec = json.load(open(sys.argv[1]))
spec["cases"] = [c for c in spec["cases"] if c["name"].startswith(("i1-fail-", "s1-fail-"))]
assert len(spec["cases"]) > 20, len(spec["cases"])
json.dump(spec, open(sys.argv[2], "w"))
PY
run() { # <native> <previous> <dir>
  mkdir -p "$3/cases"
  python3 "$here/hack/kyverno_cases.py" "$work/number-cases.json" "$work/policy-native.yaml" "$work/policy-native.yaml" "$3/cases" "$1" "$2" > "$3/out.txt" 2>&1
}
run "$work/record-native.yaml" "$work/record-previous.yaml" "$work" || { echo "FAIL: the refusal cases do not pass on the unmutated policy"; cat "$work/out.txt"; exit 1; }
n=0; bad=0
mutant() { # <name> <old> <new>
  local name="$1" d="$work/m$n"; n=$((n+1)); mkdir -p "$d"
  if ! python3 "$here/hack/mutate.py" "$work/record-native.yaml" "$d/native.yaml" "$2" "$3"; then echo "FAIL  $name: the mutation does not apply"; bad=$((bad+1)); return; fi
  inject "$d/native.yaml" "$d/previous.yaml"
  if run "$d/native.yaml" "$d/previous.yaml" "$d"; then echo "FAIL  $name: SURVIVED (every case still passes)"; bad=$((bad+1)); else echo "ok    $name: killed"; fi
}
mutant "the number is missing"                      ' + " [rule " + variables.violations[0].split("\u0001", 2)[0] + "]"' ''
mutant "the number is the same for every rule"      '+ variables.violations[0].split("\u0001", 2)[0] + "]"' '+ "1]"'
mutant "the number is not separated from the text"  ' + " [rule "' '+ "[rule "'
echo "$n mutants, $bad survived"
[ "$bad" = 0 ]
