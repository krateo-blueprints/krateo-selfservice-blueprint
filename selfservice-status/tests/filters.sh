#!/usr/bin/env bash
# Runs the RESTAction's own jq filters, extracted from the rendered chart, against fixture JSON, and the
# statusDataTemplate expression the installer must declare (health-expression.jq; component-entry.sh fails if the entry file drifts from it).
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
check "vcluster: release-name label wins over metadata.name; no annotation or timestamp gives null expected and empty createdAt" "$(vc vcluster-one)" '{"name":"acme","createdAt":"","expected":null}'
check "vcluster: falls back to metadata.name"               "$(vc vcluster-no-release-label)" '{"name":"acme","createdAt":"","expected":null}'
check "vcluster: none found gives an empty name"            "$(vc vcluster-none)" '{"name":"","createdAt":"","expected":null}'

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

# The projected value must validate against the schema the installer entry declares (component-entry file):
# object, ready boolean, reason and message strings, nothing required ({} is the ready verdict).
valid='type == "object" and ((has("ready") | not) or (.ready | type) == "boolean") and ((has("reason") | not) or (.reason | type) == "string") and ((has("message") | not) or (.message | type) == "string")'
bad=0; n=0
for h in null "$not_ready" '{}'; do for p in pods-none pods-frontend-missing pods-snowplow-notready pods-authn-and-snowplow-notready pods-all-ready; do
  out=$(health "$h" "$(api vcluster-one "$p")")
  [ "$out" = "<no output>" ] && continue
  n=$((n+1)); [ "$(printf '%s' "$out" | jq "$valid")" = true ] || { bad=$((bad+1)); echo "  invalid: $out"; }
done; done
check "expr: every projected value validates against the declared schema ($n sampled)" "$bad" '0'
# The entry itself (expressions, schema, apiRef) is selfservice-status/component-entry/selfservice-krateo.component-entry.yaml and is
# tested by component-entry.sh; the docs point to it and carry no copy.

# ---- childFleet stage: the child's images and platform health, from the synced pods only --------------------------
fleet() { jq -c "$fleet_filter" "$here/fixtures/$1.json"; }
fj()    { fleet "$1" | jq -c "$2"; }
check "fleet: no pods gives empty images, no compositions, zero counts" "$(fleet fleet-none)" \
  '{"images":[],"innerNamespaces":[],"nsLabels":{},"presentApps":[],"byComposition":[],"platform":{"total":0,"ready":0,"notReady":0,"notReadyPods":[],"versions":{}}}'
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

# statusDataTemplate expressions the installer declares (the entry file; component-entry.sh compares them with these files).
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

# ---- the console state the chart writes on the Vcluster (annotation selfservice.krateo.io/console) ------------------------------------
check "console: the four values come through" "$(vc vcluster-console | jq -c .console)" '{"clientId":"child-acme.dev-os","found":"yes","written":"gold","confirmed":"gold"}'
check "console: only the four keys are copied, whatever else the annotation holds" "$(vc vcluster-console-extra-keys | jq -c '.console | keys')" '["clientId","confirmed","found","written"]'
check "console: a planted secret in the annotation appears nowhere in the stage's output" "$(vc vcluster-console-extra-keys | grep -c PLANTED-SECRET-VALUE || true)" '0'
check "console: an annotation that is not JSON gives no console key (never an ok)" "$(vc vcluster-console-garbage | jq -c 'has("console")')" 'false'
check "console: no annotation gives no console key" "$(vc vcluster-expected-portal | jq -c 'has("console")')" 'false'
console_expr=$(cat "$here/console-expression.jq")
cexpr() { printf '%s' "$1" | jq -c "$console_expr" 2>&1 | grep . || echo '<no output>'; }
check "console expr: the stage's console object is the status value" "$(cexpr "{\"api\":{\"vcluster\":$(vc vcluster-console)}}")" '{"clientId":"child-acme.dev-os","found":"yes","written":"gold","confirmed":"gold"}'
check "console expr: no console object -> no output (not measured, never ok)" "$(cexpr "{\"api\":{\"vcluster\":$(vc vcluster-expected-portal)}}")" '<no output>'
check "console expr: the stage failed (only its errorKey) -> no output" "$(cexpr '{"api":{"vclusterError":{"message":"forbidden"}}}')" '<no output>'

# ---- the owner's account was deleted (annotation selfservice.krateo.io/owner-membership) -----------------------------------------------
check "ownerMembership: the sentence comes through" "$(vc vcluster-owner-retired | jq -r .ownerMembership)" "the owner's account was deleted; no membership is written"
check "ownerMembership: no annotation gives no key" "$(vc vcluster-console | jq -c 'has("ownerMembership")')" 'false'
owner_expr=$(cat "$here/owner-membership-expression.jq")
check "ownerMembership expr: the stage's sentence is the status value" "$(printf '{"api":{"vcluster":%s}}' "$(vc vcluster-owner-retired)" | jq -r "$owner_expr")" "the owner's account was deleted; no membership is written"
check "ownerMembership expr: absent -> no output" "$(printf '{"api":{"vcluster":%s}}' "$(vc vcluster-console)" | jq -c "$owner_expr" | grep . || echo '<no output>')" '<no output>'

# ---- the expected parts (the Vcluster's annotation) and the cause (childCause) -----------------------------------------------------
check "vcluster: the annotation gives the expected parts and the creation time" "$(vc vcluster-expected-portal)" \
  '{"name":"acme","createdAt":"2026-12-22T08:00:00Z","expected":["frontend","authn","snowplow"]}'
check "vcluster: the annotation '-' means none are expected" "$(vc vcluster-expected-none | jq -c .expected)" '[]'
check "vcluster: a list of two is a list of two" "$(vc vcluster-expected-two | jq -c .expected)" '["authn","snowplow"]'
check "fleet: presentApps are the app names of the live pods, sorted" "$(fj fleet-mixed .presentApps | jq -c 'index("frontend") != null and index("authn") != null and index("snowplow") != null')" 'true'

cause_filter=$(stage_filter childCause)
[ -n "$cause_filter" ] && [ "$cause_filter" != null ] || { echo "FAIL: no childCause stage filter rendered"; exit 1; }
# one ConfigMap as vcluster's syncer leaves it on the host: the translated object plus its object-name/object-namespace annotations
cmap() { # data-json [object-name] [object-namespace]
  jq -nc --argjson d "$1" --arg n "${2-installer-cause}" --arg ns "${3-krateo-system}" '{metadata:{name:"installer-cause-x-acme",annotations:{"vcluster.loft.sh/object-name":$n,"vcluster.loft.sh/object-namespace":$ns}},data:$d}'
}
cause_in() { jq -nc --argjson i "$1" '{childCause:{items:$i}}'; }
cause() { cause_in "[$(cmap "$@")]" | jq -c "$cause_filter"; }
now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
old_iso=$(date -u -r $(( $(date +%s) - 900 )) +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '-15 min' +%Y-%m-%dT%H:%M:%SZ)
dns_msg='chart could not be read: failed to resolve reference ghcr.io/krateo-platformops/charts/installer:0.3.957: dial tcp: lookup ghcr.io on 10.96.0.10:53: server misbehaving'
good=$(jq -nc --arg m "$dns_msg" --arg t "$now_iso" '{state:"notReady",source:"CompositionDefinition/installer",reason:"Unavailable",message:$m,observedAt:$t}')
check "cause: the reporter's ConfigMap gives state, source, reason, message and time, the message intact" "$(cause "$good")" "$(jq -nc --arg m "$dns_msg" --arg t "$now_iso" '{state:"notReady",source:"CompositionDefinition/installer",reason:"Unavailable",message:$m,observedAt:$t}')"
check "cause: a ConfigMap with another object name is not the reporter's" "$(cause "$good" some-other)" 'null'
check "cause: a ConfigMap from another inner namespace is not the reporter's" "$(cause "$good" installer-cause kube-system)" 'null'
check "cause: no ConfigMap at all -> null" "$(cause_in '[]' | jq -c "$cause_filter")" 'null'
check "cause: the stage absent from the input -> null" "$(echo '{}' | jq -c "$cause_filter")" 'null'
check "cause: a ConfigMap the reporter has not written yet (no data) -> null" "$(jq -nc '{childCause:{items:[{metadata:{annotations:{"vcluster.loft.sh/object-name":"installer-cause","vcluster.loft.sh/object-namespace":"krateo-system"}}}]}}' | jq -c "$cause_filter")" 'null'
check "cause: a state it does not know is reported as unknown, never as ok" "$(cause '{"state":"fine","message":"x"}' | jq -c .state)" '"unknown"'
check "cause: a time that is not an RFC3339 UTC time is dropped" "$(cause '{"state":"notReady","message":"x","observedAt":"yesterday"}' | jq -c .observedAt)" '""'

# Safety of what reaches a tenant's status. Every planted secret must be gone; the useful words must stay.
leaks=0
safe_check() { # description, raw message, a string that must NOT survive, a string that must survive
  local out; out=$(cause "$(jq -nc --arg m "$2" '{state:"notReady",source:"s",reason:"r",message:$m,observedAt:"2026-12-22T08:00:00Z"}')" | jq -r .message)
  if printf '%s' "$out" | grep -qF -- "$3"; then echo "FAIL $1: the secret survived: $out"; fail=1
  elif [ -n "${4-}" ] && ! printf '%s' "$out" | grep -qF -- "$4"; then echo "FAIL $1: the useful text was lost: $out"; fail=1
  else echo "ok   $1"; fi
}
safe_check "cause safe: user:password in a registry address" "failed to fetch oci://deploy:s3cr3tPassw0rd@ghcr.io/org/chart: 401 unauthorized" "s3cr3tPassw0rd" "401 unauthorized"
safe_check "cause safe: a user without a password in an address" "pull https://tokenvalue123456@registry.example.test/v2/ failed" "tokenvalue123456" "registry.example.test"
safe_check "cause safe: a token in a URL query" "GET https://reg.example.test/v2/token?service=reg&access_token=abcDEF123456xyz&scope=pull denied" "abcDEF123456xyz" "denied"
safe_check "cause safe: an api_key in a URL query" "GET https://x.example.test/a?api_key=SuperSecretKey99 failed" "SuperSecretKey99" "failed"
safe_check "cause safe: Bearer token" "Authorization: Bearer abc.def-ghi_jkl123456789 rejected" "abc.def-ghi_jkl123456789" "rejected"
safe_check "cause safe: Basic credentials" "sent Basic dXNlcjpwYXNzd29yZDEyMw== to registry" "dXNlcjpwYXNzd29yZDEyMw" "to registry"
# Secret-shaped values are built at run time from pieces, so that no complete token stands in the source (secret scanners read it).
jh="ey""Jhbgc"; jp="ey""Jzd"; jwt="${jh}iOiJSUzI1NiJ9.${jp}WIiOiIxMjM0NTY3ODkwIn0.c2lnbmF0dXJlMTIz"
safe_check "cause safe: a JWT" "token $jwt was refused" "${jp}WIiOiIxMjM0NTY3ODkwIn0" "was refused"
gh="gh""p_"; ghtok="${gh}abcdefghijklmnopqrstuvwxyz0123456789"
safe_check "cause safe: a GitHub token" "pull with $ghtok failed" "${gh}abcdefghijkl" "failed"
safe_check "cause safe: password=value" "login failed password=hunter2hunter2 for user" "hunter2hunter2" "login failed"
safe_check "cause safe: a long hex string" "digest 0123456789abcdef0123456789abcdef0123456789abcdef not found" "0123456789abcdef0123456789abcdef" "not found"
safe_check "cause safe: a long opaque token" "cannot use credential AbCdEfGhIjKlMnOpQrStUvWxYz0123456789AbCd+ rejected" "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789AbCd" "rejected"
safe_check "cause safe: an escaped ampersand (JSON text) before a token" 'GET /x?a=1\u0026token=secretvalue12345 failed' "secretvalue12345" "failed"
safe_check "cause safe: a path with a long name stays readable" "chart oci://ghcr.io/krateo-platformops/charts/otel-collector-tailsampling could not be read" "XXXXXX-never" "otel-collector-tailsampling"
check "cause safe: the real DNS message passes unchanged (the words an administrator needs)" "$(cause "$good" | jq -r .message)" "$dns_msg"
check "cause safe: control characters and line breaks become spaces, plain text only" \
  "$(cause "$(jq -nc '{state:"notReady",message:"line one\nline\ttwo\u0000\u001b[31mred\u007f end"}')" | jq -c .message)" '"line one line two [31mred end"'
long=$(printf 'word %.0s' $(seq 1 400))
check "cause safe: a very long text is cut at 500 characters and says so" "$(cause "$(jq -nc --arg m "$long" '{state:"notReady",message:$m}')" | jq -r '.message | [length, (.[-3:])] | @csv')" '503,"..."'
check "cause safe: a very long reason and source are cut at 80" "$(cause "$(jq -nc --arg r "$(printf 'ab %.0s' $(seq 1 100))" '{state:"notReady",reason:$r,source:$r,message:"m"}')" | jq -c '[(.reason|length),(.source|length)]')" '[83,83]'
# The cause never carries a rejected value (an error can repeat the rejected object after "Invalid value:"): the field and the reason stay.
vals_check() { # description, raw message, a string that must NOT survive, a string that must survive
  safe_check "$1" "$2" "$3" "$4"
}
vals_check "cause values: a base64 value after Invalid value is not shown, the field is" 'Secret "app-creds" is invalid: data[token]: Invalid value: "Y2hhcnQtdGVzdC1pbnZlbnRlZC12YWx1ZS1ub3QtcmVhbC0wMTIzNDU2Nzg5": illegal base64 data' "Y2hhcnQtdGVzdC1pbnZlbnRlZC12YWx1ZS1ub3Q" 'data[token]'
vals_check "cause values: a plain-text value after Invalid value is not shown" 'Secret "app-creds" is invalid: stringData: Invalid value: {"note":"plain-invented-17"}' "plain-invented-17" 'stringData'
vals_check "cause values: a pod template after cannot unmarshal is not shown" 'PodSpec.spec.template.spec.containers: json: cannot unmarshal string into Go struct field of type []v1.Container, value {"name":"web","env":[{"name":"K","value":"invented-unmarshal-31"}]}' "invented-unmarshal-31" 'PodSpec.spec.template.spec.containers'
vals_check "cause values: a merge conflict with an object is not shown" 'cannot patch "web" with kind Deployment: conflict with "helm": {"spec":{"template":{"spec":{"containers":[{"env":[{"name":"K","value":"invented-conflict-47"}]}]}}}}' "invented-conflict-47" 'cannot patch "web"'
for ord in "image can't be pulled: ghcr.io/example/app:1.2.3 not found" "waiting for the installer to become ready" "quota exceeded: requested cpu=2, used cpu=7, limited cpu=8"; do
  check "cause values: ordinary text stays word for word: ${ord:0:30}" "$(cause "$(jq -nc --arg m "$ord" '{state:"notReady",message:$m}')" | jq -r .message)" "$ord"
done
check "cause values: reason and source carry no value either" \
  "$(cause "$(jq -nc '{state:"notReady",source:"Installer/x {\"a\":\"invented-src-71\"}",reason:"Invalid value: invented-reason-83",message:"m"}')" | jq -c '[.source,.reason]' | grep -c 'invented-' || true)" '0'
# planted control: without the redaction the old text lets the value through
planted_v="${cause_filter/'| redact'/}"
[ "$planted_v" != "$cause_filter" ] || { echo "FAIL planted control: the redact call was not found in the childCause filter"; fail=1; }
check "planted: without the redaction a value after Invalid value IS shown (control: the values test can fail)" \
  "$(cause_in "[$(cmap "$(jq -nc '{state:"notReady",message:"x: Invalid value: {\"p\":\"invented-pw-5\"}"}')")]" | jq -c "$planted_v" | jq -r .message | grep -c invented-pw-5 || true)" '1'

# planted control: with the user-info mask cut out of the filter, the secret in an address MUST survive, so the test above can fail.
planted_c="${cause_filter/'| gsub("://[^/\\s@]+@"; "://***@")'/}"
[ "$planted_c" != "$cause_filter" ] || { echo "FAIL planted control: the user-info mask text was not found in the childCause filter"; fail=1; }
check "planted: without the user-info mask the password in an address IS shown (control: the mask test can fail)" \
  "$(cause_in "[$(cmap "$(jq -nc '{state:"notReady",message:"oci://u:s3cr3tPassw0rd@ghcr.io/x"}')")]" | jq -c "$planted_c" | jq -r .message | grep -c s3cr3tPassw0rd || true)" '1'
planted_t="${cause_filter/'| gsub("[0-9a-fA-F]{32,}"; "***")'/}"
[ "$planted_t" != "$cause_filter" ] || { echo "FAIL planted control: the hex mask text was not found"; fail=1; }
check "planted: without the long-hex mask a digest-like secret IS shown" \
  "$(cause_in "[$(cmap "$(jq -nc '{state:"notReady",message:"k 0123456789abcdef0123456789abcdef0123"}')")]" | jq -c "$planted_t" | jq -r .message | grep -c 0123456789abcdef0123456789abcdef || true)" '1'

# health expression with the cause. The expression is the file the installer entry carries (component-entry.sh compares them).
hexpr() { # api-json -> compact output
  local out; out=$(jq -nc --argjson a "$1" '{status:{health:null}, api:$a}' | jq -c "$expr"); printf '%s' "${out:-<no output>}"
}
hapi() { # vcluster-fixture pods-fixture cause-json
  jq -nc --argjson v "$(vc "$1")" --argjson p "$(pods "$2")" --argjson c "${3-null}" '{vcluster:$v, childPods:$p} + (if $c == null then {} else {childCause:$c} end)'
}
hmsg() { jq -r '.message' ; }
check "health: a fresh cause is appended, with the hint for a name that does not resolve" \
  "$(hexpr "$(hapi vcluster-expected-portal pods-none "$(cause "$good")")" | hmsg)" \
  "child portal not ready: frontend has no pod yet, authn has no pod yet, snowplow has no pod yet. Cause: CompositionDefinition/installer is Unavailable: $dns_msg. Hint: check tenant-isolation nodeResolverCIDRs and outgoing port 443."
check "health: the hint never replaces the message (both present)" \
  "$(hexpr "$(hapi vcluster-expected-portal pods-none "$(cause "$good")")" | hmsg | grep -c "server misbehaving.*Hint: check")" '1'
for m in "no such host" "dial tcp 1.2.3.4:443: i/o timeout"; do
  check "health: the hint also for '$m'" \
    "$(hexpr "$(hapi vcluster-expected-portal pods-none "$(cause "$(jq -nc --arg m "x: $m" --arg t "$now_iso" '{state:"notReady",source:"s",reason:"r",message:$m,observedAt:$t}')")")" | hmsg | grep -c 'Hint: check tenant-isolation nodeResolverCIDRs')" '1'
done
check "health: no hint for a cause that is not about the network" \
  "$(hexpr "$(hapi vcluster-expected-portal pods-none "$(cause "$(jq -nc --arg t "$now_iso" '{state:"notReady",source:"s",reason:"r",message:"401 unauthorized",observedAt:$t}')")")" | hmsg | grep -c Hint || true)" '0'
stale=$(jq -nc --arg m "$dns_msg" --arg t "$old_iso" '{state:"notReady",source:"CompositionDefinition/installer",reason:"Unavailable",message:$m,observedAt:$t}')
check "health: a cause older than 5 minutes is shown as last known, with the time it was read" \
  "$(hexpr "$(hapi vcluster-expected-portal pods-none "$(cause "$stale")")" | hmsg | grep -c "Last known cause (read $old_iso, not refreshed since): CompositionDefinition/installer is Unavailable")" '1'
check "health: a cause without a usable time is last known too, never current" \
  "$(hexpr "$(hapi vcluster-expected-portal pods-none "$(cause "$(jq -nc --arg m x '{state:"notReady",source:"s",reason:"r",message:$m,observedAt:"bad"}')")")" | hmsg | grep -c "Last known cause (read at an unknown time")" '1'
check "health: the reporter says ok -> no cause text, the pods message only" \
  "$(hexpr "$(hapi vcluster-expected-portal pods-none "$(cause "$(jq -nc --arg t "$now_iso" '{state:"ok",message:"",observedAt:$t}')")")" | hmsg)" \
  "child portal not ready: frontend has no pod yet, authn has no pod yet, snowplow has no pod yet"
check "health: the reporter says unknown (installer not created yet) -> its message, labelled Installer" \
  "$(hexpr "$(hapi vcluster-expected-portal pods-none "$(cause "$(jq -nc --arg t "$now_iso" '{state:"unknown",source:"CompositionDefinition/installer",reason:"NotCreated",message:"the child installer CompositionDefinition does not exist yet",observedAt:$t}')")")" | hmsg | grep -c "Installer: the child installer CompositionDefinition does not exist yet")" '1'
check "health: no reporter output at all -> the same message as before plus since when the child was created" \
  "$(hexpr "$(hapi vcluster-expected-portal pods-none)" | hmsg)" \
  "child portal not ready: frontend has no pod yet, authn has no pod yet, snowplow has no pod yet (child created 2026-12-22T08:00:00Z; no cause reported)"
check "health: pods exist but one is not Ready, no reporter output -> exactly the old message, no 'child created'" \
  "$(hexpr "$(hapi vcluster-expected-portal pods-snowplow-notready)" | hmsg)" "child portal not ready: snowplow is not Ready"
check "health: no reporter output and no creation time -> exactly the old message" \
  "$(hexpr "$(hapi vcluster-one pods-none)" | hmsg)" "child portal not ready: frontend has no pod yet, authn has no pod yet, snowplow has no pod yet"
check "health: the cause stage failed (only its errorKey) -> as if no cause was reported" \
  "$(hexpr "$(hapi vcluster-expected-portal pods-none | jq -c '. + {childCauseError:{message:"forbidden"}}')" | hmsg)" \
  "child portal not ready: frontend has no pod yet, authn has no pod yet, snowplow has no pod yet (child created 2026-12-22T08:00:00Z; no cause reported)"
check "health: all parts Ready -> {} whatever the cause says (the cause never decides readiness)" \
  "$(hexpr "$(hapi vcluster-expected-portal pods-all-ready "$(cause "$good")")")" '{}'
check "health: a forged cause cannot make a not-ready child ready" \
  "$(hexpr "$(hapi vcluster-expected-portal pods-none "$(cause "$(jq -nc --arg t "$now_iso" '{state:"ok",message:"all fine",observedAt:$t}')")")" | jq -c .ready)" 'false'
check "health: the message is capped at 1000 characters" \
  "$(hexpr "$(hapi vcluster-expected-portal pods-none "$(jq -nc --arg m "$(printf 'w%.0s' $(seq 1 450))" --arg t "$now_iso" '{state:"notReady",source:"s",reason:"r",message:$m,observedAt:$t}')")" | jq -r '.message | length <= 1000')" 'true'
check "health: a child with no portal feature (expected '-') and no pods is not held back" \
  "$(hexpr "$(hapi vcluster-expected-none pods-none)")" '{}'
check "health: two expected parts, no pods -> only authn and snowplow are named, frontend is not expected" \
  "$(hexpr "$(hapi vcluster-expected-two pods-none)" | hmsg)" "child portal not ready: authn has no pod yet, snowplow has no pod yet"

# ---- the platform's own pods only: a tenant's app named like a platform part must not stand in for it -----------------------------
check "childPods: platform frontend missing, a Ready pod 'frontend' of the tenant's own namespace does NOT stand in for it" \
  "$(pods pods-own-frontend-masks)" \
  '{"ready":false,"components":{"frontend":"Missing","authn":"Ready","snowplow":"Ready"},"message":"child portal not ready: frontend has no pod yet"}'
check "childPods: platform healthy, a broken pod 'frontend' of the tenant's own namespace does NOT hold it back (control)" \
  "$(pods pods-own-frontend-broken | jq -c '[.ready,.components]')" '[true,{"frontend":"Ready","authn":"Ready","snowplow":"Ready"}]'
check "childPods: pods without the namespace label count as missing" \
  "$(pods pods-no-namespace-label | jq -c '.components')" '{"frontend":"Missing","authn":"Missing","snowplow":"Missing"}'
check "childPods: the control with the label, every part Ready" "$(pods pods-all-ready | jq -c .ready)" 'true'
check "fleet: presentApps do not list the tenant's own 'frontend' when the platform's is missing" \
  "$(fleet fleet-own-frontend-masks | jq -c '.presentApps')" '["authn","coredns","snowplow"]'
check "fleet: presentApps list the platform's frontend (control: the platform's own is present, the tenant's also broken)" \
  "$(fleet fleet-own-frontend-broken | jq -c '.presentApps | index("frontend") != null')" 'true'
check "fleet: pods without the namespace label are not present apps" "$(fleet fleet-no-namespace-label | jq -c '.presentApps')" '[]'
check "vcluster: an EMPTY annotation counts like a missing one (the three defaults), never none" "$(vc vcluster-expected-empty | jq -c .expected)" 'null'
check "health: an empty annotation expects the three parts, so a child with no pods is held back" \
  "$(hexpr "$(hapi vcluster-expected-empty pods-none)" | jq -c .ready)" 'false'
check "health: no portal expected, no pods, no cause -> Ready, as before" "$(hexpr "$(hapi vcluster-expected-none pods-none)")" '{}'
check "health: no portal expected, a FRESH notReady cause -> the cause is in the message and NO ready key is projected at all" \
  "$(hexpr "$(hapi vcluster-expected-none pods-none "$(cause "$(jq -nc --arg t "$now_iso" '{state:"notReady",source:"CompositionDefinition/installer",reason:"Unavailable",message:"chart pull failed",observedAt:$t}')")")" | jq -c '[has("ready"),.message]')" \
  '[false,"no child portal is expected; the child installer reports: Cause: CompositionDefinition/installer is Unavailable: chart pull failed"]'
check "health: no portal expected, a STALE notReady cause -> {} (an old report never speaks)" \
  "$(hexpr "$(hapi vcluster-expected-none pods-none "$(cause "$stale")")")" '{}'

# childPlatform expression with the expected parts
pexpr() { local out; out=$(jq -nc --argjson a "$1" '{api:$a}' | jq -c "$(cat "$here/fleet-platform-expression.jq")"); printf '%s' "${out:-<no output>}"; }
papi() { jq -nc --argjson v "$(vc "$1")" --argjson f "$(fleet "$2")" '{vcluster:$v, childFleet:$f}'; }
check "platform: a child with no pods at all is not healthy: three expected parts missing, installing true" \
  "$(pexpr "$(papi vcluster-expected-portal fleet-none)" | jq -c '[.total,.ready,.notReady,.installing,([.notReadyPods[]|.name]|sort)]')" '[3,0,3,true,["authn","frontend","snowplow"]]'
check "platform: a missing part is listed with the reason NoPod, in the platform namespace" \
  "$(pexpr "$(papi vcluster-expected-portal fleet-none)" | jq -c '.notReadyPods[0]')" '{"namespace":"krateo-system","name":"frontend","count":1,"reason":"NoPod"}'
check "platform: all expected parts have pods -> counts unchanged, installing false" \
  "$(pexpr "$(papi vcluster-expected-portal fleet-mixed)" | jq -c '[.total,.ready,.notReady,.installing]')" '[11,6,5,false]'
check "platform: no portal feature, no pods -> nothing missing, installing false" \
  "$(pexpr "$(papi vcluster-expected-none fleet-none)" | jq -c '[.total,.notReady,.installing]')" '[0,0,false]'
check "platform: no annotation (a Vcluster rendered before it existed) -> the three default parts are expected" \
  "$(pexpr "$(papi vcluster-one fleet-none)" | jq -c '[.total,.notReady,.installing]')" '[3,3,true]'
check "platform: the vcluster not found yet -> no output (never a false zero)" "$(pexpr "$(papi vcluster-none fleet-none)")" '<no output>'
check "platform: one part missing among live pods -> counted once" \
  "$(pexpr "$(jq -nc --argjson v "$(vc vcluster-expected-portal)" --argjson f "$(fleet fleet-mixed | jq -c '.presentApps -= ["authn"]')" '{vcluster:$v, childFleet:$f}')" | jq -c '[.total,.notReady,.installing]')" '[12,6,true]'
check "platform: notReadyPods stays capped at 50 with missing parts added" \
  "$(pexpr "$(jq -nc --argjson v "$(vc vcluster-expected-portal)" --argjson f "$(echo "$many_bad" | jq -c "$fleet_filter")" '{vcluster:$v, childFleet:$f}')" | jq -c '.notReadyPods | length')" '50'
# Mutations of the health expression: each changed expression MUST give a different answer on the case that guards it, or that case is blind.
mut() { # description, text to replace, replacement, api-json, a grep that the ORIGINAL output satisfies and the mutant must not
  local m="${expr/"$2"/"$3"}"
  [ "$m" != "$expr" ] || { echo "FAIL mutation '$1': the text to mutate was not found in the health expression"; fail=1; return; }
  local orig mut_out
  orig=$(jq -nc --argjson a "$4" '{status:{health:null}, api:$a}' | jq -c "$expr" | jq -r .message)
  mut_out=$(jq -nc --argjson a "$4" '{status:{health:null}, api:$a}' | jq -c "$m" | jq -r '.message // "<no output>"')
  if printf '%s' "$orig" | grep -q -- "$5" && ! printf '%s' "$mut_out" | grep -q -- "$5"; then echo "ok   mutation: $1"
  else echo "FAIL mutation '$1': original=[$orig] mutant=[$mut_out]"; fail=1; fi
}
mut "the 5 minute staleness limit removed: a stale cause is shown as current" '> 300' '> 300000000' "$(hapi vcluster-expected-portal pods-none "$(cause "$stale")")" 'Last known cause'
mut "the hint dropped" 'server misbehaving|no such host|i/o timeout' 'never-matches-anything' "$(hapi vcluster-expected-portal pods-none "$(cause "$good")")" 'Hint: check tenant-isolation nodeResolverCIDRs'
mut "the default expected parts removed: an unannotated Vcluster expects nothing" '["frontend", "authn", "snowplow"]' '[]' "$(hapi vcluster-one pods-none)" 'frontend has no pod yet'

check "childPlatform: the tenant's own 'frontend' does not hide the platform's missing one" \
  "$(pexpr "$(papi vcluster-expected-portal fleet-own-frontend-masks)" | jq -c '[.installing,([.notReadyPods[]|select(.reason=="NoPod")|.name])]')" '[true,["frontend"]]'

# ---- the expression never projects ready: true (core-provider reads it as proof when its own check has no evidence) --------------------
never_true() { # an expression text, optionally one more pods fixture name -> "<outputs with ready == true> <inputs that were built> <combinations tried>"
  local ex="$1" bad=0 built=0 total=0 v p c inp out
  for v in vcluster-none vcluster-one vcluster-expected-portal vcluster-expected-none vcluster-expected-two vcluster-expected-empty vcluster-expected-blank; do
    for p in pods-none pods-all-ready pods-frontend-missing pods-snowplow-notready pods-own-frontend-masks pods-own-frontend-broken pods-no-namespace-label ${2-}; do
      for c in null "$(cause "$good")" "$(jq -nc --arg t "$now_iso" '{state:"notReady",source:"s",reason:"r",message:"m",observedAt:$t}')" "$stale" "$(jq -nc --arg t "$now_iso" '{state:"ok",message:"fine",observedAt:$t}')" "$(jq -nc --arg t "$now_iso" '{state:"unknown",message:"u",observedAt:$t}')"; do
        total=$((total+1))
        # An input that could not be built (a missing fixture, a jq failure) is counted as NOT built, never as "no ready: true". The expression's own
        # output may be empty (no vcluster, no pods data): that is its behaviour, not an error.
        inp=$(hapi "$v" "$p" "$c" 2>/dev/null || true)
        if printf "%s" "$inp" | jq -e 'type == "object" and (.vcluster | type == "object") and (.childPods | type == "object")' >/dev/null 2>&1; then built=$((built+1)); else continue; fi
        out=$(jq -nc --argjson a "$inp" '{status:{health:null}, api:$a}' | jq -c "$ex" 2>/dev/null || true)
        if printf '%s' "$out" | jq -e 'type == "object" and .ready == true' >/dev/null 2>&1; then bad=$((bad+1)); fi
      done
    done
  done
  echo "$bad $built $total"
}
nt=$(never_true "$expr")
check "health: over all 294 combinations (7 vcluster x 7 pods x 6 causes) none has ready == true" "${nt%% *}" '0'
check "health: all 294 combinations were really built and evaluated (a fixture error would lower this)" "$(echo "$nt" | cut -d' ' -f2,3)" '294 294'
nb=$(never_true "$expr" pods-does-not-exist)
check "health: planted, a fixture that does not exist is reported as not built, never as clean" "$(echo "$nb" | cut -d' ' -f2,3)" '294 336'
planted="${expr/'{ message: ("no child portal is expected'/'{ ready: true, message: ("no child portal is expected'}"
[ "$planted" != "$expr" ] || { echo "FAIL planted control: text not found"; fail=1; }
[ "$(never_true "$planted" | cut -d' ' -f1)" != 0 ] && echo "ok   planted control: a projected ready: true is caught" || { echo "FAIL planted control: ready: true was NOT caught"; fail=1; }
check "vcluster: a blank annotation (a single space) is the three defaults, not a part named ' '" "$(vc vcluster-expected-blank | jq -c .expected)" 'null'
check "vcluster: names are trimmed, empty names dropped" "$(vc vcluster-expected-spaced | jq -c .expected)" '["authn","snowplow"]'

# mutations of the two stage filters: the namespace requirement removed must be seen
mutf() { # description, filter name (pods|fleet), text to replace, replacement, fixture, jq query on the filter's output that the ORIGINAL answers and the mutant must not
  local f; if [ "$2" = pods ]; then f="$pods_filter"; else f="$fleet_filter"; fi
  local m="${f/"$3"/"$4"}"
  [ "$m" != "$f" ] || { echo "FAIL mutation '$1': the text to mutate was not found in the $2 filter"; fail=1; return; }
  local o x; o=$(jq -c "$f" "$here/fixtures/$5.json" | jq -c "$6"); x=$(jq -c "$m" "$here/fixtures/$5.json" | jq -c "$6")
  if [ "$o" = "true" ] && [ "$x" != "true" ]; then echo "ok   mutation: $1"; else echo "FAIL mutation '$1': original=[$o] mutant=[$x]"; fail=1; fi
}
mutf "childPods: the namespace requirement removed, the tenant's frontend stands in" pods 'and (.metadata.labels["vcluster.loft.sh/namespace"] // "") ==' 'and (.metadata.labels["vcluster.loft.sh/namespace"] // "x") !=' pods-own-frontend-masks '.components.frontend == "Missing"'
mutf "childFleet: the namespace requirement removed from presentApps" fleet 'select(innerns == "krateo-system") | .metadata.labels["app.kubernetes.io/name"]' 'select(true) | .metadata.labels["app.kubernetes.io/name"]' fleet-own-frontend-masks '.presentApps | index("frontend") == null'

exit $fail
