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
tok="$(curl -fsS "https://ghcr.io/token?scope=repository:krateo-platformops/charts/installer:pull" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["token"])')"
dg="$(curl -fsS -H "Authorization: Bearer $tok" -H "Accept: application/vnd.oci.image.manifest.v1+json" "https://ghcr.io/v2/krateo-platformops/charts/installer/manifests/$ver" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["layers"][0]["digest"])')"
mkdir "$work/inst"; curl -fsSL -H "Authorization: Bearer $tok" "https://ghcr.io/v2/krateo-platformops/charts/installer/blobs/$dg" | tar xz -C "$work/inst"
SPV="$(yq '.components[] | select(.name == "snowplow") | .version' "$work/inst/installer/files/component-pins.min.yaml")"
echo "installer $ver pins snowplow $SPV"; [ -n "$SPV" ] && [ "$SPV" != null ] && pass "snowplow $SPV" || { fail "no snowplow pin"; exit 1; }

step "3. a kind cluster with a collector Deployment behind the Service name"
kind create cluster --name "$cluster" --kubeconfig "$kc" --wait 180s >/dev/null 2>&1 || { echo "kind create failed"; exit 1; }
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
          image: otel/opentelemetry-collector-contrib:0.116.1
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
sp_request() { # send requests from a pod, to the snowplow Service
  K -n krateo-system run "curl-$RANDOM" --rm -i --restart=Never --image=curlimages/curl:8.11.1 -- sh -c "for i in 1 2 3 4 5 6; do for u in readyz healthz health ''; do curl -s -o /dev/null -m 5 -w \"%{http_code} \" http://$1:\${SNOWPLOW_PORT:-8081}/\$u; done; sleep 1; done; echo" 2>&1 | tail -2
}
span_seen() { K -n krateo-system logs deploy/collector --tail=-1 2>/dev/null | grep -q "service.name: Str($1)"; }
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
for i in 1 2 3 4 5 6; do sp_request "$svc.krateo-system"; span_seen snowplow && break; sleep 5; done
if span_seen snowplow; then pass "a span of service.name snowplow arrived in the child's collector"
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
for i in 1 2 3; do sp_request "$svc.krateo-system"; done
span_seen snowplow && fail "(control) a span arrived although the endpoint is the node address: the test has no teeth" || pass "(control) no span arrives with the node address"
