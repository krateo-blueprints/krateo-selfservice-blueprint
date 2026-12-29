#!/usr/bin/env bash
# Text fields are checked before the platform is built. Characters a unit test cannot express are rendered here with helm template:
# once in a field of the order, where the schema refuses them, and once in a value of the profile, where the render stops or the
# value comes out as it went in. Usage: hack/check-text-fields.sh [--self-test]   (repository root; needs helm and PyYAML)
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"; cd "$root"
. hack/lib-profile.sh
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
rm -rf "$work/chart-src"; cp -R chart "$work/chart-src"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart-src/Chart.yaml"; rm -f "$work/chart-src/Chart.yaml.bak"
stub() { rm -rf "$work/$1"; cp -R "$work/chart-src" "$work/$1"; shift; bash hack/profile-shim.sh "$@"; }
render() { helm template ci "$1" --set instanceName=ci --set childAdmin.username=ci-admin --set renderPreview=true "${@:2}"; }
stub plain "$work/plain"
if [ "${1:-}" = --self-test ]; then
  python3 -I - "$work/plain/values.schema.json" <<'P'
import json, sys
s = json.load(open(sys.argv[1])); del s["properties"]["childAdmin"]["properties"]["displayName"]["pattern"]; json.dump(s, open(sys.argv[1], "w"))
P
fi
render "$work/plain" >/dev/null || { echo "FAIL  the order without any of the characters does not render"; exit 1; }
red=0
for code in 007F 0080 0085 2028 2029 FEFF FFFE; do
  python3 -I - "$code" "$work" <<'P'
import json, sys
c, w = chr(int(sys.argv[1], 16)), sys.argv[2]
json.dump({"childAdmin": {"displayName": "a" + c + "b"}}, open(w + "/field.json", "w"))
json.dump({"childKrateo": {"sleep": {"auto": {"exclude": {"selector": {"labels": {"a" + c + "b": "v"}}}}}}}, open(w + "/label.json", "w"))
P
  cases="field:displayName label:propertyName"
  [ "$code" = FFFE ] && cases=""  # the generator of the definition cannot carry this one in a pattern; the render stops it below
  for case in $cases; do
    if render "$work/plain" -f "$work/${case%:*}.json" >/dev/null 2>"$work/err"; then echo "FAIL  U+$code in a ${case%:*} of the order renders"; red=1
    elif ! grep -q "values don't meet the specifications" "$work/err" || ! grep -q "${case#*:}" "$work/err"; then echo "FAIL  U+$code in a ${case%:*}: refused, but not by the schema"; tail -3 "$work/err"; red=1
    else echo "PASS  U+$code in a ${case%:*} of the order: refused by the schema"; fi
  done
  # written into the stubbed profile itself: the profile chart would not carry every one of these characters through
  stub profiled "$work/profiled"
  python3 -I - "$code" "$work/profiled/profile-stub.json" <<'P'
import json, sys
s = json.load(open(sys.argv[2]))
s["spec"]["vcluster"].setdefault("telemetry", {})["note"] = "a" + chr(int(sys.argv[1], 16)) + "b"
json.dump(s, open(sys.argv[2], "w"))
P
  if render "$work/profiled" >"$work/out.yaml" 2>"$work/err"; then
    case "$code" in
      007F|0080|0085|FFFE) echo "FAIL  U+$code in a profile value renders"; red=1 ;;
      *) if python3 -I - "$code" "$work/out.yaml" <<'P'
import sys, yaml
want = "a" + chr(int(sys.argv[1], 16)) + "b"
docs = [d for d in yaml.safe_load_all(open(sys.argv[2], encoding="utf-8")) if d and d.get("kind") == "Vcluster"]
sys.exit(0 if len(docs) == 1 and docs[0]["spec"].get("telemetry", {}).get("note") == want else 1)
P
         then echo "PASS  U+$code in a profile value: comes out as it went in"; else echo "FAIL  U+$code in a profile value: rendered differently"; red=1; fi ;;
    esac
  elif grep -q "cannot be written into the platform objects" "$work/err"; then echo "PASS  U+$code in a profile value: the render stops"
  else echo "FAIL  U+$code in a profile value: stopped for another reason"; tail -3 "$work/err"; red=1; fi
done
# Two characters no pattern can name (the generator of the definition cannot carry them): a field of the order that reaches the
# virtual cluster's settings stops the render. The sleep labels are such a field where the profile names the image that has sleep.
for code in FFFE FFFF; do
  python3 -I - "$code" "$work" <<'P'
import json, sys
c, w = chr(int(sys.argv[1], 16)), sys.argv[2]
json.dump({"childKrateo": {"sleep": {"auto": {"exclude": {"selector": {"labels": {"a": "a" + c + "b"}}}}}}}, open(w + "/order.json", "w"))
P
  stub pro "$work/pro" --set vcluster.controlPlane.statefulSet.image.repository=loft-sh/vcluster-pro
  if render "$work/pro" -f "$work/order.json" >/dev/null 2>"$work/err"; then echo "FAIL  U+$code in a field of the order renders"; red=1
  elif grep -q "cannot be written into the platform objects" "$work/err"; then echo "PASS  U+$code in a field of the order: the render stops"
  else echo "FAIL  U+$code in a field of the order: stopped for another reason"; tail -3 "$work/err"; red=1; fi
done
if [ "${1:-}" = --self-test ]; then
  if [ $red = 1 ]; then echo "PASS  self-test: a field without its rule is found"; exit 0; fi
  echo "FAIL  self-test: a field without its rule is not found"; exit 1
fi
exit $red
