#!/usr/bin/env bash
# Renders the chart with the blueprint rollout on and checks the child's composition reader (check-composition-reader.py),
# then plants two widenings (a watch verb, a Secrets resource) and requires each to fail.
# Run from the repository root with the CHART_VERSION placeholder already stamped (CI does that).
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
py="$(dirname "$0")/check-composition-reader.py"
helm template ci chart --set instanceName=ci --set childAdmin.username=ci-admin --set childAdmin.password=render-only-placeholder \
  --set childKrateo.blueprintRollout.enabled=true > "$tmp/ok.yaml"
python3 -I "$py" "$tmp/ok.yaml"
sed 's/verbs: \[get, list\]/verbs: [get, list, watch]/' "$tmp/ok.yaml" > "$tmp/watch.yaml"
sed 's/resources: \[compositiondefinitions\]/resources: [compositiondefinitions, secrets]/' "$tmp/ok.yaml" > "$tmp/secrets.yaml"
for f in watch secrets; do
  cmp -s "$tmp/ok.yaml" "$tmp/$f.yaml" && { echo "::error::the planted $f widening did not change the render"; exit 1; }
  if python3 -I "$py" "$tmp/$f.yaml" > /dev/null; then echo "::error::the planted $f widening passed"; exit 1; fi
  echo "ok: planted $f widening is refused"
done
