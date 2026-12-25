#!/usr/bin/env bash
# The time limit on every kyverno call of hack/kyverno_cases.py. A kyverno that never answers (a stand-in that sleeps) must end the run with exit code 3
# within the limit, with a message that names the case; a kyverno that answers at once (and fails) must NOT produce that message, so the check can
# tell the two apart. Then the controls: a mutant whose kyverno calls get no answer must never be reported as killed (it is a failure, "not counted"),
# while with the real CLI a mutant is still killed. Needs helm, python3 and the kyverno CLI (the stand-ins for the first part take its place there).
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
[ "$rc" = 3 ] && echo "PASS  a kyverno that never answers ends the run with exit code 3, no verdict (exit $rc)" || { echo "FAIL  exit code $rc, want 3"; bad=1; }
[ "$el" -lt 40 ] && echo "PASS  and within the limit: ${el} s at a limit of 3 s" || { echo "FAIL  took ${el} s"; bad=1; }
first="${names%% *}"
grep -q "did not answer within 3 s for the case $first" "$work/slow.out" && echo "PASS  the message names the case $first" || { echo "FAIL  no message naming $first"; bad=1; }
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
# The controls. Mutant 0 only (SHARD=0/49). A stand-in that hangs only for the calls of a mutant (their case directories are .../m<k>/...) and is the real
# CLI for the baseline: the mutant must be reported as "no answer ... not counted", never as killed, and the run must fail.
real="$(command -v kyverno)" || { echo "FAIL  the kyverno CLI is not on the PATH"; exit 1; }
mkdir -p "$work/hybrid"
printf '#!/bin/sh\ncase "$*" in *"/m"[0-9]*"/"*) exec sleep 600;; esac\nexec %s "$@"\n' "$real" > "$work/hybrid/kyverno"; chmod +x "$work/hybrid/kyverno"
PATH="$work/hybrid:$PATH" KYVERNO_CALL_TIMEOUT=3 SHARD=0/49 bash "$here/hack/kyverno-values-controls.sh" > "$work/ctl-hang.out" 2>&1; rc=$?
if [ "$rc" != 0 ] && grep -q "^FAIL .*no answer within the limit, not counted" "$work/ctl-hang.out" && ! grep -q "^ok .*killed" "$work/ctl-hang.out"; then
  echo "PASS  a mutant whose kyverno calls get no answer is not reported as killed, and the run fails (exit $rc)"
else echo "FAIL  a mutant with no answer: exit $rc"; tail -5 "$work/ctl-hang.out"; bad=1; fi
SHARD=0/49 bash "$here/hack/kyverno-values-controls.sh" > "$work/ctl-real.out" 2>&1; rc=$?
if [ "$rc" = 0 ] && grep -q "^ok .*: killed" "$work/ctl-real.out"; then echo "PASS  control: with the real CLI the same mutant is killed and the run passes"
else echo "FAIL  control: the real CLI run ended with exit $rc"; tail -5 "$work/ctl-real.out"; bad=1; fi
[ "$bad" = 0 ]
