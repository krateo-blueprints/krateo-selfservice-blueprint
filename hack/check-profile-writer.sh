#!/usr/bin/env bash
# The platform's profile as child-platform-profile writes it: never empty, and every text comes out as it went in or the render stops.
# A unit test cannot take a key away nor hold these characters. Usage: hack/check-profile-writer.sh [--self-test]
# (repository root; needs helm and PyYAML). --self-test: with a plain toYaml and without the refusal, the same rows are red.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"; cd "$root"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R child-platform-profile "$work/p"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/p/Chart.yaml"; rm -f "$work/p/Chart.yaml.bak"
if [ "${1:-}" = --self-test ]; then
  python3 -I - "$work/p/templates/profile.yaml" <<'P'
import sys
t = open(sys.argv[1]).read(); n = t.replace('include "child-platform-profile.yaml" $spec', "toYaml $spec").replace("if not $spec", "if false")
assert n.count("toYaml $spec") == 1 and n.count("if false") == 1; open(sys.argv[1], "w").write(n)
P
fi
red=0; ok() { echo "PASS  $*"; }; bad() { echo "FAIL  $*"; red=$((red + 1)); }
helm template ci "$work/p" > "$work/out.yaml" || { echo "FAIL  the defaults do not render"; exit 1; }
keys=$(python3 -I -c 'import sys,yaml; print(",".join(k + "=null" for k in yaml.safe_load(open(sys.argv[1])) if k != "global"))' "$work/p/values.yaml")
if helm template ci "$work/p" --set "$keys" > "$work/out.yaml" 2> "$work/err"; then bad "a profile without any setting is written"
elif grep -q "the profile would be empty" "$work/err"; then ok "a profile without any setting is refused"; else bad "a profile without any setting: refused for another reason: $(tail -2 "$work/err")"; fi
if helm template ci "$work/p" --set "${keys%,*}" > /dev/null 2> "$work/err"; then ok "a profile with one setting is written"; else bad "a profile with one setting: $(tail -2 "$work/err")"; fi
for code in 0041 007F 0080 0085 2028 2029 FEFF FFFE FFFF; do
  python3 -I -c 'import json,sys; json.dump({"vcluster": {"telemetry": {"note": "a" + chr(int(sys.argv[1], 16)) + "b"}}}, open(sys.argv[2], "w"))' "$code" "$work/v.json"
  if helm template ci "$work/p" -f "$work/v.json" > "$work/out.yaml" 2> "$work/err"; then
    if python3 -I - "$code" "$work/out.yaml" 2> /dev/null <<'P'
import sys, yaml
d = [x for x in yaml.safe_load_all(open(sys.argv[2], encoding="utf-8")) if x]
sys.exit(0 if len(d) == 1 and d[0]["spec"]["vcluster"]["telemetry"]["note"] == "a" + chr(int(sys.argv[1], 16)) + "b" else 1)
P
    then ok "U+$code comes out as it went in"; else bad "U+$code is written differently"; fi
  elif grep -q "cannot be written into the profile" "$work/err"; then ok "U+$code: the profile is not written"; else bad "U+$code: refused for another reason: $(tail -2 "$work/err")"; fi
done
if [ "${1:-}" = --self-test ]; then
  if [ "$red" -ge 2 ]; then echo "PASS  self-test: $red rows are red without the two checks"; exit 0; fi; echo "FAIL  self-test: only $red red"; exit 1
fi
[ "$red" = 0 ]
