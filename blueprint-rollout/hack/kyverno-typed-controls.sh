#!/usr/bin/env bash
# Controls for rule 18b (tests/kyverno/typed-values-cases.json): each mutant of the RENDERED record guard is one deliberate defect and the cases
# must fail on it. Needs the kyverno CLI on PATH. Mutations are literal replacements (hack/mutate.py); one that matches nothing is a failure.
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
helm template blueprint-rollout "$work/chart" --set 'reservedNames={openstack,snowplow}' --set valuesGuard.enabled=true --show-only templates/record-policy.yaml > "$work/record-typed-native.yaml"
inject "$work/record-typed-native.yaml" "$work/record-typed-previous.yaml"
run() { # <native> <previous> <dir>
  mkdir -p "$3/cases"
  python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/typed-values-cases.json" "$work/policy-native.yaml" "$work/policy-native.yaml" "$3/cases" "$1" "$2" > "$3/out.txt" 2>&1
}
run "$work/record-typed-native.yaml" "$work/record-typed-previous.yaml" "$work" || { echo "FAIL: the cases do not pass on the unmutated policy"; cat "$work/out.txt"; exit 1; }
n=0; bad=0
mutant() { # <name> <old> <new>
  local name="$1" d="$work/m$n"; n=$((n+1)); mkdir -p "$d"
  if ! python3 "$here/hack/mutate.py" "$work/record-typed-native.yaml" "$d/native.yaml" "$2" "$3"; then echo "FAIL  $name: the mutation does not apply"; bad=$((bad+1)); return; fi
  inject "$d/native.yaml" "$d/previous.yaml"
  if run "$d/native.yaml" "$d/previous.yaml" "$d"; then echo "FAIL  $name: SURVIVED (every case still passes)"; bad=$((bad+1)); else echo "ok    $name: killed"; fi
}
mutant "the rule never refuses"                     '!variables.appChanged || variables.appMissing ? true' 'true ? true'
mutant "a missing tested key matches anything"      '".tested-values-typed"]) : "none")' '".tested-values-typed"]) : (doc == "" ? "none" : hash.sha256(doc)))'
mutant "the hash is not of the bytes"               'hash.sha256(doc)' '"x"'
mutant "another blueprint's values are read"        '"blueprint-sandbox-values-" + variables.name' '"blueprint-sandbox-values-api"'
mutant "an empty document is a hash, not none"      'doc == "" ? "none" : hash.sha256(doc)' 'hash.sha256(doc)'
mutant "the violation never fires"                 '+ (variables.appChanged && !variables.appMissing && !variables.typedFresh' '+ (false && !variables.typedFresh'
echo "$n mutants, $bad survived"
[ "$bad" = 0 ]
