#!/usr/bin/env bash
# Planted control for the pull-request image gate. Runs the release gate's OWN script (the step
# "Verify chart-referenced images exist" of krateo-platformops/.github chart-images.yaml, fetched at the pinned
# SHA, not reimplemented) on a temp copy of child-parent-sso, a chart whose required values (issuer, clientID, redirectURI, allowedGroups) have no
# default, so it cannot render with its defaults:
#   1. without its ci/ values the gate MUST fail, naming the chart as unrenderable;
#   2. with them it MUST pass.
# A gate that passes case 1, or fails case 2, is not checking what the release will check.
# Usage: hack/gate-control.sh <chart-images.yaml saved at the pinned SHA>
set -euo pipefail
gate_yaml="$1"
work="$(mktemp -d)"
python3 -I - "$gate_yaml" "$work/gate.sh" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
steps = wf["jobs"]["chart-images"]["steps"]
run = [s["run"] for s in steps if s.get("name") == "Verify chart-referenced images exist"]
assert len(run) == 1, "the gate step was not found exactly once"
open(sys.argv[2], "w").write(run[0])
PY

run_gate() { # <chart_root> <log>
  ( export CHART_ROOT="$1" CHART_VERSION_IN=0.0.0 APP_VERSION_IN=0.0.0 VENDORED_DEPENDENCIES=false GH_TOKEN="${GH_TOKEN:-}"
    bash "$work/gate.sh" ) > "$2" 2>&1
}

mkdir -p "$work/without" "$work/with"
cp -R child-parent-sso "$work/without/child-parent-sso"
cp -R child-parent-sso "$work/with/child-parent-sso"
rm -rf "$work/without/child-parent-sso/ci"
[ -f "$work/with/child-parent-sso/ci/render-values.yaml" ] || { echo "::error::child-parent-sso ships no ci values"; exit 1; }

if run_gate "$work/without" "$work/without.log"; then
  cat "$work/without.log"; echo "::error::the gate PASSED a chart that needs values and ships no ci file"; exit 1
fi
grep -q "child-parent-sso did not render" "$work/without.log" || { cat "$work/without.log"; echo "::error::the gate failed, but not for the planted reason"; exit 1; }
echo "control 1 ok: without ci/ values the gate fails (child-parent-sso did not render)"

run_gate "$work/with" "$work/with.log" || { cat "$work/with.log"; echo "::error::the gate failed on child-parent-sso WITH its ci values"; exit 1; }
echo "control 2 ok: with ci/ values the gate passes"
