#!/usr/bin/env bash
# Controls for the typed test values on a run (tests/kyverno/typed-cases.json): each mutant of a RENDERED policy is one deliberate defect and
# the cases must fail on it. Needs the kyverno CLI on PATH. Same method as hack/kyverno-values-controls.sh (literal replacements, hack/mutate.py).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
for t in run-policy reason-guard writeback-policy namespace-guard; do
  helm template blueprint-sandbox "$work/chart" --show-only "templates/$t.yaml" --set runner.mode=real \
    --set 'networkPolicy.apiServerCIDRs={192.0.2.1/32}' --set 'networkPolicy.egressDenyCIDRs={10.0.0.0/8}' \
    --set 'networkPolicy.dnsCIDRs={192.0.2.53/32}' -f "$here/ci/render-values.yaml" \
    --set networkPolicy.denyLoadBalancerAddresses=false --set valuesGuard.enabled=true --set valuesGuard.stepUpGroup=krateo:loa:2 > "$work/$t-typed.yaml"
done
old='        resources: [jobs/status]'
[ "$(grep -cxF "$old" "$work/writeback-policy-typed.yaml")" = 1 ] || { echo "FAIL: the typed write-back must have exactly one 'jobs/status' trigger line"; exit 1; }
while IFS= read -r line; do
  if [ "$line" = "$old" ]; then printf '%s\n' '        resources: [jobs]'; else printf '%s\n' "$line"; fi
done < "$work/writeback-policy-typed.yaml" > "$work/writeback-typed-cli.yaml"
run() { local d="$1"; mkdir -p "$d/cases"; python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/typed-cases.json" "$d" "$d/cases" > "$d/out.txt" 2>&1; }  # exit 0 all pass, 1 a case fails, 3 a kyverno call did not answer within its limit (no verdict)
run "$work" || { echo "FAIL: the cases do not pass on the unmutated policies"; cat "$work/out.txt"; exit 1; }
n=0; bad=0
mutant() { # <file> <name> <old> <new>
  local file="$1" name="$2" d="$work/m$n"; n=$((n+1)); mkdir -p "$d"
  cp "$work"/*-typed*.yaml "$d/"
  if ! python3 "$here/hack/mutate.py" "$work/$file" "$d/$file" "$3" "$4"; then echo "FAIL  $name: the mutation does not apply"; bad=$((bad+1)); return; fi
  rc=0; run "$d" || rc=$?
  if [ "$rc" = 0 ]; then echo "FAIL  $name: SURVIVED (every case still passes)"; bad=$((bad+1))
  elif [ "$rc" = 3 ]; then echo "FAIL  $name: no answer within the limit, not counted"; bad=$((bad+1))
  else echo "ok    $name: killed"; fi
}
mutant run-policy-typed.yaml "run: the hash is always none"            'hash.sha256(variables.typedDoc)' '"none"'
mutant run-policy-typed.yaml "run: another blueprint's values are read" '"blueprint-sandbox-values-" + variables.blueprint' '"blueprint-sandbox-values-api"'
mutant run-policy-typed.yaml "run: TYPED_VALUES always v1"             'variables.typedHash == "none" ? "" : "v1"' '"v1"'
mutant run-policy-typed.yaml "run: TYPED_VALUES never set"             'variables.typedHash == "none" ? "" : "v1"' '""'
mutant run-policy-typed.yaml "run: the bytes are never carried"      '"annotations": variables.typedHash == "none" ? dyn({}) : dyn({"krateo.io/sandbox-typed-values": variables.typedDoc})' '"annotations": dyn({})'
mutant run-policy-typed.yaml "run: the bytes are carried even when none" '"annotations": variables.typedHash == "none" ? dyn({}) :' '"annotations": false ? dyn({}) :'
mutant run-policy-typed.yaml "run: the runner reads another annotation" '"fieldPath": "metadata.annotations['"'"'krateo.io/sandbox-typed-values'"'"']"' '"fieldPath": "metadata.annotations['"'"'krateo.io/sandbox-typed-x'"'"']"'
mutant run-policy-typed.yaml "run: the bytes go through a literal env value" 'dyn({"name": "TYPED_VALUES_DOC", "valueFrom": dyn({"fieldRef": dyn({"fieldPath": "metadata.annotations['"'"'krateo.io/sandbox-typed-values'"'"']"})})})' 'dyn({"name": "TYPED_VALUES_DOC", "value": variables.typedDoc})'
mutant run-policy-typed.yaml "run: the namespace carries no stamp"     '"krateo.io/typed-values-sha256": variables.typedHash' '"krateo.io/typed-values-x": variables.typedHash'
mutant writeback-typed-cli.yaml "write-back: the runner's word is the typed hash" 'variables.runNamespace.?metadata.annotations[?"krateo.io/typed-values-sha256"]' 'variables.jobPods[0].?metadata.annotations[?"krateo.io/typed-values-sha256"]'
mutant writeback-typed-cli.yaml "write-back: a malformed chart hash is kept" 'h.matches("^(absent|[0-9a-f]{64})$") ? h : "absent")' 'true ? h : "absent")'
mutant writeback-typed-cli.yaml "write-back: a malformed stamp is kept"     'h.matches("^(none|[0-9a-f]{64})$") ? h : "none")' 'true ? h : "none")'
mutant writeback-typed-cli.yaml "write-back: typed key not written (non-contract patch)" 'variables.blueprint + ".tested-values-typed": variables.typedStamp,
                  variables.blueprint + ".tested-values-chart": variables.chartHash,
                  variables.blueprint + ".tested-digest": variables.digest
                }
              })' 'variables.blueprint + ".tested-digest": variables.digest
                }
              })'
# NOT covered here: that the chart hash is in the list of annotations a runner account may change (the narrowing validation needs a real UPDATE,
# and the CLI sets oldObject equal to the object): hack/kind-typed.sh proves it live.
mutant reason-guard-typed.yaml "reason: any chart hash value is accepted" 'variables.newChartHash == "" || variables.newChartHash == "absent" || variables.newChartHash.matches("^[0-9a-f]{64}$")' 'true'
mutant reason-guard-typed.yaml "reason: a change of the hash needs no own pod" ' && variables.newChartHash == variables.oldChartHash)' ')'
echo "$n mutants, $bad survived"
[ "$bad" = 0 ]
