#!/usr/bin/env bash
# The child's componentValues.gatedActions node, rendered in several shapes, against the node the installer's main
# declares (chart/values.schema.json, public). The pinned installer may predate the node, so this is the check that
# the entries are valid for the installer that will carry them: per-entry validationActions included, with the
# global one absent. Planted controls must fail. Run from the repository root after the CHART_VERSION stamp.
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
curl -fsSL https://raw.githubusercontent.com/krateo-platformops/installer/main/chart/values.schema.json -o "$tmp/schema.json"
. "$(dirname "$0")/lib-profile.sh"
# gatedActions is platform-wide: it is set in the ChildPlatformProfile, the render reads it from there.
base=(--set instanceName=ci --set childAdmin.username=ci-admin --set childAdmin.password=render-only-placeholder)
on=(--set childKrateo.gatedActions.enabled=true)
profile_chart "$tmp/audit" "${on[@]}";  helm template ci "$tmp/audit" "${base[@]}" > "$tmp/audit.yaml"
profile_chart "$tmp/deny" "${on[@]}" --set 'childKrateo.gatedActions.entryValidationActions={Deny}';  helm template ci "$tmp/deny" "${base[@]}" > "$tmp/deny.yaml"
profile_chart "$tmp/flip" "${on[@]}" --set 'childKrateo.gatedActions.entryValidationActions=null'; helm template ci "$tmp/flip" "${base[@]}" > "$tmp/flip.yaml"
python3 -I "$(dirname "$0")/check-child-gated-actions-schema.py" "$tmp/schema.json" "$tmp/audit.yaml" "$tmp/deny.yaml" "$tmp/flip.yaml"
