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
# The platform anchor has no default version, namespace or name (they are required values).
anchor_set="--set imageIndex.platformAnchor.version=v0-1-0 --set imageIndex.platformAnchor.namespace=krateo-system --set imageIndex.platformAnchor.name=installer"
helm template blueprint-rollout "$work/chart" $anchor_set --show-only templates/policy.yaml > "$work/policy-native.yaml"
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
helm template blueprint-rollout "$work/chart" $anchor_set --set 'reservedNames={openstack,snowplow}' --show-only templates/record-policy.yaml > "$work/record-native.yaml"
rns="$(helm show values "$work/chart" | sed -n 's/^recordNamespace: //p')"
rnew="      expression: 'dyn(resource.Get(\"v1\", \"configmaps\", \"${rns}\", \"previous-record\"))'"
[ "$(grep -cxF "$old" "$work/record-native.yaml")" = 1 ] || { echo "FAIL: the record policy must have exactly one 'previous' expression"; exit 1; }
while IFS= read -r line; do
  if [ "$line" = "$old" ]; then printf '%s\n' "$rnew"; else printf '%s\n' "$line"; fi
done < "$work/record-native.yaml" > "$work/record-previous.yaml"
[ "$(diff "$work/record-native.yaml" "$work/record-previous.yaml" | grep -c '^>')" = 1 ] || { echo "FAIL: the injected record policy differs from the render by more than one line"; exit 1; }
# The image index guard (templates/image-index-policy.yaml): the same single `previous` variable; its mocked
# previous index is ConfigMap previous-index in the record namespace.
# The kyverno CLI cannot load a CRD from a test, so it cannot hold a CompositionDefinition in its context. The platform
# anchor is relocated, through the chart's own imageIndex.platformAnchor value, to a built-in namespaced resource
# (v1 pods krateo-system/installer, whose status the context can carry); the rules are the chart's, the lookup is
# the same resource.List. The default anchor's render is asserted by tests/image_index_policy_test.yaml.
helm template blueprint-rollout "$work/chart" --set imageIndex.platformAnchor.group= --set imageIndex.platformAnchor.version=v1 \
  --set imageIndex.platformAnchor.resource=pods --set imageIndex.platformAnchor.namespace=krateo-system --set imageIndex.platformAnchor.name=installer \
  --show-only templates/image-index-policy.yaml > "$work/index-native.yaml"
inew="      expression: 'dyn(resource.Get(\"v1\", \"configmaps\", \"${rns}\", \"previous-index\"))'"
[ "$(grep -cxF "$old" "$work/index-native.yaml")" = 1 ] || { echo "FAIL: the index policy must have exactly one 'previous' expression"; exit 1; }
while IFS= read -r line; do
  if [ "$line" = "$old" ]; then printf '%s\n' "$inew"; else printf '%s\n' "$line"; fi
done < "$work/index-native.yaml" > "$work/index-previous.yaml"
[ "$(diff "$work/index-native.yaml" "$work/index-previous.yaml" | grep -c '^>')" = 1 ] || { echo "FAIL: the injected index policy differs from the render by more than one line"; exit 1; }
# Not `kyverno version | head -1`: head exits after one line and, under pipefail, kyverno's SIGPIPE
# on its next write fails the script with 141. Read all of it, print the first line.
kv="$(kyverno version)"; echo "${kv%%$'\n'*}"
mkdir "$work/cases"
python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/cases.json" "$work/policy-native.yaml" "$work/policy-previous.yaml" "$work/cases" "$work/record-native.yaml" "$work/record-previous.yaml" "$work/index-native.yaml" "$work/index-previous.yaml"
