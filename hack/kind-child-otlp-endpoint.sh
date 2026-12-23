#!/usr/bin/env bash
# Live proof that a child's snowplow reaches the child's collector. Run by .github/workflows/child-otlp-endpoint-kind.yaml on a throw-away kind cluster.
#
# A tenant's collector is an ordinary Deployment with a Service; nothing listens on the node's address in a child. snowplow's chart default exports to
# http://$(HOST_IP):4318, so before this change every export of a child's snowplow timed out. This script:
#   1. renders THIS checkout's chart (child installer values, default profile) and takes componentValues.snowplow from it;
#   2. runs a collector in a Deployment behind the Service name the profile names (otel-collector-daemonset-local.krateo-system), with an OTLP/HTTP
#      receiver and a debug exporter (the child's real collector exports to ClickHouse, which a runner does not have; the receiver and the Service are
#      the path under test);
#   3. installs the REAL snowplow chart at the version the pinned installer ships, with those values, sends it requests, and waits for a span whose
#      service.name is snowplow in the collector's log;
#   4. planted control: the same snowplow with the chart's own default endpoint (the node's address) delivers NO span within the same time, so the
#      assertion has teeth.
# Needs kind, kubectl, helm, jq, yq, curl, python3 with PyYAML. Run from the repository root with CHART_VERSION stamped (the workflow does).
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"; cd "$root"
cluster="otlp-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
FAILS=0; N=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
step() { printf '\n== %s ==\n' "$*"; }
cleanup() { rc=$?; [ "$rc" -eq 0 ] && [ "$FAILS" -eq 0 ] || { echo "######## diagnostics"; K get pods -A 2>&1 | tail -20; K -n krateo-system logs deploy/collector --tail=40 2>&1 | tail -40; K -n krateo-system describe pod -l app.kubernetes.io/name=snowplow 2>&1 | tail -30; K -n krateo-system logs -l app.kubernetes.io/name=snowplow --tail=30 2>&1 | tail -30; }
  kind delete cluster --name "$cluster" >/dev/null 2>&1; rm -rf "$work"; echo; echo "$N checks, $FAILS failed"; [ "$FAILS" -eq 0 ] && [ "$rc" -eq 0 ]; exit $?; }
trap cleanup EXIT
. "$root/hack/lib-profile.sh"

step "1. the child installer values of this checkout"
profile_chart "$work/chart" --set childKrateo.serviceDesk.platform.baseUrl=https://example.zendesk.com
helm template ci "$work/chart" --set instanceName=ci --set childAdmin.username=ci-admin --set renderPreview=true > "$work/render.yaml" || { echo "render failed"; exit 1; }
python3 -I - "$work/render.yaml" "$work/installer-values.yaml" <<'PY'
import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d.get("kind") == "Vcluster":
        for h in d["spec"]["experimental"]["deploy"]["vcluster"]["helm"]:
            if h["release"]["name"] == "installer":
                open(sys.argv[2], "w").write(h["values"]); sys.exit(0)
sys.exit("no installer release in the rendered Vcluster")
PY
EP=$(yq '.componentValues.snowplow.env.OTEL_EXPORTER_OTLP_ENDPOINT' "$work/installer-values.yaml")
echo "snowplow endpoint in the child's installer values: $EP"
[ "$EP" = "http://otel-collector-daemonset-local.krateo-system.svc:4318" ] && pass "the child's snowplow endpoint is the collector Service" || fail "snowplow endpoint is '$EP'"
[ "$(yq '.componentValues.authn.otel.endpoint' "$work/installer-values.yaml")" = "$EP" ] && pass "authn gets the same endpoint" || fail "authn endpoint differs"
yq '.componentValues.snowplow.env' "$work/installer-values.yaml" > "$work/sp-env.yaml"

step "2. the version of snowplow the pinned installer ships"
ver="$(profile_value childKrateo.installer.version)"
tok="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "https://ghcr.io/token?scope=repository:krateo-platformops/charts/installer:pull" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["token"])')"
dg="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 -H "Authorization: Bearer $tok" -H "Accept: application/vnd.oci.image.manifest.v1+json" "https://ghcr.io/v2/krateo-platformops/charts/installer/manifests/$ver" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["layers"][0]["digest"])')"
mkdir "$work/inst"; curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 -H "Authorization: Bearer $tok" "https://ghcr.io/v2/krateo-platformops/charts/installer/blobs/$dg" -o "$work/inst.tgz" && tar xzf "$work/inst.tgz" -C "$work/inst" || { echo "could not download and unpack the installer chart" >&2; exit 1; }
SPV="$(yq '.components[] | select(.name == "snowplow") | .version' "$work/inst/installer/files/component-pins.min.yaml")"
echo "installer $ver pins snowplow $SPV"; [ -n "$SPV" ] && [ "$SPV" != null ] && pass "snowplow $SPV" || { fail "no snowplow pin"; exit 1; }

step "3. a kind cluster with a collector Deployment behind the Service name"
kind create cluster --name "$cluster" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --kubeconfig "$kc" --wait 180s >/dev/null 2>&1 || { echo "kind create failed"; exit 1; }
K create namespace krateo-system >/dev/null
K apply -f - >/dev/null <<'Y'
apiVersion: v1
kind: ConfigMap
metadata: {name: collector, namespace: krateo-system}
data:
  config.yaml: |
    receivers:
      otlp:
        protocols:
          http: {endpoint: 0.0.0.0:4318}
          grpc: {endpoint: 0.0.0.0:4317}
    exporters:
      debug: {verbosity: detailed}
    service:
      telemetry: {metrics: {level: none}}
      pipelines:
        traces: {receivers: [otlp], exporters: [debug]}
        metrics: {receivers: [otlp], exporters: [debug]}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: collector, namespace: krateo-system}
spec:
  replicas: 1
  selector: {matchLabels: {app: collector}}
  template:
    metadata: {labels: {app: collector}}
    spec:
      containers:
        - name: otelcol
          image: mirror.gcr.io/otel/opentelemetry-collector-contrib:0.116.1@sha256:d0ebf65280da2e1b1491d1b93648281afd353d4b9ea19160090303cec9a233bd
          args: ["--config=/etc/otel/config.yaml"]
          volumeMounts: [{name: cfg, mountPath: /etc/otel}]
          ports: [{containerPort: 4318}, {containerPort: 4317}]
      volumes: [{name: cfg, configMap: {name: collector}}]
---
apiVersion: v1
kind: Service
metadata: {name: otel-collector-daemonset-local, namespace: krateo-system}
spec:
  selector: {app: collector}
  ports: [{name: otlp-grpc, port: 4317}, {name: otlp-http, port: 4318}]
Y
K -n krateo-system rollout status deploy/collector --timeout=180s >/dev/null && pass "the collector Deployment is up" || fail "collector did not start"

step "4. snowplow with the child's values: a request creates a span in the collector"
sp_install() { # sp_install <name> <values file>
  H install "$1" oci://ghcr.io/krateo-platformops/charts/snowplow --version "$SPV" -n krateo-system -f "$2" --set resources.requests.cpu=50m --set resources.requests.memory=128Mi --set resources.limits.cpu=2 --set resources.limits.memory=2Gi >"$work/$1.log" 2>&1
}
sp_request() { # sp_request <host> <port>: real routes from a pod; fails unless some request got an HTTP answer. /list and /call are traced (only /health and /readyz are not); no token gives 4xx, which still creates a span.
  K -n krateo-system run "curl-$RANDOM" --rm -i --restart=Never --image=mirror.gcr.io/curlimages/curl:8.11.1@sha256:c1fe1679c34d9784c1b0d1e5f62ac0a79fca01fb6377cdd33e90473c6f9f9a69 -- sh -c "for i in 1 2 3 4 5 6; do for u in list call; do curl -s -o /dev/null -m 5 -w '%{http_code} ' http://$1:$2/\$u; done; sleep 1; done; echo" > "$work/req.out" 2>&1
  tail -2 "$work/req.out"
  grep -qE '(^| )[1-5][0-9][0-9]( |$)' "$work/req.out" || { fail "no request got an HTTP answer from $1:$2: $(tail -3 "$work/req.out")"; return 1; }
}
# The debug exporter prefixes the header with a timestamp and level ("2026-12-22T12:39:48.796Z\tinfo\tResourceSpans #0"), so the header is matched anywhere in the line.
# has_signal <file> <ResourceSpans|ResourceMetrics> <service>: does a block of that signal carry service.name <service>? Reads a file, never a pipe (grep -q on a pipe under pipefail reads a hit as 141).
has_signal() { awk -v sig="$2" -v svc="service.name: Str($3)" 'match($0, /Resource(Spans|Metrics|Logs) #/) { cur = (substr($0, RSTART, RLENGTH - 2) == sig) } cur && index($0, svc) { found = 1; exit } END { exit !found }' "$1" 2>/dev/null; }
save_log() { K -n krateo-system logs deploy/collector --tail=-1 > "$work/collector.log" 2>&1 || true; }
# planted check: a hit at the start followed by 200,000 lines must still say yes, and a metrics-only file must not say span
{ printf '2026-12-22T12:39:48.796Z\tinfo\tResourceSpans #0\nResource attributes:\n     -> service.name: Str(planted)\n'; seq 1 200000; } > "$work/planted.log"
has_signal "$work/planted.log" ResourceSpans planted && pass "(planted) has_signal finds a span at the start of a 200,000-line file" || fail "(planted) has_signal misses an early hit"
printf '2026-12-22T12:39:48.796Z\tinfo\tResourceMetrics #0\n     -> service.name: Str(planted)\n' > "$work/planted2.log"
has_signal "$work/planted2.log" ResourceSpans planted && fail "(planted) metrics counted as span" || pass "(planted) a metrics block is not a span"
{ echo "env:"; sed 's/^/  /' "$work/sp-env.yaml"; } > "$work/sp-values-child.yaml"
# snowplow's chart applies an authn ServiceAccount CR (a hard dependency on authn's CRDs), and its own CRDs: the pinned installer's versions of both.
for c in authn-crd snowplow-crd; do
  cv="$(yq ".components[] | select(.name == \"$c\") | .version" "$work/inst/installer/files/component-pins.min.yaml")"
  cc="$(yq ".components[] | select(.name == \"$c\") | .chart // .name" "$work/inst/installer/files/component-pins.min.yaml")"
  H install "$c" "oci://ghcr.io/krateo-platformops/charts/$cc" --version "$cv" -n krateo-system >"$work/$c.log" 2>&1 && pass "$cc $cv installed" || { fail "$cc $cv: $(tail -3 "$work/$c.log")"; exit 1; }
done
sp_install snowplow "$work/sp-values-child.yaml" && pass "snowplow $SPV installed with the child's env" || { fail "snowplow install: $(tail -5 "$work/snowplow.log")"; exit 1; }
K -n krateo-system rollout status deploy/snowplow --timeout=300s >/dev/null 2>&1; K -n krateo-system get deploy snowplow -o jsonpath='{.spec.template.spec.containers[0].env}' | jq -r '.[] | select(.name=="OTEL_EXPORTER_OTLP_ENDPOINT") | .value' > "$work/env.out"
[ "$(cat "$work/env.out")" = "$EP" ] && pass "the running Deployment carries the collector Service as OTEL_EXPORTER_OTLP_ENDPOINT" || fail "container env is '$(cat "$work/env.out")'"
svc=$(K -n krateo-system get svc -l app.kubernetes.io/name=snowplow -o jsonpath='{.items[0].metadata.name}')
port=$(K -n krateo-system get svc "$svc" -o jsonpath='{.spec.ports[0].port}')
for i in 1 2 3 4 5 6; do sp_request "$svc.krateo-system" "$port" || break; save_log; has_signal "$work/collector.log" ResourceSpans snowplow && break; sleep 5; done
# metrics are exported on the SDK's interval (60 s by default), later than the first spans: wait for them
for i in $(seq 1 24); do save_log; has_signal "$work/collector.log" ResourceMetrics snowplow && break; sleep 5; done
has_signal "$work/collector.log" ResourceMetrics snowplow && pass "metrics of service.name snowplow arrived in the child's collector" || fail "no snowplow metrics in the collector's log"
if has_signal "$work/collector.log" ResourceSpans snowplow; then pass "a span of service.name snowplow arrived in the child's collector"
else
  fail "no snowplow span in the collector's log"
  echo "--- what the collector received (service.name values, signals):"; K -n krateo-system logs deploy/collector --tail=-1 2>&1 | grep -E "service.name|ResourceSpans|ResourceMetrics" | sort | uniq -c | head
  echo "--- snowplow service and otel lines:"; K -n krateo-system get svc -l app.kubernetes.io/name=snowplow -o wide; K -n krateo-system logs deploy/snowplow --tail=-1 2>&1 | grep -iE "otel|trace|listen|serving|8081" | head -10 | cut -c1-300
fi

step "5. planted control: the chart's own default endpoint (the node address) delivers nothing"
H uninstall snowplow -n krateo-system >/dev/null 2>&1
K -n krateo-system delete pod -l app=collector >/dev/null 2>&1; K -n krateo-system rollout status deploy/collector --timeout=120s >/dev/null 2>&1
printf 'env:\n  OTEL_ENABLED: "true"\n' > "$work/sp-values-default.yaml"
sp_install snowplow "$work/sp-values-default.yaml" && pass "snowplow installed with the chart's default endpoint" || fail "control install: $(tail -5 "$work/snowplow.log")"
K -n krateo-system rollout status deploy/snowplow --timeout=300s >/dev/null 2>&1
K -n krateo-system get deploy snowplow -o jsonpath='{.spec.template.spec.containers[0].env}' | jq -r '.[] | select(.name=="OTEL_EXPORTER_OTLP_ENDPOINT") | .value' > "$work/env.out"
grep -q 'HOST_IP' "$work/env.out" && pass "(control) the default endpoint is the node address ($(cat "$work/env.out"))" || fail "(control) default endpoint is '$(cat "$work/env.out")'"
svc=$(K -n krateo-system get svc -l app.kubernetes.io/name=snowplow -o jsonpath='{.items[0].metadata.name}')
port=$(K -n krateo-system get svc "$svc" -o jsonpath='{.spec.ports[0].port}')
for i in 1 2 3; do sp_request "$svc.krateo-system" "$port"; done
# 100 s is longer than one metrics export interval (60 s, the SDK default: snowplow builds its reader with no interval of its own), so a missing metric means something
sleep 100; save_log
# the control must have TRIED: snowplow's own log names the node address and a refusal or timeout, otherwise "nothing arrived" proves nothing
K -n krateo-system logs deploy/snowplow --tail=-1 > "$work/snowplow-control.log" 2>&1 || true
grep -E 'otel export/sdk error.*:4318.*(refused|timeout|deadline|unreachable)' "$work/snowplow-control.log" > "$work/control-tried.out"; [ -s "$work/control-tried.out" ] && pass "(control) snowplow tried the node address and failed" || fail "(control) the control did not try: no otel export error naming :4318 in snowplow's log"
has_signal "$work/collector.log" ResourceSpans snowplow && fail "(control) a span arrived although the endpoint is the node address: the test has no teeth" || pass "(control) no span arrives with the node address"
has_signal "$work/collector.log" ResourceMetrics snowplow && fail "(control) metrics arrived although the endpoint is the node address" || pass "(control) no metrics arrive with the node address"

step "6. sse-proxy and the generated REST controllers: the child's values reach the finished objects"
[ "$(yq '.componentValues.krateo-sse-proxy.otel.endpoint' "$work/installer-values.yaml")" = "$EP" ] && pass "sse-proxy gets the same endpoint" || fail "sse-proxy endpoint differs"
[ "$(yq '.componentValues.oasgen-provider.rdc.env.OTEL_EXPORTER_OTLP_ENDPOINT' "$work/installer-values.yaml")" = "$EP" ] && pass "the REST controllers get the same endpoint (rdc.env)" || fail "rdc.env endpoint differs"
[ "$(yq '.componentValues.oasgen-provider.rdc.otel.nodeLocalEndpoint' "$work/installer-values.yaml")" = "false" ] && pass "rdc.otel.nodeLocalEndpoint is false" || fail "nodeLocalEndpoint is not false"
OV="$(yq '.components[] | select(.name == "oasgen-provider") | .version' "$work/inst/installer/files/component-pins.min.yaml")"
echo "installer $ver pins oasgen-provider $OV"
yq '.componentValues.oasgen-provider' "$work/installer-values.yaml" > "$work/oasgen-values.yaml"
H template og oci://ghcr.io/krateo-platformops/charts/oasgen-provider --version "$OV" -n krateo-system --kube-version 1.36.0 -f "$work/oasgen-values.yaml" > "$work/oasgen-render.yaml" 2> "$work/oasgen-render.err" || { fail "oasgen-provider $OV did not render: $(tail -3 "$work/oasgen-render.err")"; exit 1; }
python3 -I - "$work/oasgen-render.yaml" "$EP" <<'PY' && pass "the finished controller ConfigMap carries the collector Service and the Deployment has no node-address entry" || fail "the finished controller objects are wrong (see above)"
import sys, yaml
ep = sys.argv[2]; cm = dep = None
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d.get("kind") == "ConfigMap":
        n = d["metadata"]["name"]
        if n.endswith("-rdc-configmap"): cm = d["data"]["configmap.yaml"]
        if n.endswith("-rdc-deployment"): dep = d["data"]["deployment.yaml"]
ok = True
if cm is None or dep is None: print("rdc configmap/deployment templates not found"); sys.exit(1)
if f'OTEL_EXPORTER_OTLP_ENDPOINT: "{ep}"' not in cm: print("configmap template lacks the endpoint"); ok = False
if 'OTEL_TRACING_ENABLED: "true"' not in cm: print("configmap template lacks OTEL_TRACING_ENABLED"); ok = False
# an env entry would win over the ConfigMap's value (envFrom): none may name the node address or the endpoint
for line in dep.splitlines():
    s = line.strip()
    if s.startswith("#"): continue
    if "HOST_IP" in s or "OTEL_EXPORTER_OTLP_ENDPOINT" in s: print("deployment template names:", s); ok = False
sys.exit(0 if ok else 1)
PY
# planted control: with the chart's own switch on, the same check must see the node address, so the test above has teeth
printf 'rdc:\n  otel:\n    nodeLocalEndpoint: true\n' > "$work/oasgen-node.yaml"
H template og oci://ghcr.io/krateo-platformops/charts/oasgen-provider --version "$OV" -n krateo-system --kube-version 1.36.0 -f "$work/oasgen-node.yaml" > "$work/oasgen-node-render.yaml" 2>/dev/null; grep -q 'name: HOST_IP' "$work/oasgen-node-render.yaml" && pass "(control) with nodeLocalEndpoint true the Deployment template names HOST_IP" || fail "(control) nodeLocalEndpoint true does not produce HOST_IP: the check has no teeth"
