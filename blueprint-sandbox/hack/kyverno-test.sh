#!/usr/bin/env bash
# Runs the kyverno CLI cases (tests/kyverno/cases.json) against the policies AS RENDERED by this chart, with the
# kyverno CLI on PATH (CI pins v1.19.2). One case, one object, one user, one context: the CLI evaluates a single
# request. See hack/kyverno_cases.py for how a case becomes a CLI test and how messages are compared.
#
# The write-back is triggered by a `jobs/status` update, which the CLI cannot express (it evaluates a Job, not its
# status subresource). For the CLI ONLY, this script renders a second copy of the write-back policy in which that
# one line, `resources: [jobs/status]`, reads `resources: [jobs]`; every other line, every variable and the patch,
# is the chart's own. The trigger itself is proven live (hack/kind-l1.sh).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
for t in request-policy namespace-guard reason-guard run-policy writeback-policy teardown-policy; do
  helm template blueprint-sandbox "$work/chart" --show-only "templates/$t.yaml" > "$work/$t.yaml"
done
# The typed-values guard is off by default; its cases run against the render with it on.
helm template blueprint-sandbox "$work/chart" --show-only templates/values-guard.yaml --set valuesGuard.enabled=true \
  --set valuesGuard.stepUpGroup=krateo:loa:2 > "$work/values-guard.yaml"
# The run policy and the reason guard again with runner.mode real (the per-run account, the run namespace's NetworkPolicies,
# the real Job). The CLI cannot list NetworkPolicies, so the run gate that reads the generated deny list is not rendered here
# (denyLoadBalancerAddresses=false); it is proven live (hack/kind-egress.sh). The real mode needs the API server's and the denied ranges; these are documentation addresses (RFC 5737).
for t in run-policy reason-guard request-policy writeback-policy; do
  helm template blueprint-sandbox "$work/chart" --show-only "templates/$t.yaml" --set runner.mode=real \
    --set 'networkPolicy.apiServerCIDRs={192.0.2.1/32}' --set 'networkPolicy.egressDenyCIDRs={10.0.0.0/8}' \
    --set 'networkPolicy.dnsCIDRs={192.0.2.53/32}' -f "$here/ci/render-values.yaml" \
    --set networkPolicy.denyLoadBalancerAddresses=false --set valuesGuard.enabled=false > "$work/$t-real.yaml"
done
# The same four with the typed test values on (valuesGuard.enabled, runner.typedValues, real mode), and the namespace guard: the run copy and
# its stamp, the write-back keys, the reason guard's chart-hash annotation, the stamp that cannot change.
for t in run-policy reason-guard writeback-policy namespace-guard; do
  helm template blueprint-sandbox "$work/chart" --show-only "templates/$t.yaml" --set runner.mode=real \
    --set 'networkPolicy.apiServerCIDRs={192.0.2.1/32}' --set 'networkPolicy.egressDenyCIDRs={10.0.0.0/8}' \
    --set 'networkPolicy.dnsCIDRs={192.0.2.53/32}' -f "$here/ci/render-values.yaml" \
    --set networkPolicy.denyLoadBalancerAddresses=false --set valuesGuard.enabled=true --set valuesGuard.stepUpGroup=krateo:loa:2 > "$work/$t-typed.yaml"
done
old='        resources: [jobs/status]'
[ "$(grep -cxF "$old" "$work/writeback-policy.yaml")" = 1 ] || { echo "FAIL: the write-back must have exactly one 'jobs/status' trigger line"; exit 1; }
while IFS= read -r line; do
  if [ "$line" = "$old" ]; then printf '%s\n' '        resources: [jobs]'; else printf '%s\n' "$line"; fi
done < "$work/writeback-policy.yaml" > "$work/writeback-cli.yaml"
[ "$(diff "$work/writeback-policy.yaml" "$work/writeback-cli.yaml" | grep -c '^>')" = 1 ] || { echo "FAIL: the CLI copy differs from the render by more than one line"; exit 1; }
# The same for the typed write-back.
[ "$(grep -cxF "$old" "$work/writeback-policy-typed.yaml")" = 1 ] || { echo "FAIL: the typed write-back must have exactly one 'jobs/status' trigger line"; exit 1; }
while IFS= read -r line; do
  if [ "$line" = "$old" ]; then printf '%s\n' '        resources: [jobs]'; else printf '%s\n' "$line"; fi
done < "$work/writeback-policy-typed.yaml" > "$work/writeback-typed-cli.yaml"
[ "$(diff "$work/writeback-policy-typed.yaml" "$work/writeback-typed-cli.yaml" | grep -c '^>')" = 1 ] || { echo "FAIL: the typed CLI copy differs from the render by more than one line"; exit 1; }
# The same for the real-mode write-back (the verdict Job's status).
[ "$(grep -cxF "$old" "$work/writeback-policy-real.yaml")" = 1 ] || { echo "FAIL: the real write-back must have exactly one 'jobs/status' trigger line"; exit 1; }
while IFS= read -r line; do
  if [ "$line" = "$old" ]; then printf '%s\n' '        resources: [jobs]'; else printf '%s\n' "$line"; fi
done < "$work/writeback-policy-real.yaml" > "$work/writeback-real-cli.yaml"
[ "$(diff "$work/writeback-policy-real.yaml" "$work/writeback-real-cli.yaml" | grep -c '^>')" = 1 ] || { echo "FAIL: the real CLI copy differs from the render by more than one line"; exit 1; }
# Not `kyverno version | head -1`: head exits after one line and, under pipefail, kyverno's SIGPIPE on its next write
# fails the script with 141. Read all of it, print the first line.
kv="$(kyverno version)"; echo "${kv%%$'\n'*}"
mkdir "$work/cases"
python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/cases.json" "$work" "$work/cases"
mkdir "$work/values-cases"
python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/values-cases.json" "$work" "$work/values-cases"
mkdir "$work/credential-cases"
python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/credential-cases.json" "$work" "$work/credential-cases"
mkdir "$work/typed-cases"
python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/typed-cases.json" "$work" "$work/typed-cases"
