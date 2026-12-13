#!/usr/bin/env bash
# chart/values.schema.json must survive CRD generation: no default under a CEL-forbidden property, no
# type/properties/items/additionalProperties inside a junctor branch. Planted controls must FAIL. Run from the repo root.
set -euo pipefail
py="$(dirname "$0")/check-schema-crd-safe.py"
schema=chart/values.schema.json
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

python3 -I "$py" "$schema"

# Control 1: the platformStatus default re-added must fail.
python3 -I - "$schema" "$tmp/c1.json" <<'P'
import json, sys
s = json.load(open(sys.argv[1]))
s["properties"]["childKrateo"]["properties"]["platformStatus"]["properties"]["enabled"]["default"] = True
json.dump(s, open(sys.argv[2], "w"))
P
# Control 2: a typed union inside anyOf must fail.
python3 -I - "$schema" "$tmp/c2.json" <<'P'
import json, sys
s = json.load(open(sys.argv[1]))
s["properties"]["childKrateo"]["properties"]["gatedActions"]["properties"]["entryValidationActions"]["anyOf"] = [{"type": "array"}, {"type": "null"}]
json.dump(s, open(sys.argv[2], "w"))
P
for c in c1 c2; do
  if python3 -I "$py" "$tmp/$c.json" >"$tmp/$c.out"; then
    echo "planted control $c was NOT detected"; cat "$tmp/$c.out"; exit 1
  fi
  echo "planted control $c failed as it should:"; sed 's/^/  /' "$tmp/$c.out"
done
