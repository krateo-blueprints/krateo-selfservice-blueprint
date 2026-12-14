#!/usr/bin/env bash
# Runs the kyverno CLI cases (tests/kyverno/cases.json) against the five policies AS RENDERED by this chart, with the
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
render --show-only templates/sandbox-policy.yaml > "$work/sandbox.yaml"
render --show-only templates/registration-policy.yaml > "$work/registration.yaml"
# The kyverno CLI cannot hold a CRD kind in its context, so the policy's list of blueprint definitions is relocated, through
# the chart's own podIdentity.blueprints value, to a built-in kind (v1 namespaces, the cluster-scoped built-in whose status.kind the context can carry). The
# rules are the chart's, the lookup is the same resource.List. The default render is asserted by tests/pod_identity_policy_test.yaml.
render --set podIdentity.blueprints.apiVersion=v1 --set podIdentity.blueprints.resource=namespaces --show-only templates/pod-identity-policy.yaml > "$work/podidentity.yaml"
render --set podIdentity.blueprints.apiVersion=v1 --set podIdentity.blueprints.resource=namespaces --show-only templates/resource-requests-policy.yaml > "$work/resourcerequests.yaml"
# The two descriptor policies read the object only. The registration policy reads exactly one thing from the cluster:
# the ConfigMaps of the record namespace (a list), and never a descriptor or the rollout ConfigMap.
for p in descriptor sandbox; do
  if grep -qE 'resource\.(Get|List)|apiCall|http\.' "$work/$p.yaml"; then echo "FAIL: the $p policy must not read from the cluster"; exit 1; fi
done
[ "$(grep -cE 'resource\.|apiCall|http\.' "$work/registration.yaml")" = 1 ] \
  && grep -q "resource.List('v1', 'configmaps', 'krateo-blueprint-records')" "$work/registration.yaml" \
  && ! grep -qE 'blueprint-rollout|tested-contract' "$work/registration.yaml" \
  && ! grep -q 'blueprint-descriptor' "$work/registration.yaml" \
  || { echo "FAIL: the registration policy may read only the ConfigMaps of the record namespace, and no descriptor or rollout ConfigMap"; exit 1; }
# With record.enabled=false the registration policy is not rendered at all.
if render --set record.enabled=false --show-only templates/registration-policy.yaml 2>/dev/null | grep -q 'kind: ValidatingPolicy'; then
  echo "FAIL: with record.enabled=false the registration policy must not be rendered"; exit 1; fi
# With sandbox.enforce=false the sandbox policy is not rendered, and the Audit policy no longer excludes stamped namespaces.
if render --set sandbox.enforce=false --show-only templates/sandbox-policy.yaml 2>/dev/null | grep -q 'kind: ValidatingPolicy'; then
  echo "FAIL: with sandbox.enforce=false the sandbox policy must not be rendered"; exit 1; fi
# One source for the rules: every variable and validation is identical in the two descriptor policies, which is what lets
# the sandbox's Deny stand for the Audit policy everywhere else.
ruleVars(){ sed -n '/^    - name: doc$/,/^  validations:/p' "$1"; }
ruleVals(){ sed -n "/must be present and be one YAML mapping/,\$p" "$1"; }
for f in ruleVars ruleVals; do
  [ -n "$($f "$work/descriptor.yaml")" ] || { echo "FAIL: the descriptor rules ($f) were not found"; exit 1; }
  diff <($f "$work/descriptor.yaml") <($f "$work/sandbox.yaml") >/dev/null || { echo "FAIL: the descriptor rules ($f) differ between the descriptor policy and the sandbox policy"; exit 1; }
done
# The sandbox policy always Denies and fails closed; the descriptor policy keeps its own action.
acts="$(sed -n '/^  validationActions:/,/^  failurePolicy:/p' "$work/sandbox.yaml" | tr -d ' \n')"
[ "$acts" = 'validationActions:[Deny]failurePolicy:Fail' ] || { echo "FAIL: the sandbox policy must be Deny with failurePolicy Fail"; exit 1; }
# Deny changes validationActions and failurePolicy, per policy, and nothing else.
render --set 'descriptor.validationActions={Deny}' --show-only templates/policy.yaml > "$work/descriptor-deny.yaml"
render --set 'registration.validationActions={Deny}' --show-only templates/registration-policy.yaml > "$work/registration-deny.yaml"
for p in descriptor registration; do
  [ "$(diff "$work/$p.yaml" "$work/$p-deny.yaml" | grep -c '^[<>]')" = 4 ] || { echo "FAIL: $p: Deny must change validationActions and failurePolicy only"; exit 1; }
done
# The descriptor action must not move the sandbox policy.
render --set 'descriptor.validationActions={Deny}' --show-only templates/sandbox-policy.yaml | diff - "$work/sandbox.yaml" >/dev/null \
  || { echo "FAIL: the descriptor action must not change the sandbox policy"; exit 1; }
# Not `kyverno version | head -1` (SIGPIPE under pipefail): read all of it, print the first line.
kv="$(kyverno version)"; echo "${kv%%$'\n'*}"
python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/cases.json" "$work/descriptor.yaml" "$work/sandbox.yaml" "$work/registration.yaml" "$work/podidentity.yaml" "$work/resourcerequests.yaml" "$work/cases"
