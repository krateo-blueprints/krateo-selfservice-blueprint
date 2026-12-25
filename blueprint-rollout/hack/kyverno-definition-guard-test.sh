#!/usr/bin/env bash
# The kyverno CLI cases of the definition delete guard (hack/definition_guard_cases.py) against the policy AS RENDERED with the guard on.
# Needs helm and the kyverno CLI on PATH (CI pins v1.19.2).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template blueprint-rollout "$work/chart" --set definitionGuard.enabled=true \
  --set 'definitionGuard.exemptUsers={system:serviceaccount:installer:installer-step}' --show-only templates/definition-guard.yaml > "$work/policy.yaml"
kv="$(kyverno version)"; echo "${kv%%$'\n'*}"
mkdir "$work/cases"
python3 "$here/hack/definition_guard_cases.py" "$work/policy.yaml" "$work/cases"
