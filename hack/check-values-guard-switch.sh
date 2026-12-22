#!/usr/bin/env bash
# The approvers' `create` on ConfigMaps in the record namespace belongs to blueprint-sandbox, next to the guard that limits what may be created
# (a create right without the guard lets an approver create any ConfigMap there; the guard without the right is a feature nobody can use). This
# renders the sandbox chart with the switch and requires: ON -> the create right AND the guard policy AND the capability marker; OFF -> none of
# them; blueprint-rollout renders NO create right with its switch on or off; and the probe must see a planted control (a right that ignores the
# switch). Run from the repository root; needs helm.
set -euo pipefail
root="$PWD"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
for c in blueprint-rollout blueprint-sandbox; do
  cp -R "$root/$c" "$work/$c"
  sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/$c/Chart.yaml"; rm -f "$work/$c/Chart.yaml.bak"
done
rbac() { # <sandbox switch> -> yes/no: does a group get `create` on configmaps in the record namespace
  local out; out="$(helm template s "$work/blueprint-sandbox" --show-only templates/approver-create.yaml --set "valuesGuard.enabled=$1" --set valuesGuard.stepUpGroup=g --set valuesGuard.rolloutRules=assumed 2>&1)" || true
  if printf '%s\n' "$out" | grep -qE 'verbs: \[create\]|^ +- create$'; then echo yes; else echo no; fi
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
for sw in true false; do
  helm template r "$work/blueprint-rollout" --show-only templates/approver-rbac.yaml --set "valuesGuard.enabled=$sw" > "$work/r.out" || { echo "FAIL: blueprint-rollout does not render"; exit 1; }
  if grep -qE 'verbs: \[create\]|^ +- create$' "$work/r.out"; then echo "FAIL: blueprint-rollout renders a create right (valuesGuard.enabled=$sw)"; exit 1; fi
done
# Control: a rollout chart whose template ignores the switch (the create right always rendered) must be SEEN by the same probe with the
# switch off; otherwise the probe above proves nothing.
cp -R "$work/blueprint-sandbox" "$work/mutant"
python3 - "$work/mutant/templates/_helpers.tpl" <<'PY'
import sys
p = sys.argv[1]
t = open(p).read()
old = "{{- if .Values.valuesGuard.enabled -}}\n{{- if eq .Values.valuesGuard.rolloutRules"
if old not in t:
    sys.exit("the control cannot find the switch in the helper")
open(p, "w").write(t.replace(old, "{{- if true -}}\n{{- if eq .Values.valuesGuard.rolloutRules"))
PY
out="$(helm template s "$work/mutant" --show-only templates/approver-create.yaml --set valuesGuard.enabled=false --set valuesGuard.rolloutRules=assumed)"
if printf '%s\n' "$out" | grep -qE 'verbs: \[create\]|^ +- create$'; then :; else echo "FAIL: control: the probe does not see a create right that ignores the switch"; exit 1; fi
echo "ok: the create right, the typed-values guard and the marker are switched together (on: all; off: none); blueprint-rollout renders no create right; the probe sees a planted always-on right"
