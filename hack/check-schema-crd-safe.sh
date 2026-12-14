#!/usr/bin/env bash
# chart/values.schema.json and child-platform-profile/values.schema.json must survive CRD generation: no default under a CEL-forbidden property, no
# type/properties/items/additionalProperties inside a junctor branch. Planted controls must FAIL. Run from the repo root.
set -euo pipefail
py="$(dirname "$0")/check-schema-crd-safe.py"
schema=chart/values.schema.json
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

python3 -I "$py" "$schema"
python3 -I "$py" child-platform-profile/values.schema.json

# Control 1: a property a `!has(self.X)` rule forbids, given a default, must fail. No rule of that shape is left in the shipped
# schemas (the platform-owned keys moved out of the composition), so the plant adds the rule and the default.
python3 -I - "$schema" "$tmp/c1.json" <<'P'
import json, sys
s = json.load(open(sys.argv[1]))
ck = s["properties"]["childKrateo"]
ck["x-kubernetes-validations"] = ck.get("x-kubernetes-validations", []) + [{"rule": "!has(self.vertexAI)", "message": "planted"}]
ck["properties"]["vertexAI"]["properties"]["enabled"]["default"] = True
json.dump(s, open(sys.argv[2], "w"))
P
# Control 2: a typed union inside anyOf must fail.
python3 -I - "$schema" "$tmp/c2.json" <<'P'
import json, sys
s = json.load(open(sys.argv[1]))
s["properties"]["childKrateo"]["properties"]["sleep"]["anyOf"] = [{"type": "object"}, {"type": "null"}]
json.dump(s, open(sys.argv[2], "w"))
P
for c in c1 c2; do
  if python3 -I "$py" "$tmp/$c.json" >"$tmp/$c.out"; then
    echo "planted control $c was NOT detected"; cat "$tmp/$c.out"; exit 1
  fi
  echo "planted control $c failed as it should:"; sed 's/^/  /' "$tmp/$c.out"
done
