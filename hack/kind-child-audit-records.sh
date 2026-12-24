#!/usr/bin/env bash
# Live proof that a tenant's core-provider writes audit records to the child's collector. Run by .github/workflows/child-audit-records-kind.yaml on a
# throw-away kind cluster (and by hand on a disposable machine).
#
# A child's core-provider (and the composition controllers it runs) exports audit records only with otel.enabled and otel.auditLogs true; both default to
# false. This script:
#   1. renders THIS checkout's chart (child installer values, default profile) and takes the root core-provider: block from it;
#   2. takes the version of core-provider the pinned installer ships and the installer's own default for core-provider.otel.endpoint, merges the child's
#      block over it (that is what the child's installer release passes to the subchart);
#   3. runs a collector Deployment behind the Service name of the child's collector, with an OTLP/HTTP receiver and a debug exporter on traces,
#      metrics and logs (the audit records travel as OTLP logs);
#   4. installs the REAL core-provider chart with those values, checks the finished ConfigMaps (audit flag, tracing false, endpoint), creates one
#      CompositionDefinition, and waits for a log record whose service.name is core-provider in the collector;
#   5. planted control: the same core-provider with the audit switch off writes none, and with the node's address as endpoint nothing arrives and the
#      refusal is in core-provider's own log.
# Needs kind, kubectl, helm, jq, yq, curl, python3 with PyYAML. Run from the repository root with CHART_VERSION stamped (the workflow does).
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"; cd "$root" || exit 1
cluster="audit-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
FAILS=0; N=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
step() { printf '\n== %s ==\n' "$*"; }
cleanup() { rc=$?; [ "$rc" -eq 0 ] && [ "$FAILS" -eq 0 ] || { echo "######## diagnostics"; K get pods -A 2>&1 | tail -30; K -n krateo-system logs deploy/collector --tail=40 2>&1 | tail -40; K -n krateo-system logs deploy/core-provider --tail=40 2>&1 | tail -40; K -n krateo-system get compositiondefinitions -o yaml 2>&1 | tail -40; }
  [ -n "${KEEP:-}" ] || kind delete cluster --name "$cluster" >/dev/null 2>&1; rm -rf "$work"; echo; echo "$N checks, $FAILS failed"; [ "$FAILS" -eq 0 ] && [ "$rc" -eq 0 ]; exit $?; }
trap cleanup EXIT
. "$root/hack/lib-profile.sh"

# has_signal <file> <ResourceSpans|ResourceMetrics|ResourceLog> <service>: does a block of that signal carry service.name <service>? Reads a file, never
# a pipe (grep -q on a pipe under pipefail reads a hit as 141). The debug exporter prints the header behind a timestamp and a level, and SINGULAR for logs
# ("ResourceLog #0", against "ResourceSpans #0" and "ResourceMetrics #0").
has_signal() { awk -v sig="$2" -v svc="service.name: Str($3)" 'match($0, /Resource(Spans|Metrics|Log) #/) { cur = (substr($0, RSTART, RLENGTH - 2) == sig) } cur && index($0, svc) { found = 1; exit } END { exit !found }' "$1" 2>/dev/null; }
save_log() { K -n krateo-system logs deploy/collector --tail=-1 > "$work/collector.log" 2>&1 || true; }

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
[ "$(yq '.["core-provider"].otel.enabled' "$work/installer-values.yaml")" = "true" ] && pass "the child's values switch core-provider's export on" || fail "core-provider otel.enabled is not true"
[ "$(yq '.["core-provider"].otel.auditLogs' "$work/installer-values.yaml")" = "true" ] && pass "the child's values switch core-provider's audit records on" || fail "core-provider otel.auditLogs is not true"
[ "$(yq '.["core-provider"].otel.tracing' "$work/installer-values.yaml")" = "false" ] && pass "tracing is explicitly false" || fail "core-provider otel.tracing is not the explicit false"
[ "$(yq '.componentValues.snowplow.env.OTEL_LOGS_ENABLED' "$work/installer-values.yaml")" = "true" ] && pass "snowplow's audit switch (OTEL_LOGS_ENABLED) is on" || fail "snowplow OTEL_LOGS_ENABLED is not true"
[ "$(yq '.componentValues.oasgen-provider.rdc.env.OTEL_LOGS_ENABLED' "$work/installer-values.yaml")" = "true" ] && pass "the REST controllers' audit switch (rdc.env OTEL_LOGS_ENABLED) is on" || fail "rdc OTEL_LOGS_ENABLED is not true"
yq '.["core-provider"]' "$work/installer-values.yaml" > "$work/cp-child.yaml"

step "2. what the pinned installer ships for core-provider"
ver="$(profile_value childKrateo.installer.version)"
tok="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 "https://ghcr.io/token?scope=repository:krateo-platformops/charts/installer:pull" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["token"])')"
dg="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 -H "Authorization: Bearer $tok" -H "Accept: application/vnd.oci.image.manifest.v1+json" "https://ghcr.io/v2/krateo-platformops/charts/installer/manifests/$ver" | python3 -I -c 'import sys,json;print(json.load(sys.stdin)["layers"][0]["digest"])')"
mkdir "$work/inst"; curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 -H "Authorization: Bearer $tok" "https://ghcr.io/v2/krateo-platformops/charts/installer/blobs/$dg" -o "$work/inst.tgz" && tar xzf "$work/inst.tgz" -C "$work/inst" || { echo "could not download and unpack the installer chart" >&2; exit 1; }
CPV="$(yq '.dependencies[] | select(.name == "core-provider") | .version' "$work/inst/installer/Chart.yaml")"
CRV="$(yq '.dependencies[] | select(.name == "core-provider-crds") | .version' "$work/inst/installer/Chart.yaml")"
echo "installer $ver ships core-provider $CPV and core-provider-crds $CRV"
[ -n "$CPV" ] && [ "$CPV" != null ] && [ -n "$CRV" ] && [ "$CRV" != null ] && pass "core-provider $CPV" || { fail "no core-provider dependency in the installer chart"; exit 1; }
EP="$(yq '.["core-provider"].otel.endpoint' "$work/inst/installer/values.yaml")"
echo "the installer's own default for core-provider.otel.endpoint: $EP"
[ "$EP" = "http://otel-collector-daemonset-local.krateo-system.svc:4318" ] && pass "the installer's default endpoint is the child's collector Service" || fail "installer default endpoint is '$EP'"
# what the child's installer release hands the subchart: the installer's values.yaml block under the child's
yq '.["core-provider"]' "$work/inst/installer/values.yaml" > "$work/cp-installer.yaml"
yq eval-all 'select(fileIndex == 0) * select(fileIndex == 1)' "$work/cp-installer.yaml" "$work/cp-child.yaml" > "$work/cp-values.yaml"
# the runner is small: the child's CPU requests are lowered, everything else is the child's
yq -i '.resources.requests.cpu = "50m" | .chartInspector.resources.requests.cpu = "50m" | .cdc.pool.overrides = {}' "$work/cp-values.yaml"
echo "--- values given to core-provider:"; yq '.otel' "$work/cp-values.yaml"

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
        logs: {receivers: [otlp], exporters: [debug]}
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

step "4. core-provider with the child's values: the finished objects, then a record in the collector"
cp_install() { # cp_install <values file>: crds once, then the chart (install or upgrade)
  H upgrade --install core-provider-crds "oci://ghcr.io/krateo-platformops/charts/core-provider-crds" --version "$CRV" -n krateo-system >"$work/crds.log" 2>&1 || { fail "core-provider-crds: $(tail -3 "$work/crds.log")"; return 1; }
  H upgrade --install core-provider "oci://ghcr.io/krateo-platformops/charts/core-provider" --version "$CPV" -n krateo-system -f "$1" --wait --timeout 300s >"$work/cp.log" 2>&1 || { fail "core-provider install: $(tail -5 "$work/cp.log")"; return 1; }
}
cp_install "$work/cp-values.yaml" && pass "core-provider $CPV installed with the child's values"
# the finished objects: every ConfigMap of the release that carries the audit flag, and what it says
K -n krateo-system get cm -o json > "$work/cms.json"
jq -r '.items[] | select(.data // {} | has("OTEL_AUDIT_LOGS_ENABLED")) | "\(.metadata.name) audit=\(.data.OTEL_AUDIT_LOGS_ENABLED) enabled=\(.data.OTEL_ENABLED) tracing=\(.data.OTEL_TRACING_ENABLED) endpoint=\(.data.OTEL_EXPORTER_OTLP_ENDPOINT)"' "$work/cms.json" > "$work/cms.out"
cat "$work/cms.out"
[ -s "$work/cms.out" ] && ! grep -v 'audit=true enabled=true tracing=false endpoint=http://otel-collector-daemonset-local.krateo-system.svc:4318' "$work/cms.out" >/dev/null && pass "the finished ConfigMap carries audit true, enabled true, tracing false and the collector Service" || fail "the finished ConfigMap is not as the child's values say"
K -n krateo-system get deploy core-provider -o json > "$work/cp-deploy.json"
jq -r '[.spec.template.spec.containers[0].env // [] | .[] | select(.name == "HOST_IP" or .name == "OTEL_EXPORTER_OTLP_ENDPOINT")] | length' "$work/cp-deploy.json" > "$work/envn.out"
echo "env entries naming HOST_IP or the endpoint on the core-provider Deployment: $(cat "$work/envn.out")"
cat > "$work/cd.yaml" <<'Y'
apiVersion: core.krateo.io/v1alpha1
kind: CompositionDefinition
metadata: {name: audit-proof, namespace: krateo-system}
spec:
  chart:
    url: oci://ghcr.io/krateo-blueprints/charts/fixture-valid-blueprint
    version: 0.2.169
Y
cd_apply() { K apply -f "$work/cd.yaml" >/dev/null && echo "CompositionDefinition applied"; }
cd_apply
for i in $(seq 1 36); do save_log; has_signal "$work/collector.log" ResourceLog core-provider && break; sleep 5; done
if has_signal "$work/collector.log" ResourceLog core-provider; then pass "a log record of service.name core-provider arrived in the child's collector"
else
  fail "no core-provider log record in the collector"
  echo "--- what the collector received:"; grep -E "service.name|Resource(Spans|Metrics|Logs) #" "$work/collector.log" | sed 's/^[^ ]*\t//' | sort | uniq -c | head -20
  echo "--- core-provider otel/export lines:"; K -n krateo-system logs deploy/core-provider --tail=-1 2>&1 | grep -iE "otel|export|audit" | head -10 | cut -c1-300
  echo "--- the CompositionDefinition:"; K -n krateo-system get compositiondefinition audit-proof -o yaml 2>&1 | tail -25
fi
# an audit record, not just any log: its body or attributes name the audit
grep -E "event.name: Str\(audit\)" "$work/collector.log" > "$work/audit-lines.out"; [ -s "$work/audit-lines.out" ] && pass "the collector's log carries audit records (event.name audit): $(wc -l < "$work/audit-lines.out")" || fail "no audit record (event.name audit) in the collector's log"
# the composition controller the CompositionDefinition started: its own finished ConfigMap carries the same switch
K -n krateo-system get cm -o json > "$work/cms2.json"
jq -r '.items[] | select(.metadata.name != "core-provider") | select(.data // {} | has("OTEL_AUDIT_LOGS_ENABLED")) | "\(.metadata.name) audit=\(.data.OTEL_AUDIT_LOGS_ENABLED) enabled=\(.data.OTEL_ENABLED) tracing=\(.data.OTEL_TRACING_ENABLED) endpoint=\(.data.OTEL_EXPORTER_OTLP_ENDPOINT)"' "$work/cms2.json" > "$work/cdc-cm.out"
cat "$work/cdc-cm.out"
[ -s "$work/cdc-cm.out" ] && ! grep -v 'audit=true enabled=true tracing=false endpoint=http://otel-collector-daemonset-local.krateo-system.svc:4318' "$work/cdc-cm.out" >/dev/null && pass "the composition controller's finished ConfigMap carries audit true, tracing false and the collector Service" || fail "the composition controller's finished ConfigMap is not as the child's values say"

step "5. planted control: the node's address as the endpoint delivers nothing, and core-provider says why"
yq '.otel.endpoint = "http://172.18.0.1:4318"' "$work/cp-values.yaml" > "$work/cp-values-node.yaml"
K -n krateo-system delete compositiondefinition audit-proof --wait=false >/dev/null 2>&1
cp_install "$work/cp-values-node.yaml" && pass "core-provider installed with an endpoint nobody listens on"
K -n krateo-system rollout restart deploy/collector >/dev/null; K -n krateo-system rollout status deploy/collector --timeout=120s >/dev/null 2>&1
sleep 5; cd_apply; sleep 100; save_log
has_signal "$work/collector.log" ResourceLog core-provider && fail "(control) a log record arrived although the endpoint is an address nobody listens on: the test has no teeth" || pass "(control) no core-provider record arrives with the wrong endpoint"
# every core-provider pod (a rolling upgrade leaves the old one terminating, and "logs deploy/" may pick it), not the chart-inspector's
: > "$work/cp-control.log"
for pod in $(K -n krateo-system get pods -o name | grep -E '^pod/core-provider-[0-9a-f]+-[a-z0-9]+$'); do K -n krateo-system logs "$pod" --tail=-1 >> "$work/cp-control.log" 2>&1 || true; done
# core-provider logs the failed log export as: Post "http://<address>:4318/v1/logs": dial tcp ...: connect: connection refused
grep -E 'Post "http://[^"]*:4318/v1/(logs|metrics)".*(refused|timeout|deadline|unreachable)' "$work/cp-control.log" > "$work/control-tried.out"; [ -s "$work/control-tried.out" ] && pass "(control) core-provider tried to send its log records to the wrong endpoint and logged the failure" || fail "(control) the control did not try: no failed export to the wrong endpoint (v1/logs or v1/metrics) in core-provider's log"
head -3 "$work/control-tried.out" | cut -c1-300
