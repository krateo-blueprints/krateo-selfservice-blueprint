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
fleet_filter=$(stage_filter childFleet)
[ -n "$fleet_filter" ] && [ "$fleet_filter" != null ] || { echo "FAIL: no childFleet stage filter rendered"; exit 1; }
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

# ---- childFleet stage: the child's images and platform health, from the synced pods only --------------------------
fleet() { jq -c "$fleet_filter" "$here/fixtures/$1.json"; }
fj()    { fleet "$1" | jq -c "$2"; }
check "fleet: no pods gives empty images, no compositions, zero counts" "$(fleet fleet-none)" \
  '{"images":[],"byComposition":[],"platform":{"total":0,"ready":0,"notReady":0,"notReadyPods":[],"versions":{}}}'
check "fleet: counts exclude pods without managed-by, terminating, Succeeded and Failed pods (15 in, 11 counted)" \
  "$(fj fleet-mixed .platform | jq -c '[.total,.ready,.notReady]')" '[11,6,5]'
check "fleet: not-Ready pods are grouped by inner namespace and app name, sorted, with the reason (multi-container pods use the container's waiting reason)" \
  "$(fj fleet-mixed '.platform.notReadyPods')" \
  '[{"namespace":"apps","name":"web","count":1,"reason":"ContainersNotReady"},{"namespace":"cert-manager","name":"cert-manager","count":2,"reason":"ContainerCreating, Unschedulable"},{"namespace":"krateo-system","name":"snowplow","count":2,"reason":"CrashLoopBackOff, ImagePullBackOff"}]'
check "fleet: versions are the app.kubernetes.io/version of krateo-system pods only; two replicas on two versions are both shown; a terminating pod's version is not" \
  "$(fj fleet-mixed '.platform.versions')" '{"authn":"0.30.1","frontend":"1.8.2","snowplow":"1.12.59,1.12.60"}'
check "fleet: images come from live pods' container and init container imageIDs, sorted, deduplicated (9 of 13 distinct digests)" \
  "$(fj fleet-mixed '.images | length')" '9'
check "fleet: images of a pod without managed-by, a terminating, Succeeded or Failed pod never appear" \
  "$(fj fleet-mixed '[.images[] | select(test("evil/img|frontend@sha256:7|job@|dead@"))] | length')" '0'
check "fleet: per-composition breakdown is grouped by the preserved composition-id, sorted, with its kind, group and own sorted images" \
  "$(fj fleet-mixed '[.byComposition[] | [.compositionId, .group, .kind, .namespace, (.images | length)]]')" \
  '[["00000000-0000-0000-0000-000000000009","composition.krateo.io","Db","apps",1],["11111111-1111-1111-1111-111111111111","composition.krateo.io","Web","apps",3]]'
check "fleet: a pod with no kind or group label gives empty strings, never null" \
  "$(echo '{"childFleet":{"items":[{"metadata":{"labels":{"vcluster.loft.sh/managed-by":"a","krateo.io/composition-id":"c"}},"status":{"phase":"Running"}}]}}' | jq -c "$fleet_filter" | jq -c '.byComposition[0] | [.group, .kind]')" '["",""]'
check "fleet: the key order of a by-composition entry is fixed" \
  "$(fj fleet-mixed '.byComposition[0] | keys_unsorted')" '["compositionId","group","kind","namespace","images"]'
check "fleet: a pod without managed-by never joins a composition, even with a composition-id" \
  "$(fj fleet-mixed '[.byComposition[].compositionId] | index("99999999-9999-9999-9999-999999999999")')" 'null'
check "fleet: the same pods in another order give byte-identical output" "$(fleet fleet-mixed)" "$(fleet fleet-mixed-shuffled)"
check "fleet: an unresolved .childFleet (stage failed) gives a well-formed empty answer, not an error" "$(echo '{}' | jq -c "$fleet_filter" | jq -c '.platform.total')" '0'

# caps: 70 distinct images, 70 compositions, 20 images in one composition, 60 not-ready app groups
mk() { # jq program building a PodList items array
  jq -nc "{childFleet:{items:($1)}}"
}
many_images=$(mk "[range(70) as \$i | {metadata:{labels:{\"vcluster.loft.sh/managed-by\":\"a\"}},status:{phase:\"Running\",conditions:[{type:\"Ready\",status:\"True\"}],containerStatuses:[{imageID:(\"r/i@sha256:\" + ((100000+\$i)|tostring|.[1:]) + (\"0\"*59))}]}}]")
check "fleet: images are capped at 64" "$(echo "$many_images" | jq -c "$fleet_filter" | jq '.images | length')" '64'
many_comps=$(mk "[range(70) as \$i | {metadata:{labels:{\"vcluster.loft.sh/managed-by\":\"a\",\"krateo.io/composition-id\":((100000+\$i)|tostring)}},status:{phase:\"Running\",conditions:[{type:\"Ready\",status:\"True\"}],containerStatuses:[{imageID:(\"r/i@sha256:\" + ((100000+\$i)|tostring|.[1:]) + (\"0\"*59))}]}}]")
check "fleet: compositions are capped at 64" "$(echo "$many_comps" | jq -c "$fleet_filter" | jq '.byComposition | length')" '64'
one_comp=$(mk "[range(20) as \$i | {metadata:{labels:{\"vcluster.loft.sh/managed-by\":\"a\",\"krateo.io/composition-id\":\"c\"}},status:{phase:\"Running\",conditions:[{type:\"Ready\",status:\"True\"}],containerStatuses:[{imageID:(\"r/i@sha256:\" + ((100000+\$i)|tostring|.[1:]) + (\"0\"*59))}]}}]")
check "fleet: one composition's images are capped at 16" "$(echo "$one_comp" | jq -c "$fleet_filter" | jq '.byComposition[0].images | length')" '16'
many_bad=$(mk "[range(60) as \$i | {metadata:{labels:{\"vcluster.loft.sh/managed-by\":\"a\",\"vcluster.loft.sh/namespace\":\"n\",\"app.kubernetes.io/name\":(\"app\"+(\$i|tostring))}},status:{phase:\"Pending\"}}]")
check "fleet: not-Ready groups are capped at 50, the count is not" "$(echo "$many_bad" | jq -c "$fleet_filter" | jq -c '[(.platform.notReadyPods|length), .platform.notReady]')" '[50,60]'

# planted controls: with the managed-by guard cut out of the filter the exclusion checks MUST fail, so they can fail.
planted="${fleet_filter/'(.metadata.labels["vcluster.loft.sh/managed-by"] // "") != ""'/true}"
[ "$planted" != "$fleet_filter" ] || { echo "FAIL planted control: the managed-by guard text was not found in the filter"; fail=1; }
check "planted: without the managed-by guard the stranger pod IS counted (control: the exclusion check can fail)" \
  "$(jq -c "$planted" "$here/fixtures/fleet-mixed.json" | jq -c '.platform.total')" '12'
planted2="${fleet_filter/'.metadata.deletionTimestamp == null'/true}"
[ "$planted2" != "$fleet_filter" ] || { echo "FAIL planted control: the deletionTimestamp guard text was not found"; fail=1; }
check "planted: without the terminating guard the terminating pod IS counted" \
  "$(jq -c "$planted2" "$here/fixtures/fleet-mixed.json" | jq -c '.platform.total')" '12'

# statusDataTemplate expressions the installer declares, verbatim in docs/child-composition-status.md.
fdoc="$repo/docs/child-composition-status.md"
fexpr() { # file api-json
  local out; out=$(jq -nc --argjson a "$2" '{api:$a}' | jq -c "$(cat "$here/$1")"); printf '%s' "${out:-<no output>}"
}
fapi() { jq -nc --arg n "${2-acme}" --argjson f "$(fleet "$1")" '{vcluster:{name:$n}, childFleet:$f}'; }
check "expr: images projects the stage's list" "$(fexpr fleet-images-expression.jq "$(fapi fleet-mixed)" | jq 'length')" '9'
check "expr: by-composition projects the stage's list" "$(fexpr fleet-bycomposition-expression.jq "$(fapi fleet-mixed)" | jq 'length')" '2'
check "expr: platform projects the stage's object" "$(fexpr fleet-platform-expression.jq "$(fapi fleet-mixed)" | jq -c '.total')" '11'
for e in images bycomposition platform; do
  check "expr: $e, the vcluster not found yet -> no output (never a false zero)" "$(fexpr fleet-$e-expression.jq "$(fapi fleet-none '')")" '<no output>'
  check "expr: $e, the stage failed (only its errorKey) -> no output" "$(fexpr fleet-$e-expression.jq '{"vcluster":{"name":"acme"},"childFleetError":{"message":"forbidden"}}')" '<no output>'
  check "expr: $e, .api missing -> no output" "$(fexpr fleet-$e-expression.jq '{}')" '<no output>'
  if grep -qF "$(norm < "$here/fleet-$e-expression.jq")" <(norm < "$fdoc"); then echo "ok   docs/child-composition-status.md carries the tested $e expression"
  else echo "FAIL docs/child-composition-status.md does not contain tests/fleet-$e-expression.jq verbatim"; fail=1; fi
done

# Existing output unchanged: the portal stage is byte-identical to the one before the new stages.
check "portal stage path unchanged" \
  "$(yq '.spec.api[] | select(.name == "portal") | .path' "$work/rendered.yaml")" \
  '${ "/apis/gateway.networking.k8s.io/v1/namespaces/" + (.compositionNamespace // "") + "/httproutes?labelSelector=krateo.io%2Fportal-route%3Dtrue%2Ckrateo.io%2Fcomposition-id%3D" + (.compositionId // "") }'

# childAccess (docs/child-access.md): the stage exists only with childAccess.enabled; its filter and the statusDataTemplate expression.
helm template selfservice-status "$work/chart" --namespace krateo-system --set childAccess.enabled=true > "$work/rendered-ca.yaml"
check "childAccess: off, no stage is rendered" "$(yq '.spec.api[] | select(.name == "childAccess") | .name' "$work/rendered.yaml")" ''
ca_filter=$(yq '.spec.api[] | select(.name == "childAccess") | .filter' "$work/rendered-ca.yaml")
[ -n "$ca_filter" ] && [ "$ca_filter" != null ] || { echo "FAIL: no childAccess stage filter rendered with childAccess.enabled"; exit 1; }
cm() { # name observedAt secretName
  jq -nc --arg n "$1" --arg o "$2" --arg s "$3" '{metadata:{name:$n},data:({version:"v1",identity:"showback-reader",secretKey:"kubeconfig",secretName:$s,observedAt:$o})}'
}
ca_items() { jq -nc --argjson i "$1" '{childAccess:{items:$i}}'; }
check "childAccess: one installed credential -> the contract object" \
  "$(ca_items "[$(cm acme-child-access-state 2026-12-14T08:00:00Z acme-child-access)]" | jq -c "$ca_filter")" \
  '{"version":"v1","secretRef":{"name":"acme-child-access","key":"kubeconfig"},"identity":"showback-reader","observedAt":"2026-12-14T08:00:00Z"}'
check "childAccess: state written but no credential installed yet (observedAt empty) -> null" \
  "$(ca_items "[$(cm acme-child-access-state '' acme-child-access)]" | jq -c "$ca_filter")" 'null'
check "childAccess: no ConfigMap -> null" "$(ca_items '[]' | jq -c "$ca_filter")" 'null'
check "childAccess: stage absent from the input -> null" "$(echo '{}' | jq -c "$ca_filter")" 'null'
caexpr() { local out; out=$(jq -nc --argjson a "$1" '{api:$a}' | jq -c "$(cat "$here/child-access-expression.jq")"); printf '%s' "${out:-<no output>}"; }
check "childAccess expr: an object is projected" "$(caexpr "{\"childAccess\":$(ca_items "[$(cm a 2026-12-14T08:00:00Z s)]" | jq -c "$ca_filter")}" | jq -c .identity)" '"showback-reader"'
check "childAccess expr: null (no credential yet) -> no output, never a false value" "$(caexpr '{"childAccess":null}')" '<no output>'
check "childAccess expr: the stage failed (only its errorKey) -> no output" "$(caexpr '{"childAccessError":{"message":"forbidden"}}')" '<no output>'
check "childAccess expr: .api missing -> no output" "$(caexpr '{}')" '<no output>'
cadoc="$repo/docs/child-access.md"
if grep -qF "$(norm < "$here/child-access-expression.jq")" <(norm < "$cadoc"); then echo "ok   docs/child-access.md carries the tested expression"
else echo "FAIL docs/child-access.md does not contain tests/child-access-expression.jq verbatim"; fail=1; fi
exit $fail
