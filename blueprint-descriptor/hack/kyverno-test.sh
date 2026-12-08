#!/usr/bin/env bash
# Runs the kyverno CLI cases (tests/kyverno/cases.json) against the policy AS RENDERED by this chart, with the
# kyverno CLI on PATH (CI pins v1.19.2). Each case is one ConfigMap and one expected outcome; a refusal also
# names the exact message. A planted violation must be refused, a valid descriptor must be admitted.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template blueprint-descriptor "$work/chart" --show-only templates/policy.yaml > "$work/policy.yaml"
# The policy reads the object only: no cluster lookup, so Kyverno's controllers need no grant for it.
if grep -qE 'resource\.(Get|List)|apiCall|http\.' "$work/policy.yaml"; then echo "FAIL: the descriptor policy must not read from the cluster"; exit 1; fi
# The same policy with Deny, to prove the switch changes the action and nothing else.
helm template blueprint-descriptor "$work/chart" --set 'validationActions={Deny}' --show-only templates/policy.yaml > "$work/policy-deny.yaml"
[ "$(diff "$work/policy.yaml" "$work/policy-deny.yaml" | grep -c '^[<>]')" = 4 ] || { echo "FAIL: Deny must change validationActions and failurePolicy only"; exit 1; }
# Not `kyverno version | head -1` (SIGPIPE under pipefail): read all of it, print the first line.
kv="$(kyverno version)"; echo "${kv%%$'\n'*}"
python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/cases.json" "$work/policy.yaml" "$work/cases"
