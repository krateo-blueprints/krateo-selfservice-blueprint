#!/usr/bin/env bash
# The blueprint contract's pod identity label takes the composition UID from global.compositionId with an empty default
# (docs/blueprint-contract.md, "Pod identity"). A `required` on that value stops the render that records a chart's images
# (it does not inject global.*), so the chart would fall out of the image lock. This refuses that form anywhere in the
# templates of this repository's charts, and proves the refusal with a planted file.
# Run from the repository root.
set -euo pipefail
pattern='required[^}]*composition(Id|Kind|Group)|composition(Id|Kind|Group)[^}]*\|[^}]*required'
scan() { grep -rnE --include='*.yaml' --include='*.tpl' --include='*.yml' "$pattern" "$@" || true; }
found="$(scan */templates)"
if [ -n "$found" ]; then
  echo "$found"
  echo "::error::global.compositionId must be read with | default \"\", never with required: see docs/blueprint-contract.md, Pod identity."
  exit 1
fi
# Control: the pattern finds the forms it is meant to refuse, and passes the right one.
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/c" && printf '%s\n' \
  'a: {{ required "x" .Values.global.compositionId }}' \
  'b: {{ .Values.global.compositionId | required "x" }}' \
  'c: {{ required "x" .Values.global.compositionKind }}' \
  'd: {{ .Values.global.compositionGroup | required "x" }}' > "$tmp/c/bad.yaml"
printf '%s\n' 'c: {{ .Values.global.compositionId | default "" | quote }}' 'd: {{ .Values.global.compositionKind | default "" | quote }}' > "$tmp/c/good.yaml"
[ "$(scan "$tmp/c/bad.yaml" | wc -l | tr -d ' ')" = 4 ] || { echo "::error::the control did not find all four planted required forms"; exit 1; }
[ -z "$(scan "$tmp/c/good.yaml")" ] || { echo "::error::the control refused the allowed form"; exit 1; }
echo "ok: no chart template requires global.compositionId, compositionKind or compositionGroup"
