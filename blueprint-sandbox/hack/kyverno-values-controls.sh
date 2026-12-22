#!/usr/bin/env bash
# Controls for the typed-values guard's CLI cases (tests/kyverno/values-cases.json): each mutant of the RENDERED policy is one
# deliberate defect, and the cases must fail on it. A mutant that survives means no case watches that line. Run with the kyverno CLI
# on PATH, from anywhere. A mutation that changes nothing is itself a failure (the pattern drifted from the policy).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template blueprint-sandbox "$work/chart" --show-only templates/values-guard.yaml --set valuesGuard.enabled=true \
  --set valuesGuard.stepUpGroup=krateo:loa:2 > "$work/values-guard.yaml"
run() { # <dir> -> exit status of the cases against the policy in <dir>
  local d="$1"; mkdir -p "$d/cases"
  python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/values-cases.json" "$d" "$d/cases" > "$d/out.txt" 2>&1 || return 1
}
run "$work" || { echo "FAIL: the cases do not pass on the unmutated policy"; cat "$work/out.txt"; exit 1; }
n=0; bad=0
mutant() { # <name> <sed expression>
  local name="$1" expr="$2" d="$work/m$n"; n=$((n+1)); mkdir -p "$d"
  sed -e "$expr" "$work/values-guard.yaml" > "$d/values-guard.yaml"
  if cmp -s "$work/values-guard.yaml" "$d/values-guard.yaml"; then echo "FAIL  $name: the mutation changed nothing"; bad=$((bad+1)); return; fi
  if run "$d"; then echo "FAIL  $name: SURVIVED (every case still passes)"; bad=$((bad+1)); else echo "ok    $name: killed"; fi
}
mutant "limit 4800 -> 4801"            's/size(bytes(variables.doc)) > 4800/size(bytes(variables.doc)) > 4801/'
mutant "limit 4800 -> 4799"            's/size(bytes(variables.doc)) > 4800/size(bytes(variables.doc)) > 4799/'
mutant "bytes counted as characters"   's/size(bytes(variables.doc)) > 4800/size(variables.doc) > 4800/'
mutant "depth never refused"           's/variables.lv17.exists(e, type(e.v) == map || type(e.v) == list)/false/'
mutant "step-up never asked"           's/!variables.hasStepUp/false/'
mutant "not-approver never asked"      's/: !variables.isApprover/: false/'
mutant "no-record never asked"         's/: variables.record == null/: false/'
mutant "shape never asked"             's/: !variables.shapeOk/: false/'
mutant "stamps never checked"          's/: !variables.stampsOk/: false/'
mutant "create-name never refused"     's/variables.isCreate \&\& variables.isApprover \&\& //'
mutant "record prefix refused too"     's/ \&\& !object.metadata.name.startsWith("blueprint-record-")//'
mutant "name pattern dropped"          's/variables.bp.matches(\(.*\)) \&\& size(variables.bp) <= 50/true/'
mutant "50-char cap -> 51"             's/size(variables.bp) <= 50/size(variables.bp) <= 51/'
mutant "not-a-map accepted"            's/: variables.notAMap/: false/'
echo "$n mutants, $bad survived"
[ "$bad" = 0 ]
