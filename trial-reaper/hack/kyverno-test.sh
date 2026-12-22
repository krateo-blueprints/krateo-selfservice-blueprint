#!/usr/bin/env bash
# Runs the kyverno CLI cases (tests/kyverno/cases.json) against the re-login policy AS RENDERED by this chart,
# with the kyverno CLI on PATH (CI pins v1.19.2).
#
# The CLI sets oldObject equal to the object on UPDATE, so "the stored Secret had another certificate" cannot be
# expressed. The policy reads the stored Secret through ONE variable, `previous` (expression: "oldObject"). For UPDATE
# cases the second render below replaces that single line with a read of a mocked Secret carrying the case's old
# data; every other line, all the rules, is the chart's own. CREATE cases run against the unmodified render.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template trial-reaper "$work/chart" -f "$work/chart/ci/render-values.yaml" --show-only templates/relogin-policy.yaml > "$work/policy-native.yaml"
old='      expression: "oldObject"'
[ "$(grep -cxF "$old" "$work/policy-native.yaml")" = 1 ] || { echo "FAIL: the policy must have exactly one 'previous' expression"; exit 1; }
new="      expression: 'dyn(resource.Get(\"v1\", \"secrets\", \"krateo-system\", \"previous\"))'"
while IFS= read -r line; do
  if [ "$line" = "$old" ]; then printf '%s\n' "$new"; else printf '%s\n' "$line"; fi
done < "$work/policy-native.yaml" > "$work/policy-previous.yaml"
[ "$(diff "$work/policy-native.yaml" "$work/policy-previous.yaml" | grep -c '^>')" = 1 ] || { echo "FAIL: the injected policy differs from the render by more than one line"; exit 1; }
kv="$(kyverno version)"; echo "${kv%%$'\n'*}"
mkdir "$work/cases"
python3 -I "$here/hack/kyverno_cases.py" "$here/tests/kyverno/cases.json" "$work/policy-native.yaml" "$work/policy-previous.yaml" "$work/cases"
