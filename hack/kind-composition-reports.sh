#!/usr/bin/env bash
# Live test of status.reports (docs/composition-images.md) on a throw-away kind cluster that this script creates and deletes, with the real
# authn, snowplow and core-provider. The apiRef and statusDataTemplate the CompositionDefinition gets are lifted from chart/templates/_helpers.tpl,
# not retyped; the update starts from the published composition-images chart and the block of BASE_REF.
#
# Stand-ins: the blueprint is a fixture chart (one Deployment, one report ConfigMap), and the CompositionDefinition is applied by hand instead of
# by a customer platform's installer, which passes both fields through unchanged.
#
# Rows: 1 published version, two instances; 2 the update (first the definition, then the RESTAction): both reports exact, no new Helm revision, no
# recreated pod, no spec change; 3 no write while nothing changes; 4 rights; 5 planted faults (another instance's report, a missing or misspelt label, an empty kind,
# too large, unusual characters, too many, none); 6 a failed read; 7 the way back and the update again.
#
# Needs kind, kubectl, helm, docker, jq, yq (mikefarah v4), git and openssl on PATH, and BASE_REF in the clone (or BASE_HELPERS=<file>).
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
BASE_REF="${BASE_REF:-origin/main}"
BASE_VERSION="${BASE_VERSION:-0.2.176}"
SNOWPLOW_VERSION="${SNOWPLOW_VERSION:-1.12.100}"
AUTHN_VERSION="${AUTHN_VERSION:-0.114.0}"
CORE_PROVIDER_VERSION="${CORE_PROVIDER_VERSION:-2.13.206}"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
img_busybox=mirror.gcr.io/library/busybox:1.38.0@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5
img_nginx=mirror.gcr.io/library/nginx:1.30.9-alpine@sha256:83cc137be6094da4a311e2882a048eb15d463ff06250f4c05dd611d27468bdce
ocirepo=oci://ghcr.io/krateo-platformops/charts
ns=krateo-system
apps=shop
cluster="comp-reports-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
label=krateo.io/composition-report
red=0

K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
log() { printf '\n== %s  %s\n' "$(date -u +%H:%M:%S)" "$*"; }
check() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1"; echo "     want: $3"; echo "     got:  $2"; red=$((red + 1)); fi; }
# poll <row> <seconds> <command...>: the command's last output is printed when the time is up
poll() {
  local what="$1" end=$((SECONDS + $2)) out=""; shift 2
  while :; do
    if out="$("$@" 2>&1)"; then echo "PASS $what"; return 0; fi
    if [ "$SECONDS" -ge "$end" ]; then echo "FAIL $what (time is up); last output:"; tail -20 <<<"$out"; red=$((red + 1)); return 1; fi
    sleep 3
  done
}
need() { poll "$@" || exit 1; }
cleanup() {
  rc=$?
  stop_watch
  if [ "$rc" -ne 0 ] || [ "$red" -ne 0 ]; then
    echo "######## diagnostics"
    K get pods -A 2>&1 | head -40 || true
    K -n "$ns" get compositiondefinition report-fixture -o yaml 2>&1 | head -150 || true
    K -n "$apps" get reportfixtures.composition.krateo.io -o yaml 2>&1 | head -260 || true
    for d in snowplow core-provider; do echo "-- logs $d"; K -n "$ns" logs "deploy/$d" --tail=40 2>&1 || true; done
  fi
  kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

for t in kind kubectl helm docker jq yq git openssl; do command -v "$t" >/dev/null || { echo "FAIL $t is missing"; exit 1; }; done

# block <_helpers.tpl>: apiRef and statusDataTemplate of a catalogue entry, as the template writes them
block() {
  awk '/^    apiRef:$/{f=1} f&&/^\{\{-     end -\}\}/{exit} f{print}' "$1" | sed "s/{{ \$ciNs | quote }}/$ns/; s/^    //"
}
if [ -n "${BASE_HELPERS:-}" ]; then cp "$BASE_HELPERS" "$work/base.tpl"; else git -C "$repo" show "$BASE_REF:chart/templates/_helpers.tpl" > "$work/base.tpl"; fi
block "$work/base.tpl" > "$work/old.yaml"; block "$repo/chart/templates/_helpers.tpl" > "$work/new.yaml"
check "0. the old entry projects runningImages only" "$(yq -o=json '[.statusDataTemplate[].forPath]' "$work/old.yaml" | jq -c .)" '["runningImages"]'
check "0. the new entry projects three fields" "$(yq -o=json '[.statusDataTemplate[].forPath]' "$work/new.yaml" | jq -c .)" '["runningImages","reports","reportsOmitted"]'
[ "$red" = 0 ] || exit 1

log "kind and the platform parts: authn $AUTHN_VERSION, snowplow $SNOWPLOW_VERSION, core-provider $CORE_PROVIDER_VERSION"
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 180s
K create namespace "$ns"; K create namespace "$apps"
H install authn-crds "$ocirepo/authn-crds" --version "$AUTHN_VERSION" -n "$ns" --wait >/dev/null
openssl genrsa 2048 2>/dev/null | K -n "$ns" create secret generic authn-jwt-signing-key --from-file=private.pem=/dev/stdin >/dev/null
H install authn "$ocirepo/authn" --version "$AUTHN_VERSION" -n "$ns" --wait --timeout 5m \
  --set-string env.OTEL_ENABLED=false --set internal.networkPolicy.enabled=false --set image.pullPolicy=IfNotPresent >/dev/null
H install snowplow-crds "$ocirepo/snowplow-crds" --version "$SNOWPLOW_VERSION" -n "$ns" --wait >/dev/null
H install snowplow "$ocirepo/snowplow" --version "$SNOWPLOW_VERSION" -n "$ns" --wait --timeout 10m \
  --set service.type=ClusterIP --set image.pullPolicy=IfNotPresent --set-string env.OTEL_ENABLED=false \
  --set resources.requests.cpu=100m --set resources.requests.memory=256Mi --set resources.limits.cpu=2 --set resources.limits.memory=2Gi >/dev/null
H install core-provider-crds "$ocirepo/core-provider-crds" --version "$CORE_PROVIDER_VERSION" -n "$ns" --wait >/dev/null
H install core-provider "$ocirepo/core-provider" --version "$CORE_PROVIDER_VERSION" -n "$ns" --wait --timeout 10m \
  --set chartInspector.replicaCount=1 --set chartInspector.podDisruptionBudget.enabled=false \
  --set chartInspector.resources.requests.cpu=100m --set chartInspector.resources.requests.memory=128Mi \
  --set resources.requests.cpu=100m --set resources.requests.memory=256Mi \
  --set cdc.pool.default.resources.requests.cpu=50m --set cdc.pool.default.resources.requests.memory=256Mi \
  --set cdc.resyncInterval=30s >/dev/null

log "the fixture blueprint"
fx="$work/report-fixture"; mkdir -p "$fx/templates" "$work/repo"
cat > "$fx/Chart.yaml" <<'Y'
apiVersion: v2
name: report-fixture
description: One Deployment and one report ConfigMap.
type: application
version: 0.1.0
Y
cat > "$fx/values.yaml" <<'Y'
global: {compositionId: ""}
report: {enabled: true, state: none, message: "", notHeld: ""}
Y
cat > "$fx/values.schema.json" <<'J'
{"$schema":"http://json-schema.org/draft-07/schema#","type":"object","properties":{
 "global":{"type":"object","additionalProperties":true},
 "report":{"type":"object","properties":{"enabled":{"type":"boolean"},"state":{"type":"string"},"message":{"type":"string"},"notHeld":{"type":"string"}}}}}
J
cat > "$fx/templates/all.yaml" <<Y
apiVersion: apps/v1
kind: Deployment
metadata: {name: "{{ .Release.Name }}", namespace: "{{ .Release.Namespace }}"}
spec:
  replicas: 1
  selector: {matchLabels: {app: "{{ .Release.Name }}"}}
  template:
    metadata:
      labels:
        app: "{{ .Release.Name }}"
        krateo.io/composition-id: {{ .Values.global.compositionId | default "" | quote }}
    spec:
      terminationGracePeriodSeconds: 1
      containers:
        - name: c
          image: ${img_busybox}
          command: ["sleep", "1d"]
          resources: {requests: {cpu: 10m, memory: 16Mi}}
{{- if .Values.report.enabled }}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: "{{ .Release.Name }}-tags"
  namespace: "{{ .Release.Namespace }}"
  labels: {krateo.io/composition-report: tags}
data:
  state: {{ .Values.report.state | quote }}
  message: {{ .Values.report.message | quote }}
  notHeld: {{ .Values.report.notHeld | quote }}
{{- end }}
Y
helm package "$fx" -d "$work/repo" >/dev/null
helm repo index "$work/repo" --url "http://fixture-repo.$ns.svc.cluster.local"
K -n "$ns" create configmap fixture-repo --from-file="$work/repo/index.yaml" --from-file="$work/repo/report-fixture-0.1.0.tgz" >/dev/null
K apply -f - >/dev/null <<Y
apiVersion: apps/v1
kind: Deployment
metadata: {name: fixture-repo, namespace: $ns}
spec:
  replicas: 1
  selector: {matchLabels: {app: fixture-repo}}
  template:
    metadata: {labels: {app: fixture-repo}}
    spec:
      containers: [{name: nginx, image: "$img_nginx", volumeMounts: [{name: repo, mountPath: /usr/share/nginx/html}]}]
      volumes: [{name: repo, configMap: {name: fixture-repo}}]
---
apiVersion: v1
kind: Service
metadata: {name: fixture-repo, namespace: $ns}
spec: {selector: {app: fixture-repo}, ports: [{port: 80}]}
Y
K -n "$ns" rollout status deploy/fixture-repo --timeout=3m

definition() { # <block file>: replaces the definition's apiRef and statusDataTemplate, as the installer's own apply does
  { printf 'apiVersion: core.krateo.io/v1alpha1\nkind: CompositionDefinition\nmetadata: {name: report-fixture, namespace: %s}\nspec:\n  chart: {url: "http://fixture-repo.%s.svc.cluster.local", repo: report-fixture, version: "0.1.0"}\n' "$ns" "$ns"
    sed 's/^/  /' "$1"; } | K apply -f - >/dev/null
}
new_chart() { rm -rf "$work/ci"; cp -R "$repo/composition-images" "$work/ci"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/ci/Chart.yaml"; H upgrade composition-images "$work/ci" -n "$ns" >/dev/null; }
old_chart() { H upgrade --install composition-images oci://ghcr.io/krateo-blueprints/charts/composition-images --version "$BASE_VERSION" -n "$ns" >/dev/null; }
I() { K -n "$apps" get reportfixtures.composition.krateo.io "$1" -o json; }
st() { I "$1" | jq -cS ".status | $2"; }
is() { [ "$(st "$1" "$2")" = "$3" ] || { st "$1" "{v: ($2), unrefreshedFields, failedFields}"; return 1; }; }
ready() { [ "$(I "$1" | jq -r '[.status.conditions[]? | select(.type == "Ready")][0].status')" = True ] || { I "$1" | jq -c .status.conditions; return 1; }; }
has_images() { is "$1" '(.runningImages // []) | length' 1; }
instance() { # <name> <report as JSON>
  jq -n --arg n "$1" --arg ns "$apps" --argjson r "$2" '{apiVersion: "composition.krateo.io/v0-1-0", kind: "ReportFixture", metadata: {name: $n, namespace: $ns}, spec: {report: $r}}' | K apply -f - >/dev/null
}

log "1. the published version $BASE_VERSION with two instances in one namespace"
old_chart; definition "$work/old.yaml"
need "1. the definition is Ready" 600 K -n "$ns" wait --for=condition=Ready compositiondefinition/report-fixture --timeout=5s
instance one '{"enabled": true, "state": "requested", "message": "", "notHeld": ""}'
instance two '{"enabled": true, "state": "not-served", "message": "This platform does not apply tags.", "notHeld": "team: not on the platform'"'"'s key list\n(all): the platform'"'"'s key list was not found\n"}'
for i in one two; do need "1. $i is Ready" 600 ready "$i"; need "1. $i has runningImages" 300 has_images "$i"; done
uid_one="$(I one | jq -r .metadata.uid)"; uid_two="$(I two | jq -r .metadata.uid)"
check "1. Krateo stamps composition-id = the instance's UID on the report ConfigMap" \
  "$(K -n "$apps" get configmaps -l "$label" -o json | jq -c '[.items[].metadata.labels["krateo.io/composition-id"]] | sort')" "$(jq -nc --arg a "$uid_one" --arg b "$uid_two" '[$a, $b] | sort')"
check "1. the published version shows no report" "$(st two 'has("reports")')" false

# What an update must leave alone: Helm revisions, the instances' pods and generations, the served versions of the API.
snapshot() {
  { K -n "$apps" get secrets -l owner=helm -o json | jq -c '[.items[].metadata.name] | sort'
    K -n "$apps" get pods -o json | jq -c '[.items[] | [.metadata.name, .metadata.uid, ([.status.containerStatuses[]?.restartCount] | add)]] | sort'
    K -n "$apps" get reportfixtures.composition.krateo.io -o json | jq -c '[.items[] | [.metadata.name, .metadata.uid, .metadata.generation]] | sort'
    K get crd reportfixtures.composition.krateo.io -o json | jq -c '[.spec.versions[] | [.name, .served, .storage]]'; }
}
# The pods that reconcile the instances (one controller per blueprint, or the shared pool), with whether they are ready.
controllers() { K -n "$ns" get pods -o json | jq -c '[.items[] | select(.metadata.name | test("^reportfixtures|cdc")) | [.metadata.name, (.metadata.deletionTimestamp == null), (.status.containerStatuses // [] | all(.ready))]] | sort'; }
sampler=""
watch_controllers() { # <file>: a line with the time whenever that list changes
  ( last=""; while :; do now="$(controllers 2>/dev/null || true)"; if [ "$now" != "$last" ]; then echo "$(date -u +%H:%M:%S) $now"; last="$now"; fi; sleep 1; done ) > "$1" & sampler=$!
}
stop_watch() { [ -z "$sampler" ] || kill "$sampler" 2>/dev/null || true; sampler=""; }
rvs() { K -n "$apps" get reportfixtures.composition.krateo.io -o json | jq -c '[.items[] | [.metadata.name, .metadata.resourceVersion]] | sort'; }
quiet() { local a b; a="$(rvs)"; sleep 120; b="$(rvs)"; [ "$a" = "$b" ] && echo same || { echo "changed $a $b"; }; }   # four resyncs of 30 s
sleep 60; snapshot > "$work/before"; cat "$work/before"
echo "controllers before: $(controllers)"
check "1. control: the published version writes nothing in 120 s while nothing changes" "$(quiet)" same

# The composition's group and what it may do.
group="$(K -n "$ns" get serviceaccounts.serviceaccount.authn.krateo.io -o json | jq -r '[.items[].spec.groups[]? | select(test("^krateo:cdc:reportfixtures"))] | first // empty')"
[ -n "$group" ] || { echo "FAIL no group of the instances' controller"; exit 1; }
may() { K auth can-i "$1" "$2" -n "$3" --as "system:serviceaccount:$ns:probe" --as-group "$group" 2>/dev/null || true; }
check "1. before the update the group can't list ConfigMaps in the instances' namespace" "$(may list configmaps "$apps")" no

# A failed read. core-provider would put the rule back, so it is stopped meanwhile; the instances' controller is another process.
role() { K -n "$apps" get roles -o json | jq -r '[.items[] | select(.rules | any(.resources | index("pods")))][0].metadata.name'; }
no_core_provider() { [ "$(K -n "$ns" get pods -l "$cp_selector" -o json | jq '.items | length')" = 0 ]; }
take_away() { # <resource>
  cp_selector="$(K -n "$ns" get deploy core-provider -o json | jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")')"
  K -n "$ns" scale deploy/core-provider --replicas=0 >/dev/null; need "   (core-provider is stopped)" 180 no_core_provider
  K -n "$apps" get role "$(role)" -o json | jq 'del(.metadata.resourceVersion, .metadata.uid, .metadata.creationTimestamp, .metadata.managedFields)' > "$work/role.json"
  jq --arg x "$1" '.rules |= (map(.resources -= [$x]) | map(select(.resources | length > 0)))' "$work/role.json" | K replace -f - >/dev/null
}
give_back() { K replace -f "$work/role.json" >/dev/null; K -n "$ns" scale deploy/core-provider --replicas=1 >/dev/null; K -n "$ns" rollout status deploy/core-provider --timeout=5m >/dev/null; }
api_state() { I "$1" | jq -r '[.status.conditions[]? | select(.type == "ApiResolved")][0].reason'; }
partial() { [ "$(api_state one)" = ApiPartiallyResolved ] || { api_state one; return 1; }; }

log "1b. MEASURED ONLY: what the published version does with runningImages when its read fails"
images_before="$(st one .runningImages)"
take_away pods
for _ in $(seq 60); do if partial >/dev/null; then break; fi; sleep 3; done
sleep 45
echo "OBSERVED published version, pods read fails: ApiResolved=$(api_state one) runningImages=$(st one '.runningImages // "GONE"') unrefreshedFields=$(st one .unrefreshedFields) before=$images_before"
give_back
for i in one two; do need "1b. $i has runningImages again" 600 has_images "$i"; done
sleep 60; snapshot > "$work/before"

log "2. the update: first the definition (the order in a customer platform), then the RESTAction"
watch_controllers "$work/controllers.txt"; sleep 5; echo "definition applied at $(date -u +%H:%M:%S)"
definition "$work/new.yaml"
crd_has() { [ "$(K get crd reportfixtures.composition.krateo.io -o json | jq '[.spec.versions[] | select(.schema.openAPIV3Schema.properties.status.properties | has("reports"))] | length')" = "$1" ]; }
need "2. the API's status now declares reports" 300 crd_has 1
sleep 75
check "2. new definition with the published RESTAction: no reports yet, and no failed field" "$(st two '[has("reports"), .failedFields]')" '[false,[]]'
new_chart
want_one='[{"kind":"tags","message":"","notHeld":[],"state":"requested","truncated":false}]'
want_two='[{"kind":"tags","message":"This platform does not apply tags.","notHeld":[{"key":"team","reason":"not on the platform'"'"'s key list"},{"key":"(all)","reason":"the platform'"'"'s key list was not found"}],"state":"not-served","truncated":false}]'
need "2. one shows its own report, exactly" 600 is one .reports "$want_one"
need "2. two shows its own report, exactly" 300 is two .reports "$want_two"
check "2. reportsOmitted is 0" "$(st one .reportsOmitted)$(st two .reportsOmitted)" 00
for i in one two; do need "2. $i is Ready" 120 ready "$i"; done
check "2. runningImages is unchanged" "$(st one .runningImages)" "$images_before"
sleep 60; snapshot > "$work/after"
check "2. no new Helm revision, no recreated or restarted pod, no spec change, the same served version" "$(cat "$work/after")" "$(cat "$work/before")"
sed 's/"uid/&/; 1s/v1"/v2"/' "$work/after" > "$work/planted"
check "2. planted control: the comparison sees another revision" "$(cmp -s "$work/planted" "$work/before" && echo same || echo different)" different
stop_watch; echo "OBSERVED controllers during the update (name, not terminating, ready):"; cat "$work/controllers.txt"

log "3. nothing changes: nothing is written"
check "3. no write in 120 s" "$(quiet)" same

log "4. rights"
K -n "$ns" get compositiondefinition report-fixture -o json | jq -c .status.apiRefRBAC
check "4. status.apiRefRBAC: no cluster-wide row, one namespace" "$(K -n "$ns" get compositiondefinition report-fixture -o json | jq -c '.status.apiRefRBAC | [(.clusterWide // []), .namespaces]')" "[[],[\"$apps\"]]"
K -n "$apps" get role "$(role)" -o json | jq -c .rules
check "4. the Role lists pods and configmaps and nothing else" \
  "$(K -n "$apps" get role "$(role)" -o json | jq -c '[([.rules[].resources[]] | unique), ([.rules[].verbs[]] | unique)]')" '[["configmaps","pods"],["list"]]'
check "4. the group may list ConfigMaps in the instances' namespace" "$(may list configmaps "$apps")" yes
check "4. not in another namespace" "$(may list configmaps default)$(may list configmaps "$ns")" nono
check "4. no Secret, no write" "$(may list secrets "$apps")$(may create configmaps "$apps")$(may delete configmaps "$apps")" nonono

log "5. planted faults"
plant() { # <name> <labels as JSON> <data as JSON>
  jq -n --arg n "$1" --arg ns "$apps" --argjson l "$2" --argjson d "$3" '{apiVersion: "v1", kind: "ConfigMap", metadata: {name: $n, namespace: $ns, labels: $l}, data: $d}' > "$work/cm.json"
  K create -f "$work/cm.json" >/dev/null
}
id() { jq -nc --arg u "$1" --arg k "$2" --arg v "$3" '{"krateo.io/composition-id": $u} + (if $k == "" then {} else {($k): $v} end)'; }
bad='{"state":"MUST-NOT-SHOW","message":"","notHeld":""}'
plant a-foreign "$(id 00000000-0000-0000-0000-000000000000 $label tags)" "$bad"
plant a-nolabel "$(id "$uid_one" "" "")" "$bad"
plant a-misspelt "$(id "$uid_one" krateo.io/composition-reports tags)" "$bad"
plant a-noid "{\"$label\": \"tags\"}" "$bad"
plant a-emptykind "$(id "$uid_one" $label "")" "$bad"
plant z-control "$(id "$uid_one" $label control)" '{"state":"none"}'
kinds() { is "$1" '[.reports[].kind]' "$2"; }
need "5. control: a report planted after them does show" 300 kinds one '["control","tags"]'
check "5. another instance's report, a missing, misspelt or empty label and a missing id do not show" "$(st one '.reports | tostring | contains("MUST-NOT-SHOW")')$(st two '.reports | tostring | contains("MUST-NOT-SHOW")')" falsefalse
check "5. two still shows its own report only" "$(st two .reports)" "$want_two"
check "5. a report without message and notHeld is complete" "$(st one '.reports[0]')" '{"kind":"control","message":"","notHeld":[],"state":"none","truncated":false}'
K -n "$apps" delete cm a-foreign a-nolabel a-misspelt a-noid a-emptykind z-control >/dev/null

chars="$(jq -c '.reports.items[0].data | map_values(gsub("\u0000"; ""))' "$repo/composition-images/tests/fixtures/reports-characters.json")"
plant b-chars "$(id "$uid_one" $label chars)" "$chars"
need "5. control characters and bidirectional overrides are gone, the rest is plain text" 300 is one '.reports[0]' \
  '{"kind":"chars","message":"a b[31mred gnpx <b>${ .spec }</b> caffè 😀","notHeld":[{"key":"key","reason":"reason"},{"key":"foo","reason":"\"{}\\"}],"state":"requested","truncated":false}'
K -n "$apps" delete cm b-chars >/dev/null

python3 -I -c 'import json; print(json.dumps({"state": "s" * 1000, "message": "\u00e8" * 200000, "notHeld": "key: reason\n" * 40000}))' > "$work/big.json"
jq --arg u "$uid_one" --arg ns "$apps" '{apiVersion: "v1", kind: "ConfigMap", metadata: {name: "c-big", namespace: $ns, labels: {"krateo.io/composition-id": $u, "krateo.io/composition-report": "big"}}, data: .}' "$work/big.json" > "$work/cm.json"
K create -f "$work/cm.json" >/dev/null
need "5. a report of nearly 1 MB is cut and says so" 300 is one '.reports[0] | [.kind, (.state | length), (.message | length), (.notHeld | length), .truncated]' '["big",40,300,20,true]'
need "5. and the instance stays Ready" 60 ready one
K -n "$apps" delete cm c-big >/dev/null
for n in 1 2 3 4 5 6; do plant "d-$n" "$(id "$uid_one" $label "d$n")" '{"state":"none"}'; done
need "5. five reports show, the other two are counted" 300 is one '[[.reports[].kind], .reportsOmitted]' '[["d1","d2","d3","d4","d5"],2]'
K -n "$apps" delete cm d-1 d-2 d-3 d-4 d-5 d-6 >/dev/null
need "5. they go away again" 300 is one '[.reports, .reportsOmitted]' "[$want_one,0]"
instance three '{"enabled": false}'
need "5. an instance without any report is Ready" 600 ready three
need "5. its reports is an empty list" 300 is three '[.reports, .reportsOmitted]' '[[],0]'

plant t-temp "$(id "$(I three | jq -r .metadata.uid)" $label temp)" '{"state":"none"}'
want_three='[{"kind":"temp","message":"","notHeld":[],"state":"none","truncated":false}]'
need "6. three shows a report that is deleted below" 300 is three .reports "$want_three"

log "6. a failed read keeps the old value and says so; the other field is not affected"
take_away configmaps
poll "6. reports can't be read: ApiResolved says partially" 300 partial || true
K -n "$apps" patch cm "$(K -n "$apps" get cm -l "$label=tags,krateo.io/composition-id=$uid_one" -o jsonpath='{.items[0].metadata.name}')" --type merge -p '{"data":{"state":"changed-meanwhile"}}' >/dev/null
K -n "$apps" delete cm t-temp >/dev/null
sleep 60
check "6. reports keeps the old value and is listed, runningImages is fresh" "$(st one '[.reports, .unrefreshedFields, .failedFields]')" "[$want_one,[\"reports\",\"reportsOmitted\"],[]]"
check "6. a report deleted while the read fails is still shown: unknown is not empty" "$(st three '[.reports, .unrefreshedFields]')" "[$want_three,[\"reports\",\"reportsOmitted\"]]"
check "6. runningImages is still there" "$(st one .runningImages)" "$images_before"
need "6. the instance stays Ready" 60 ready one
give_back
fresh() { is one '[.unrefreshedFields, .reports[0].state != ""]' '[[],true]'; }
need "6. readable again: nothing is listed" 600 fresh
need "6. a successful read that finds nothing gives the empty list" 300 is three '[.reports, .unrefreshedFields]' '[[],[]]'
echo "OBSERVED state after the read works again (the blueprint may have put its own text back): $(st one '.reports[0].state')"
take_away pods
poll "6. pods can't be read: ApiResolved says partially" 300 partial || true
sleep 60
check "6. now runningImages keeps the old value and is listed too" "$(st one '[.runningImages, .unrefreshedFields]')" "[$images_before,[\"runningImages\"]]"
give_back
need "6. readable again" 600 fresh

log "7. the way back, and the update again"
sleep 60; snapshot > "$work/before"
definition "$work/old.yaml"; old_chart
need "7. back: the API's status no longer declares reports" 300 crd_has 0
gone() { is one 'has("reports") or has("reportsOmitted")' false; }
need "7. back: the instance no longer carries reports" 300 gone
for i in one two three; do need "7. back: $i is Ready" 120 ready "$i"; need "7. back: $i has runningImages" 120 has_images "$i"; done
sleep 60; snapshot > "$work/after"
check "7. back: no new Helm revision, no recreated pod" "$(cat "$work/after")" "$(cat "$work/before")"
check "7. back: the group can't list ConfigMaps any more" "$(may list configmaps "$apps")" no
definition "$work/new.yaml"; new_chart
need "7. again: two shows its report" 600 is two .reports "$want_two"
sleep 60; snapshot > "$work/after"
check "7. again: no new Helm revision, no recreated pod" "$(cat "$work/after")" "$(cat "$work/before")"
check "7. again: no write in 120 s" "$(quiet)" same

log "result"
if [ "$red" -ne 0 ]; then echo "RESULT: RED, $red row(s)"; exit 1; fi
echo "RESULT: GREEN"
