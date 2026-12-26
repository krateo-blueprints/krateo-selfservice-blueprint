#!/usr/bin/env bash
# Runs the kyverno CLI cases (tests/kyverno/cases.json) against the policy AS RENDERED by this chart,
# with the kyverno CLI on PATH (CI pins v1.19.2).
#
# The CLI evaluates a CREATE, UPDATE or DELETE of one object, but on UPDATE it sets oldObject equal to
# the object, so "stage went from all to selected" cannot be expressed. The policy therefore reads the
# old state through ONE variable, `previous` (expression: "oldObject"). For UPDATE cases this script
# renders a second copy of the policy in which that single expression is replaced by a read of a mocked
# ConfigMap carrying the case's old data; every other line, all the rules, is the chart's own. CREATE
# and DELETE cases, and UPDATE cases marked "native", run against the unmodified render.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template blueprint-rollout "$work/chart" --show-only templates/policy.yaml > "$work/policy-native.yaml"
ns="$(helm show values "$work/chart" | sed -n '/^config:/,/^$/p' | sed -n 's/^  namespace: //p')"
old='      expression: "oldObject"'
[ "$(grep -cxF "$old" "$work/policy-native.yaml")" = 1 ] || { echo "FAIL: the policy must have exactly one 'previous' expression"; exit 1; }
new="      expression: 'dyn(resource.Get(\"v1\", \"configmaps\", \"${ns}\", \"blueprint-rollout-previous\"))'"
while IFS= read -r line; do
  if [ "$line" = "$old" ]; then printf '%s\n' "$new"; else printf '%s\n' "$line"; fi
done < "$work/policy-native.yaml" > "$work/policy-previous.yaml"
[ "$(diff "$work/policy-native.yaml" "$work/policy-previous.yaml" | grep -c '^>')" = 1 ] || { echo "FAIL: the injected policy differs from the render by more than one line"; exit 1; }
# The record guard (templates/record-policy.yaml) has the same single `previous` variable. Its mocked
# previous record is ConfigMap previous-record in the record namespace.
helm template blueprint-rollout "$work/chart" --set 'reservedNames={openstack,snowplow}' --show-only templates/record-policy.yaml > "$work/record-native.yaml"
rns="$(helm show values "$work/chart" | sed -n 's/^recordNamespace: //p')"
rnew="      expression: 'dyn(resource.Get(\"v1\", \"configmaps\", \"${rns}\", \"previous-record\"))'"
[ "$(grep -cxF "$old" "$work/record-native.yaml")" = 1 ] || { echo "FAIL: the record policy must have exactly one 'previous' expression"; exit 1; }
while IFS= read -r line; do
  if [ "$line" = "$old" ]; then printf '%s\n' "$rnew"; else printf '%s\n' "$line"; fi
done < "$work/record-native.yaml" > "$work/record-previous.yaml"
[ "$(diff "$work/record-native.yaml" "$work/record-previous.yaml" | grep -c '^>')" = 1 ] || { echo "FAIL: the injected record policy differs from the render by more than one line"; exit 1; }
# The typed sandbox values (valuesGuard.enabled): the approval rule 18b, in its own render of the record guard (the same `previous` injection).
helm template blueprint-rollout "$work/chart" --set 'reservedNames={openstack,snowplow}' --set valuesGuard.enabled=true --show-only templates/record-policy.yaml > "$work/record-typed-native.yaml"
[ "$(grep -cxF "$old" "$work/record-typed-native.yaml")" = 1 ] || { echo "FAIL: the typed record policy must have exactly one 'previous' expression"; exit 1; }
while IFS= read -r line; do
  if [ "$line" = "$old" ]; then printf '%s\n' "$rnew"; else printf '%s\n' "$line"; fi
done < "$work/record-typed-native.yaml" > "$work/record-typed-previous.yaml"
[ "$(diff "$work/record-typed-native.yaml" "$work/record-typed-previous.yaml" | grep -c '^>')" = 1 ] || { echo "FAIL: the injected typed record policy differs from the render by more than one line"; exit 1; }
# Rule 73 (blueprintClose.enabled): a removed blueprint takes no new approval, in its own render of the record guard (the same `previous` injection).
helm template blueprint-rollout "$work/chart" --set 'reservedNames={openstack,snowplow}' --set blueprintClose.enabled=true --show-only templates/record-policy.yaml > "$work/record-close-native.yaml"
[ "$(grep -cxF "$old" "$work/record-close-native.yaml")" = 1 ] || { echo "FAIL: the close record policy must have exactly one 'previous' expression"; exit 1; }
while IFS= read -r line; do
  if [ "$line" = "$old" ]; then printf '%s\n' "$rnew"; else printf '%s\n' "$line"; fi
done < "$work/record-close-native.yaml" > "$work/record-close-previous.yaml"
[ "$(diff "$work/record-close-native.yaml" "$work/record-close-previous.yaml" | grep -c '^>')" = 1 ] || { echo "FAIL: the injected close record policy differs from the render by more than one line"; exit 1; }
# Not `kyverno version | head -1`: head exits after one line and, under pipefail, kyverno's SIGPIPE
# on its next write fails the script with 141. Read all of it, print the first line.
kv="$(kyverno version)"; echo "${kv%%$'\n'*}"
mkdir "$work/cases"
python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/cases.json" "$work/policy-native.yaml" "$work/policy-previous.yaml" "$work/cases" "$work/record-native.yaml" "$work/record-previous.yaml"
mkdir "$work/typed-cases"
python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/typed-values-cases.json" "$work/policy-native.yaml" "$work/policy-previous.yaml" "$work/typed-cases" "$work/record-typed-native.yaml" "$work/record-typed-previous.yaml"
mkdir "$work/close-cases"
python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/close-cases.json" "$work/policy-native.yaml" "$work/policy-previous.yaml" "$work/close-cases" "$work/record-close-native.yaml" "$work/record-close-previous.yaml"
