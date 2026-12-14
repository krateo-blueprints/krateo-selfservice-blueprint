#!/usr/bin/env bash
# Root-schema rules for every chart's values.schema.json:
#  1. A closed root (top-level additionalProperties: false) must declare a `global` property. chart-inspector and Helm
#     inject the reserved `global` key at INSTALL time, so a closed schema without it validates in every offline check
#     (values.yaml has no `global`) and then fails the real install with "additional properties 'global' not allowed".
#     Two checks per closed schema: the declaration exists, and an install-shaped render that injects `global` validates.
#  2. Every key in a root `required` must be declared in root `properties`: the installer's gate refuses an undeclared
#     required key, because it wedges the umbrella render.
# (That every chart HAS a values.schema.json is hack/check-package-contents.sh.)
#
# Usage: hack/schema-global-check.sh [--self-test]     (run from the repository root; needs helm and jq)
#   --self-test  plants a closed root without `global` and a root `required` naming an undeclared key, and requires each
#                to be refused; the clean planted schema must pass (so a refusal is not an artefact of a broken run).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
if [ "${1:-}" = "--self-test" ]; then
  plant="$(mktemp -d)"; trap 'rm -rf "$plant"' EXIT
  mkdir -p "$plant/c/templates"
  printf 'apiVersion: v2\nname: c\nversion: 0.0.1\n' > "$plant/c/Chart.yaml"
  run() { (cd "$plant" && bash "$here/schema-global-check.sh" 2>&1); }
  expect_refused() { # <schema json> <message fragment> <label>
    echo "$1" > "$plant/c/values.schema.json"
    if out="$(run)"; then echo "::error::self-test: $3 was accepted"; exit 1; fi
    grep -q "$2" <<< "$out" || { echo "::error::self-test: $3 refused for another reason"; echo "$out"; exit 1; }
  }
  echo '{"type":"object","additionalProperties":false,"required":["a"],"properties":{"global":{"type":"object"},"a":{"type":"string"}}}' > "$plant/c/values.schema.json"
  run >/dev/null || { echo "::error::self-test: the clean planted schema was refused"; run; exit 1; }
  expect_refused '{"type":"object","additionalProperties":false,"properties":{}}' "does not declare 'global'" "a closed root without global"
  expect_refused '{"type":"object","required":["ghost"],"properties":{"a":{"type":"string"}}}' "required key" "a root required naming an undeclared key"
  echo "self-test ok: closed root without global and undeclared root required are refused, a clean schema passes"
  exit 0
fi
fail=0
while IFS= read -r -d '' schema; do
  dir=$(dirname "$schema")
  missing=$(jq -r '((.required // []) - ((.properties // {}) | keys)) | join(",")' "$schema")
  if [ -n "$missing" ]; then
    echo "::error file=${schema}::root required key(s) not declared in root properties: ${missing} (the installer's gate refuses it: it wedges the umbrella render)"
    fail=1
  fi
  closed=$(jq -r '.additionalProperties == false' "$schema")
  [ "$closed" = "true" ] || { echo "ok: ${dir}"; continue; }
  if [ "$(jq -r '.properties | has("global")' "$schema")" != "true" ]; then
    echo "::error file=${schema}::closed values.schema.json does not declare 'global' (Helm/chart-inspector inject it at install)"
    fail=1; continue
  fi
  err="$(mktemp)"
  if ! helm template schema-global "$dir" --set global.injectedByInstall=true >/dev/null 2>"$err"; then
    if grep -q "additional properties 'global'" "$err"; then
      echo "::error file=${schema}::install-shaped render with an injected 'global' fails schema validation"
      fail=1
    fi
  fi
  rm -f "$err"
  echo "ok: ${dir}"
done < <(find . -type f -name values.schema.json -not -path '*/charts/*' -not -path './.git/*' -print0)
exit "$fail"
