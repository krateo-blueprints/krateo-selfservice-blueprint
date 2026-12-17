#!/usr/bin/env bash
# Runs the kyverno CLI cases (hack/kyverno_cases.py) against the policies AS RENDERED by this chart, with the kyverno CLI on PATH
# (CI pins v1.19.2). One case, one object, one user: the CLI evaluates a single request. The CRD is rendered too, so the policies
# compile against the real schema. See hack/kyverno_cases.py for what it covers and what only the live test (hack/kind-test.sh) can.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
mkdir "$work/rendered" "$work/cases"
for t in crd grant-guard binding-guard binding-policy event-policy stamp-policy expire-policy; do
  helm template break-glass "$work/chart" --show-only "templates/$t.yaml" > "$work/rendered/$t.yaml"
done
kv="$(kyverno version)"; echo "${kv%%$'\n'*}"
python3 "$here/hack/kyverno_cases.py" "$work/rendered" "$work/cases"
