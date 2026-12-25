#!/usr/bin/env bash
# Controls for the definition delete guard: each mutant of the RENDERED policy is one deliberate defect and the cases of
# hack/definition_guard_cases.py must fail on it. Mutations are literal replacements (hack/mutate.py); one that matches nothing is a failure.
# Needs helm and the kyverno CLI on PATH.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template blueprint-rollout "$work/chart" --set definitionGuard.enabled=true \
  --set 'definitionGuard.exemptUsers={system:serviceaccount:installer:installer-step}' --show-only templates/definition-guard.yaml > "$work/policy.yaml"
run() { # <policy> <dir>
  rm -rf "$2"; mkdir -p "$2"
  python3 "$here/hack/definition_guard_cases.py" "$1" "$2" > "$2.out" 2>&1
}
run "$work/policy.yaml" "$work/base" || { echo "FAIL: the cases do not pass on the unmutated policy"; cat "$work/base.out"; exit 1; }
n=0; bad=0
mutant() { # <name> <old> <new>
  local name="$1" f="$work/m$n.yaml"; n=$((n+1))
  if ! python3 "$here/hack/mutate.py" "$work/policy.yaml" "$f" "$2" "$3"; then echo "FAIL  $name: the mutation does not apply"; bad=$((bad+1)); return; fi
  if run "$f" "$work/m$n"; then echo "FAIL  $name: SURVIVED (every case still passes)"; bad=$((bad+1)); else echo "ok    $name: killed"; fi
}
mutant "another live definition is never looked for" 'size(variables.apps) == 0 || variables.successor' 'size(variables.apps) == 0'
mutant "a definition counts as its own successor"    'd.metadata.uid != oldObject.metadata.uid' 'true'
mutant "a definition being deleted is a successor"   '!has(d.metadata.deletionTimestamp)' 'true'
mutant "a remote definition is a successor"          'd.spec.deploy.targetRef.name != ""' 'false'
mutant "a definition of another kind is a successor" 'd.status.managed.kind == variables.kind' 'true'
mutant "the applications are selected by a wrong name" '"krateo.io/composition-definition-name": oldObject.metadata.name' '"krateo.io/composition-definition-name": "nobody"'
mutant "a definition that lost its kind is allowed"  '(!variables.identified && !variables.everBuilt)' 'true'
mutant "the orphan annotation is ignored"            '== "orphan"' '== "never"'
mutant "no account is exempt"                        '!(request.userInfo.username in' '!("nobody" in'
mutant "the count in the sentence is wrong"          'string(size(variables.apps))' '"0"'
mutant "the rule number is dropped"                  ' [rule 71]' ''
[ "$bad" = 0 ] || { echo "$bad mutant(s) not killed"; exit 1; }
echo "all $n mutants killed"
