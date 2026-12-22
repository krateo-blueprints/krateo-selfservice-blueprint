#!/usr/bin/env bash
# The typed sandbox test values have TWO switches, one per chart: blueprint-rollout's valuesGuard.enabled gives the approver groups `create`
# on ConfigMaps in the record namespace, and blueprint-sandbox's valuesGuard.enabled renders the guard that limits what may be created.
# A create right without the guard lets an approver create any ConfigMap there; the guard without the right is a feature nobody can use.
# This renders both charts with the same switch and requires: ON -> the create right AND the guard policy AND the capability marker; OFF -> none of them; and refuses a
# planted control (the right rendered with the guard off, the guard without the right). Run from the repository root; needs helm.
set -euo pipefail
root="$PWD"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
for c in blueprint-rollout blueprint-sandbox; do
  cp -R "$root/$c" "$work/$c"
  sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/$c/Chart.yaml"; rm -f "$work/$c/Chart.yaml.bak"
done
rbac() { # <rollout switch> -> yes/no: does a group get `create` on configmaps in the record namespace
  local out; out="$(helm template r "$work/blueprint-rollout" --show-only templates/approver-rbac.yaml --set "valuesGuard.enabled=$1")" || { echo "FAIL: blueprint-rollout does not render"; exit 1; }
  if printf '%s\n' "$out" | grep -qx '  - create'; then echo yes; else echo no; fi
}
marker() { # <sandbox switch> -> yes/no: is the capability marker rendered (it needs the real runner, like the run copy)
  local out; out="$(helm template s "$work/blueprint-sandbox" --set "valuesGuard.enabled=$1" --set valuesGuard.stepUpGroup=g --set runner.mode=real --set 'networkPolicy.apiServerCIDRs={192.0.2.1/32}' --set 'networkPolicy.egressDenyCIDRs={10.0.0.0/8}' --set 'networkPolicy.dnsCIDRs={192.0.2.53/32}' -f "$work/blueprint-sandbox/ci/render-values.yaml" --set networkPolicy.denyLoadBalancerAddresses=false --set "valuesGuard.enabled=$1" --set valuesGuard.rolloutRules=assumed -s templates/capabilities.yaml 2>&1)" || true
  if printf '%s\n' "$out" | grep -qx 'kind: ConfigMap'; then echo yes; else echo no; fi
}
guard() { # <sandbox switch> -> yes/no: is the guard policy rendered
  local out; out="$(helm template s "$work/blueprint-sandbox" --set "valuesGuard.enabled=$1" --set valuesGuard.stepUpGroup=g -s templates/values-guard.yaml 2>&1)" || true
  if printf '%s\n' "$out" | grep -qx 'kind: ValidatingPolicy'; then echo yes; else echo no; fi
}
[ "$(rbac true)" = yes ] && [ "$(guard true)" = yes ] && [ "$(marker true)" = yes ] || { echo "FAIL: switched ON, the create right and the guard must both render (right=$(rbac true), guard=$(guard true), marker=$(marker true))"; exit 1; }
[ "$(rbac false)" = no ] && [ "$(guard false)" = no ] && [ "$(marker false)" = no ] || { echo "FAIL: switched OFF, neither may render (right=$(rbac false), guard=$(guard false), marker=$(marker false))"; exit 1; }
# Control: a rollout chart whose template ignores the switch (the create right always rendered) must be SEEN by the same probe with the
# switch off; otherwise the probe above proves nothing.
cp -R "$work/blueprint-rollout" "$work/mutant"
python3 - "$work/mutant/templates/approver-rbac.yaml" <<'PY'
import sys
p = sys.argv[1]
t = open(p).read()
old = "{{- if .Values.valuesGuard.enabled }}{{- $recordVerbs"
if old not in t:
    sys.exit("the control cannot find the switch in the template")
open(p, "w").write(t.replace(old, "{{- if true }}{{- $recordVerbs"))
PY
out="$(helm template r "$work/mutant" --show-only templates/approver-rbac.yaml --set valuesGuard.enabled=false)"
if printf '%s\n' "$out" | grep -qx '  - create'; then :; else echo "FAIL: control: the probe does not see a create right that ignores the switch"; exit 1; fi
echo "ok: the create right and the typed-values guard are switched together (on: both; off: neither); the probe sees a planted always-on right"
