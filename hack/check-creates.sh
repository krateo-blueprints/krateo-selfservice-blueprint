#!/usr/bin/env bash
# PUBLISHING.md rule 20: chart/Chart.yaml's krateo.io/creates equals the render. The chart's defaults render nothing (instanceName has no
# default), so the render is the one with every optional input set: chart/render-values.yaml.
#
# Usage: hack/check-creates.sh        (run from anywhere; needs helm and python3 with PyYAML)
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$root/chart" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' "$work/chart/Chart.yaml"; rm -f "$work/chart/Chart.yaml.bak"
python3 -I "$root/hack/check_creates.py" --self-test
helm template check "$work/chart" -f "$work/chart/render-values.yaml" > "$work/render.yaml"
python3 -I "$root/hack/check_creates.py" "$work/chart/Chart.yaml" "$work/render.yaml"
# planted control: one more object in the render is a red check, on the real render and the real Chart.yaml
{ cat "$work/render.yaml"; printf -- '---\napiVersion: v1\nkind: ConfigMap\nmetadata: {name: planted}\n'; } > "$work/planted.yaml"
if python3 -I "$root/hack/check_creates.py" "$work/chart/Chart.yaml" "$work/planted.yaml" > "$work/planted.out" 2>&1; then
  echo "the check did not see a planted extra object"; exit 1
fi
grep -q 'count differs for core/ConfigMap\|rendered, not declared: core/ConfigMap\|count differs for core/ConfigMap' "$work/planted.out" && echo "planted control: an extra object in the render is red" || { cat "$work/planted.out"; echo "the planted object was refused for another reason"; exit 1; }
