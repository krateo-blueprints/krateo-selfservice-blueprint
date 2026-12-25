#!/usr/bin/env bash
# The time limit on every kyverno call of hack/kyverno_cases.py. A kyverno that never answers (a stand-in that sleeps) must end the run red within the
# limit, with a message that names the case; a kyverno that answers at once (and fails) must NOT produce that message, so the check can tell the two
# apart. Needs helm and python3; it does not need the kyverno CLI (the stand-ins take its place).
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template blueprint-sandbox "$work/chart" --show-only templates/values-guard.yaml --set valuesGuard.enabled=true \
  --set valuesGuard.stepUpGroup=krateo:loa:2 > "$work/values-guard.yaml" || { echo "FAIL: the policy does not render"; exit 1; }
python3 - "$here/tests/kyverno/values-cases.json" "$work/two-cases.json" <<'PY'
import json, sys
spec = json.load(open(sys.argv[1]))
spec["cases"] = spec["cases"][:2]
json.dump(spec, open(sys.argv[2], "w"))
PY
names="$(python3 -c 'import json,sys; print(" ".join(c["name"] for c in json.load(open(sys.argv[1]))["cases"]))' "$work/two-cases.json")"
mkdir -p "$work/slow" "$work/quick"
printf '#!/bin/sh\nexec sleep 600\n' > "$work/slow/kyverno"; printf '#!/bin/sh\necho "stand-in: no"; exit 1\n' > "$work/quick/kyverno"
chmod +x "$work/slow/kyverno" "$work/quick/kyverno"
bad=0
t=$SECONDS
PATH="$work/slow:$PATH" KYVERNO_CALL_TIMEOUT=3 python3 "$here/hack/kyverno_cases.py" "$work/two-cases.json" "$work" "$work/o1" > "$work/slow.out" 2>&1; rc=$?
el=$((SECONDS - t))
[ "$rc" = 1 ] && echo "PASS  a kyverno that never answers ends the run red (exit $rc)" || { echo "FAIL  exit code $rc, want 1"; bad=1; }
[ "$el" -lt 40 ] && echo "PASS  and within the limit: ${el} s for 2 cases at 3 s" || { echo "FAIL  took ${el} s"; bad=1; }
for n in $names; do
  grep -q "did not answer within 3 s for the case $n" "$work/slow.out" && echo "PASS  the message names the case $n" || { echo "FAIL  no message naming $n"; bad=1; }
done
PATH="$work/quick:$PATH" KYVERNO_CALL_TIMEOUT=3 python3 "$here/hack/kyverno_cases.py" "$work/two-cases.json" "$work" "$work/o2" > "$work/quick.out" 2>&1
if grep -q "did not answer within" "$work/quick.out"; then echo "FAIL  control: a kyverno that answers at once produced the timeout message"; bad=1; else echo "PASS  control: a kyverno that answers at once produces no timeout message"; fi
# The planted fault: the same helper WITHOUT its limit. Against the stand-in that never answers it must still be running after the limit plus a margin
# (that is what the limit prevents); the test then ends it by its process group and counts it as caught. A variant that has ended by itself would mean
# the stand-in does not hang, and the checks above would prove nothing.
sed 's/, timeout=CALL_TIMEOUT)/)/' "$here/hack/kyverno_cases.py" > "$work/kyverno_cases_unlimited.py"
cmp -s "$work/kyverno_cases_unlimited.py" "$here/hack/kyverno_cases.py" && { echo "FAIL  planted: the limit was not found in the helper to remove"; bad=1; }
PATH="$work/slow:$PATH" KYVERNO_CALL_TIMEOUT=3 setsid python3 "$work/kyverno_cases_unlimited.py" "$work/two-cases.json" "$work" "$work/o3" > "$work/unlimited.out" 2>&1 &
pid=$!
sleep 8
if kill -0 "$pid" 2>/dev/null; then
  echo "PASS  planted: the variant without the limit is still running after 8 s (limit 3 s + 5 s); ended by its process group"
  kill -TERM -- "-$pid" 2>/dev/null; sleep 1; kill -KILL -- "-$pid" 2>/dev/null
else
  echo "FAIL  planted: the variant without the limit ended by itself within 8 s, so the stand-in does not hang"; bad=1
fi
wait "$pid" 2>/dev/null
[ "$bad" = 0 ]
