#!/usr/bin/env bash
# The child's componentValues.gatedActions node, rendered in several shapes, against the node the installer's main
# declares (chart/values.schema.json, public). The pinned installer may predate the node, so this is the check that
# the entries are valid for the installer that will carry them: the global and the per-entry validationActions included. Planted controls must fail. The off render must be the explicit {enabled: false}. Run from the repository root after the CHART_VERSION stamp.
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 https://raw.githubusercontent.com/krateo-platformops/installer/main/chart/values.schema.json -o "$tmp/schema.json"
. "$(dirname "$0")/lib-profile.sh"
# gatedActions is platform-wide: it is set in the ChildPlatformProfile, the render reads it from there.
base=(--set instanceName=ci --set childAdmin.username=ci-admin)
on=(--set childKrateo.gatedActions.enabled=true)
profile_chart "$tmp/default" "${on[@]}"; helm template ci "$tmp/default" "${base[@]}" > "$tmp/default.yaml"
profile_chart "$tmp/noglobal" "${on[@]}" --set 'childKrateo.gatedActions.validationActions=null'; helm template ci "$tmp/noglobal" "${base[@]}" > "$tmp/noglobal.yaml"
# Off must render the explicit node {enabled: false}: the installer merge-patches componentValues, so nothing would leave an existing child on.
profile_chart "$tmp/off" --set childKrateo.gatedActions.enabled=false; helm template ci "$tmp/off" "${base[@]}" > "$tmp/off.yaml"
python3 -I "$(dirname "$0")/check-child-gated-actions-schema.py" "$tmp/schema.json" "$tmp/default.yaml" "$tmp/noglobal.yaml" "$tmp/off.yaml"
