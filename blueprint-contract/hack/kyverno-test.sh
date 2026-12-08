#!/usr/bin/env bash
# Runs the kyverno CLI cases (tests/kyverno/cases.json) against both policies AS RENDERED by this chart, with the
# kyverno CLI on PATH (CI pins v1.19.2). Each case is one object and one expected outcome; a refusal also names the
# exact message. A planted violation must be refused, a valid object must be admitted, an object that is not
# the policy's subject must not be evaluated.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
render(){ helm template blueprint-contract "$work/chart" "$@"; }
render --show-only templates/policy.yaml > "$work/descriptor.yaml"
render --show-only templates/registration-policy.yaml > "$work/registration.yaml"
# The descriptor policy reads the object only. The registration policy reads exactly two things from the cluster: the
# ConfigMaps of the CompositionDefinition's own namespace and of the record namespace.
if grep -qE 'resource\.(Get|List)|apiCall|http\.' "$work/descriptor.yaml"; then echo "FAIL: the descriptor policy must not read from the cluster"; exit 1; fi
[ "$(grep -cE 'resource\.|apiCall|http\.' "$work/registration.yaml")" = 2 ] \
  && grep -q "resource.List('v1', 'configmaps', object.metadata.namespace)" "$work/registration.yaml" \
  && grep -q "resource.List('v1', 'configmaps', 'krateo-blueprint-records')" "$work/registration.yaml" \
  || { echo "FAIL: the registration policy may read only the ConfigMaps of the object's own namespace and of the record namespace"; exit 1; }
# With record.enabled=false the registration policy reads only the object's own namespace, and the three record checks
# are gone; the descriptor rules are the same text.
render --set record.enabled=false --show-only templates/registration-policy.yaml > "$work/registration-norecord.yaml"
[ "$(grep -cE 'resource\.|apiCall|http\.' "$work/registration-norecord.yaml")" = 1 ] \
  && grep -q "resource.List('v1', 'configmaps', object.metadata.namespace)" "$work/registration-norecord.yaml" \
  && ! grep -q 'blueprint-record-' "$work/registration-norecord.yaml" \
  || { echo "FAIL: with record.enabled=false the registration policy may read only the ConfigMaps of the object's own namespace"; exit 1; }
# One source for the rules: every variable and validation after the lookup is identical in both policies.
ruleVars(){ sed -n '/^    - name: doc$/,/^  validations:/p' "$1"; }
ruleVals(){ sed -n "/must be present and be one YAML mapping/,\$p" "$1"; }
for f in ruleVars ruleVals; do
  diff <($f "$work/descriptor.yaml") <($f "$work/registration.yaml") >/dev/null || { echo "FAIL: the descriptor rules ($f) differ between the two policies"; exit 1; }
  diff <($f "$work/descriptor.yaml") <($f "$work/registration-norecord.yaml") >/dev/null || { echo "FAIL: the descriptor rules ($f) differ in the record.enabled=false render"; exit 1; }
done
# Deny changes validationActions and failurePolicy, per policy, and nothing else.
render --set 'descriptor.validationActions={Deny}' --show-only templates/policy.yaml > "$work/descriptor-deny.yaml"
render --set 'registration.validationActions={Deny}' --show-only templates/registration-policy.yaml > "$work/registration-deny.yaml"
for p in descriptor registration; do
  [ "$(diff "$work/$p.yaml" "$work/$p-deny.yaml" | grep -c '^[<>]')" = 4 ] || { echo "FAIL: $p: Deny must change validationActions and failurePolicy only"; exit 1; }
done
# Not `kyverno version | head -1` (SIGPIPE under pipefail): read all of it, print the first line.
kv="$(kyverno version)"; echo "${kv%%$'\n'*}"
python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/cases.json" "$work/descriptor.yaml" "$work/registration.yaml" "$work/cases" "$work/registration-norecord.yaml"
