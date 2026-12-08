#!/usr/bin/env bash
# Runs the RESTAction's own jq filters, extracted from the rendered chart, against fixture JSON, and the
# statusDataTemplate expression the installer must declare (health-expression.jq, copied verbatim into
# docs/child-readiness.md; this script fails if the two drift).
# Needs helm, jq and yq (mikefarah v4). snowplow evaluates filters with gojq; jq 1.7 is the closest
# available stand-in, and the filters use only constructs both implement.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0

cp -R "$repo/selfservice-status" "$work/chart"
# The release workflow stamps the placeholder; stamp a throwaway copy so helm accepts the chart.
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template selfservice-status "$work/chart" --namespace krateo-system > "$work/rendered.yaml"

stage_filter() { yq ".spec.api[] | select(.name == \"$1\") | .filter" "$work/rendered.yaml"; }
vcluster_filter=$(stage_filter vcluster)
pods_filter=$(stage_filter childPods)
[ -n "$vcluster_filter" ] && [ "$vcluster_filter" != null ] || { echo "FAIL: no vcluster stage filter rendered"; exit 1; }
[ -n "$pods_filter" ] && [ "$pods_filter" != null ] || { echo "FAIL: no childPods stage filter rendered"; exit 1; }

check() { # description, actual, expected
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; echo "     want: $3"; echo "     got:  $2"; fail=1; fi
}
pods()  { jq -c "$pods_filter" "$here/fixtures/$1.json"; }
vc()    { jq -c "$vcluster_filter" "$here/fixtures/$1.json"; }

# vcluster stage: the vcluster Helm release name, the value vcluster stamps as managed-by
check "vcluster: release-name label wins over metadata.name" "$(vc vcluster-one)" '{"name":"acme"}'
check "vcluster: falls back to metadata.name"               "$(vc vcluster-no-release-label)" '{"name":"acme"}'
check "vcluster: none found gives an empty name"            "$(vc vcluster-none)" '{"name":""}'

# childPods stage
check "all three Ready -> ready" \
  "$(pods pods-all-ready | jq -c '[.ready,.message]')" '[true,"child frontend, authn and snowplow are Ready"]'
check "frontend missing -> not ready, names frontend" \
  "$(pods pods-frontend-missing)" \
  '{"ready":false,"components":{"frontend":"Missing","authn":"Ready","snowplow":"Ready"},"message":"child portal not ready: frontend has no pod yet"}'
check "snowplow NotReady -> not ready, names snowplow" \
  "$(pods pods-snowplow-notready | jq -c '[.ready,.message]')" '[false,"child portal not ready: snowplow is not Ready"]'
check "authn and snowplow NotReady -> both named" \
  "$(pods pods-authn-and-snowplow-notready | jq -c .message)" '"child portal not ready: authn is not Ready, snowplow is not Ready"'
check "no pods at all -> all three named" \
  "$(pods pods-none | jq -c .message)" '"child portal not ready: frontend has no pod yet, authn has no pod yet, snowplow has no pod yet"'
check "terminating and Failed pods are ignored during a rollout" \
  "$(pods pods-rollout-ignores-dead-pods | jq -c .ready)" 'true'
check "one of two replicas NotReady -> not ready" \
  "$(pods pods-one-of-two-replicas-notready | jq -c '[.ready,.components.frontend]')" '[false,"NotReady"]'

# statusDataTemplate expression (health). Inputs are .status.health (what the last pass wrote) and .api.
expr=$(cat "$here/health-expression.jq")
pods_out() { pods "$1"; }
vc_out()   { vc "$1"; }
health() { # status-health-json api-json -> compact output, or "<no output>"
  local out
  out=$(jq -nc --argjson h "$1" --argjson a "$2" '{status:{health:$h}, api:$a}' | jq -c "$expr")
  printf '%s' "${out:-<no output>}"
}
api() { jq -nc --argjson v "$(vc_out "$1")" --argjson p "$(pods_out "$2")" '{vcluster:$v, childPods:$p}'; }
not_ready='{"ready":false,"reason":"Creating","message":"child portal not ready: frontend has no pod yet"}'
check "expr: first pass, a pod missing -> Creating with the message" \
  "$(health null "$(api vcluster-one pods-frontend-missing)")" "$not_ready"
check "expr: first pass, all Ready -> {} (rollup decides)" \
  "$(health null "$(api vcluster-one pods-all-ready)")" '{}'
check "expr: was Creating, now all Ready -> {}" \
  "$(health "$not_ready" "$(api vcluster-one pods-all-ready)")" '{}'
check "expr: was ready ({}), a pod goes NotReady later -> Creating again (live, no latch)" \
  "$(health '{}' "$(api vcluster-one pods-snowplow-notready)")" '{"ready":false,"reason":"Creating","message":"child portal not ready: snowplow is not Ready"}'
check "expr: .api missing (ApiResolved=False) -> no output, never ready" \
  "$(health null '{}')" '<no output>'
check "expr: .api missing but earlier Creating -> no output (field untouched, stays Creating)" \
  "$(health "$not_ready" '{}')" '<no output>'
check "expr: childPods stage failed (only its errorKey present) -> no output" \
  "$(health null '{"vcluster":{"name":"acme"},"childPodsError":{"message":"forbidden"}}')" '<no output>'
check "expr: vcluster not found yet -> no output, not a false Creating on empty pods" \
  "$(health null "$(api vcluster-none pods-none)")" '<no output>'
check "expr: no output is not {ready:true} for any input" \
  "$(for h in null "$not_ready" '{}'; do for a in '{}' "$(api vcluster-none pods-none)" "$(api vcluster-one pods-none)"; do health "$h" "$a"; echo; done; done | grep -c '"ready":true' || true)" '0'

doc="$repo/docs/child-readiness.md"; doc_path="$doc"
# The projected value must validate against the schema the installer entry declares in the doc:
# object, ready boolean, reason and message strings, nothing required ({} is the ready verdict).
valid='type == "object" and ((has("ready") | not) or (.ready | type) == "boolean") and ((has("reason") | not) or (.reason | type) == "string") and ((has("message") | not) or (.message | type) == "string")'
bad=0; n=0
for h in null "$not_ready" '{}'; do for p in pods-none pods-frontend-missing pods-snowplow-notready pods-authn-and-snowplow-notready pods-all-ready; do
  out=$(health "$h" "$(api vcluster-one "$p")")
  [ "$out" = "<no output>" ] && continue
  n=$((n+1)); [ "$(printf '%s' "$out" | jq "$valid")" = true ] || { bad=$((bad+1)); echo "  invalid: $out"; }
done; done
check "expr: every projected value validates against the declared schema ($n sampled)" "$bad" '0'
for s in 'ready: {type: boolean}' 'reason: {type: string}' 'message: {type: string}' 'schema:'; do
  if grep -qF "$s" "$doc_path"; then :; else echo "FAIL docs/child-readiness.md lacks '$s' in the entry"; fail=1; fi
done

# The doc carries the expression verbatim, so the installer copies what is tested.
norm() { tr -s ' \n' '  ' | sed 's/^ //; s/ $//'; }
if grep -qF "$(norm < "$here/health-expression.jq")" <(norm < "$doc"); then echo "ok   docs/child-readiness.md carries the tested expression"
else echo "FAIL docs/child-readiness.md does not contain tests/health-expression.jq verbatim"; fail=1; fi

# Existing output unchanged: the portal stage is byte-identical to the one before the new stages.
check "portal stage path unchanged" \
  "$(yq '.spec.api[] | select(.name == "portal") | .path' "$work/rendered.yaml")" \
  '${ "/apis/gateway.networking.k8s.io/v1/namespaces/" + (.compositionNamespace // "") + "/httproutes?labelSelector=krateo.io%2Fportal-route%3Dtrue%2Ckrateo.io%2Fcomposition-id%3D" + (.compositionId // "") }'
exit $fail
