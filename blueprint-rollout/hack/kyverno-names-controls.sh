#!/usr/bin/env bash
# Control for the change detection of the rollout guard (policy.yaml, variable `names`): a key is CHANGED when it is absent from the old
# data or its value differs, and REMOVED when it is absent from the new data (presence, never a stand-in value). The cases named names-*
# add a key whose value is exactly the character U+0001; the mutant puts the stand-in back (a missing key read as U+0001), under which such a
# key looks unchanged and no rule judges it. The names-* cases must pass on the real policy and fail on the mutant. Needs helm, python3 and the kyverno CLI.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template blueprint-rollout "$work/chart" --show-only templates/policy.yaml > "$work/native.yaml"
helm template blueprint-rollout "$work/chart" --set 'reservedNames={openstack,snowplow}' --show-only templates/record-policy.yaml > "$work/record.yaml"
old='      expression: "oldObject"'
ns="$(helm show values "$work/chart" | sed -n '/^config:/,/^$/p' | sed -n 's/^  namespace: //p')"
new="      expression: 'dyn(resource.Get(\"v1\", \"configmaps\", \"${ns}\", \"blueprint-rollout-previous\"))'"
inject() { # <in> <out>
  [ "$(grep -cxF "$old" "$1")" = 1 ] || { echo "FAIL: the policy must have exactly one 'previous' expression"; exit 1; }
  while IFS= read -r line; do
    if [ "$line" = "$old" ]; then printf '%s\n' "$new"; else printf '%s\n' "$line"; fi
  done < "$1" > "$2"
}
python3 - "$here/tests/kyverno/cases.json" "$work/names-cases.json" <<'PY'
import json, sys
spec = json.load(open(sys.argv[1]))
spec["cases"] = [c for c in spec["cases"] if c["name"].startswith("names-")]
assert len(spec["cases"]) == 6, len(spec["cases"])
json.dump(spec, open(sys.argv[2], "w"))
PY
run() { # <native> <dir>
  mkdir -p "$2/cases"; inject "$1" "$2/previous.yaml"
  python3 "$here/hack/kyverno_cases.py" "$work/names-cases.json" "$1" "$2/previous.yaml" "$2/cases" "$work/record.yaml" "$work/record.yaml" > "$2/out.txt" 2>&1
}
run "$work/native.yaml" "$work/real" || { echo "FAIL: the names-* cases do not pass on the real policy"; cat "$work/real/out.txt"; exit 1; }
echo "ok    the names-* cases pass on the real policy"
mkdir -p "$work/m1"
python3 "$here/hack/mutate.py" "$work/native.yaml" "$work/m1/native.yaml" '!od[?k].hasValue() || nd[k] != od[k]' 'nd[k] != od[?k].orValue("\u0001")' || { echo "FAIL: the mutation does not apply"; exit 1; }
if run "$work/m1/native.yaml" "$work/m1"; then echo "FAIL  stand-in mutant SURVIVED (every names-* case still passes)"; exit 1; fi
echo "ok    stand-in mutant: killed ($(grep -c '^FAIL' "$work/m1/out.txt") of 6 cases fail)"
