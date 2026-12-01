#!/usr/bin/env bash
# Every chart whose values.schema.json is closed (top-level additionalProperties: false) must declare
# a `global` property. chart-inspector and Helm inject the reserved `global` key at INSTALL time, so
# a closed schema without it validates in every offline check (values.yaml has no `global`) and then
# fails the real install with "additional properties 'global' not allowed".
# Two checks per closed schema: the declaration exists, and an install-shaped render that injects
# `global` validates.
set -euo pipefail
fail=0
while IFS= read -r -d '' schema; do
  dir=$(dirname "$schema")
  closed=$(jq -r '.additionalProperties == false' "$schema")
  [ "$closed" = "true" ] || continue
  if [ "$(jq -r '.properties | has("global")' "$schema")" != "true" ]; then
    echo "::error file=${schema}::closed values.schema.json does not declare 'global' (Helm/chart-inspector inject it at install)"
    fail=1; continue
  fi
  if ! helm template schema-global "$dir" --set global.injectedByInstall=true >/dev/null 2>/tmp/schema-global.err; then
    if grep -q "additional properties 'global'" /tmp/schema-global.err; then
      echo "::error file=${schema}::install-shaped render with an injected 'global' fails schema validation"
      fail=1
    fi
  fi
  echo "ok: ${dir}"
done < <(find . -type f -name values.schema.json -not -path '*/charts/*' -not -path './.git/*' -print0)
exit "$fail"
