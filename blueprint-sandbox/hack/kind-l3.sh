#!/usr/bin/env bash
# The third layer, live, on a disposable local kind cluster: the REAL runner image (built in CI from
# blueprint-sandbox-runner/Dockerfile, loaded into kind, never pushed) installing real charts. Kyverno chart 3.9.2,
# blueprint-rollout, blueprint-contract and this chart from the working tree (runner.mode real), the platform's ClickHouse
# fixture (the real /sandbox-verdict handler, pinned by commit) and a registry:2 pod that serves the test charts by digest.
#
# What is proven, each through the whole path (request, stamps, run namespace, runner Job, per-run collector, install,
# readiness, hold, verdict Job, write-back, teardown):
#   lpass   host-metered chart, a Deployment that becomes Ready      -> Passed (install-only);<run>;<t>, tested-digest = the chart digest
#   ladapt  adapter-metered chart declaring instances.count          -> Passed;<run>;<t>   (the adapter's rows are PLANTED in ClickHouse)
#   lfail   a Deployment whose image can never be pulled             -> Failed;..;install:not-ready:deployment/lfail
#   lclus   a chart that renders a ClusterRole                       -> Failed;..;preflight:cluster-scoped:clusterrole/lclus-role
#   contract-fixture-metered  the repository's adapter-metered fixture -> Passed;<run>;<t>   (its own emitter sends the metrics: NOTHING is planted)
# and, after every result, the teardown: the run namespace, its Jobs and everything the chart installed are gone.
#
# The ladapt case plants the rows an adapter's data would have produced, exactly as hack/kind-l2.sh does. The
# contract-fixture-metered case does not: the fixture's emitter sends its metrics over OTLP to the per-run collector, which
# forwards them to a STAND-IN gateway (an OpenTelemetry Collector named krateo-otel-gateway in krateo-system, writing to the
# ClickHouse fixture), and the verdict is read from what arrived. Not proven here: the platform's own gateway chart (the
# stand-in stamps the blueprint statically where the gateway reads it from the namespace) and its checks.
#
#   usage (CI only): SCRATCH=<empty dir> RUNNER_REPO=<local image repository, tag 0.0.0-ci already built> FIXTURE_DIR=<fixture checkout dir> \
#                    CLICKHOUSE_IMAGE=<image> CHART_PUSH=<path of push.sh, the chart-push action's output> bash hack/kind-l3.sh
#
# One script holds the cluster's whole life. Every kubectl and helm call names --kubeconfig and --context. The ClickHouse login
# is generated here, only its SHA-256 reaches the fixture, the password goes into the Secret the platform's observability chart
# would provision and is never printed or written to a file.
set -uo pipefail
: "${SCRATCH:?}" "${RUNNER_REPO:?}" "${FIXTURE_DIR:?}" "${CLICKHOUSE_IMAGE:?}" "${CHART_PUSH:?}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
NAME=${NAME:-bpsbx-l3}
REGISTRY_IMAGE=${REGISTRY_IMAGE:-registry:2.8.3}
PAUSE_IMAGE=${PAUSE_IMAGE:-registry.k8s.io/pause:3.10}
# The stand-in gateway's image: the OpenTelemetry Collector, contrib distribution, the very image the metered fixture runs.
GATEWAY_IMAGE=${GATEWAY_IMAGE:-$(sed -n 's/^image: //p' "$(cd "$(dirname "$0")/.." && pwd)/../contract-fixture-metered/values.yaml")}
RUNNER_IMAGE="$RUNNER_REPO:0.0.0-ci"
KC="$SCRATCH/kubeconfig"; CTX="kind-$NAME"
VNS=krateo-sandbox-verdict
RNS=bpsbx-registry
REG_HOST="registry.$RNS.svc:5000"
k() { kubectl --kubeconfig "$KC" --context "$CTX" "$@"; }
h() { helm --kubeconfig "$KC" --kube-context "$CTX" "$@"; }
A() { k --as=admin-a --as-group=admins "$@"; }
N=0 FAILS=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
contains() { if grep -qF -- "$2" <<<"$1"; then pass "$3"; else fail "$3 (no '$2' in: $(head -c 400 <<<"$1"))"; fi; }
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
filled() { [ -n "$("$@")" ]; }
step() { echo; echo "== $* =="; }
PF=""
cleanup() {
  rc=$?
  [ -z "$PF" ] || kill "$PF" 2>/dev/null
  [ -z "${POLLER:-}" ] || kill "$POLLER" 2>/dev/null
  [ -z "${POLLER2:-}" ] || kill "$POLLER2" 2>/dev/null
  echo; echo "== delete the cluster $NAME =="
  kind delete cluster --name "$NAME" 2>&1 | tail -2
  if kind get clusters 2>/dev/null | grep -qx "$NAME" || docker ps -a --format '{{.Names}}' | grep -q "^$NAME-"; then echo "FAIL  cluster $NAME still exists"; rc=1
  else echo "PASS  cluster $NAME is gone"; fi
  [ "$FAILS" = 0 ] || rc=1
  echo; echo "$N checks, $FAILS failed"; exit "$rc"
}
trap cleanup EXIT
command -v kind >/dev/null && command -v helm >/dev/null && command -v kubectl >/dev/null || { echo "need kind, helm and kubectl"; exit 2; }
S=$(mktemp -d); export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data" HELM_REGISTRY_CONFIG="$S/helm/registry.json"
cp -R "$HERE" "$S/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$S/chart/Chart.yaml"
cp -R "$HERE/../blueprint-rollout" "$S/rollout"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$S/rollout/Chart.yaml"
cp -R "$HERE/../blueprint-contract" "$S/contract"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$S/contract/Chart.yaml"
RID_OF() { A -n krateo-sandbox get cm "run-$1" -o jsonpath='{.metadata.uid}' 2>/dev/null | tr -d - | cut -c1-12 | sed 's/^/r/'; }
rolloutHas() { k -n krateo-system get cm blueprint-rollout -o json | python3 -c "import json,sys;print('yes' if sys.argv[1] in json.load(sys.stdin).get('data',{}) else 'no')" "$1"; }
rollout() { k -n krateo-system get cm blueprint-rollout -o json | python3 -c "import json,sys;print(json.load(sys.stdin).get('data',{}).get(sys.argv[1],''))" "$1"; }
lt() { rollout "$1.last-test"; }

# mkchart NAME KIND: a test chart whose Chart.yaml name is NAME. KIND ok (a Deployment that becomes Ready), badimage (a
# Deployment whose image is never pullable) or clusterrole (a Deployment and a ClusterRole).
# The contract fixtures are charts of this repository (contract-fixture-*), packaged by fixturechart below.
mkchart() {
  local d="$S/charts/$1"; mkdir -p "$d/templates"
  printf 'apiVersion: v2\nname: %s\nversion: 1.0.0\ntype: application\n' "$1" > "$d/Chart.yaml"
  printf 'image: %s\n' "$PAUSE_IMAGE" > "$d/values.yaml"
  [ "$2" != badimage ] || printf 'image: registry.k8s.io/pause:0.0.0-does-not-exist\n' > "$d/values.yaml"
  cat > "$d/templates/deployment.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ .Release.Name }}
  labels: {app.kubernetes.io/instance: {{ .Release.Name }}}
spec:
  replicas: 1
  selector: {matchLabels: {app.kubernetes.io/instance: {{ .Release.Name }}}}
  template:
    metadata: {labels: {app.kubernetes.io/instance: {{ .Release.Name }}}}
    spec:
      containers:
        - {name: main, image: {{ .Values.image | quote }}}
YAML
  if [ "$2" = clusterrole ]; then
    cat > "$d/templates/clusterrole.yaml" <<'YAML'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: {{ .Release.Name }}-role, labels: {app.kubernetes.io/instance: {{ .Release.Name }}}}
rules: [{apiGroups: [""], resources: [configmaps], verbs: [get]}]
YAML
  fi
  helm package "$d" -d "$S/pkg" >/dev/null
}
# fixturechart NAME: package the repository's chart NAME (a contract-fixture-* chart) as version 1.0.0, the version every record here names.
fixturechart() {
  local d="$S/charts/$1"; rm -rf "$d"; mkdir -p "$S/charts"
  cp -R "$HERE/../$1" "$d" && sed -i.bak 's/CHART_VERSION/1.0.0/' "$d/Chart.yaml" && rm -f "$d/Chart.yaml.bak" || return 1
  helm package "$d" -d "$S/pkg" >/dev/null
}
# push NAME: push the packaged chart to the in-cluster registry through the port-forward, print its manifest digest. Every chart
# push goes through the organisation's push script (CHART_PUSH, from its chart-push action); helm falls back to plain HTTP by itself
# when a registry answers HTTP to its TLS handshake, which the registry:2 pod does.
push() {
  bash "$CHART_PUSH" "$S/pkg/$1-1.0.0.tgz" oci://127.0.0.1:15000/charts > "$S/push-$1.log" 2>&1 || { sed 's/^/      push: /' "$S/push-$1.log" >&2; return 1; }
  sed -n 's/^Digest: //p' "$S/push-$1.log"
}
# record NAME DIGEST METERING USAGE: register and validate a record as admin-a (the portal's Register and Validate steps)
record() {
  python3 - "$1" "$2" "$3" "$4" "oci://$REG_HOST/charts/$1" <<'PY' | A apply -f - >/dev/null
import json, sys
name, dig, metering, usage, url = sys.argv[1:6]
d = {"registered.by": "admin-a", "registered.at": "2026-12-05T08:00:00Z", "chart.url": url, "chart.version": "1.0.0",
     "chart.digest": dig, "chart.by": "admin-a", "chart.at": "2026-12-05T08:00:00Z"}
if metering: d["chart.metering"] = metering
if usage: d["chart.usage"] = usage
print(json.dumps({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "blueprint-record-" + name, "namespace": "krateo-blueprint-records"}, "data": d}))
PY
  A -n krateo-blueprint-records patch cm "blueprint-record-$1" --type merge -p "{\"data\":{\"validated.version\":\"1.0.0\",\"validated.digest\":\"$2\",\"validated.by\":\"admin-a\",\"validated.at\":\"2026-12-05T08:01:00Z\"}}" >/dev/null
}
# plant RUN BP: the rows the handler needs for a pass of the declared instances.count gauge, ten minutes in the past
plant() {
  python3 - "$1" "$2" <<'PY' | k -n clickhouse-fixture exec -i deploy/clickhouse-fixture -- clickhouse-client --query "INSERT INTO default.otel_metrics_gauge FORMAT JSONEachRow"
import json, sys, datetime
run, bp = sys.argv[1:3]
t = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(minutes=10)).strftime("%Y-%m-%d %H:%M:%S.%f000")
def row(metric, unit, attrs, v, interval):
    res = {"krateo.sandbox.run_id": run, "krateo.blueprint": bp, "service.name": "sandbox-adapter"}
    if interval: res["krateo.usage.interval"] = "60"
    return {"ResourceAttributes": res, "ServiceName": "sandbox-adapter", "MetricName": metric, "MetricUnit": unit, "Attributes": attrs,
            "StartTimeUnix": t, "TimeUnix": t, "Value": v}
print(json.dumps(row("krateo.usage.instances.count", "count", {"krateo.usage.kind": "gauge", "krateo.resource.id": "r1"}, 3, True)))
print(json.dumps(row("krateo.service.health.status", "1", {"krateo.health.component": "_service", "krateo.health.status": "OK"}, 1, False)))
PY
}
run_flow() {   # run_flow NAME: create the request, returns the run id in RID
  A -n krateo-sandbox create cm "run-$1" --from-literal=blueprint="$1" >/dev/null || return 1
  RID=$(RID_OF "$1"); [ -n "$RID" ]
}
diag() {   # diag NAME RID: what the runner, the Jobs and Kyverno said
  echo "      --- diag $1: runner log ---"; tail -n 40 "$S/runner-$1.log" 2>/dev/null | cut -c1-400 | sed 's/^/      /'
  echo "      --- diag $1: jobs, pods ---"; k get jobs,pods -A 2>&1 | grep -E "$2|NAMESPACE" | sed 's/^/      /'
  echo "      --- diag $1: events of the run namespace ---"; k -n "bp-sbx-$2" get events 2>&1 | tail -15 | cut -c1-300 | sed 's/^/      /'
  echo "      --- diag: background controller ---"
  k -n kyverno logs -l app.kubernetes.io/component=background-controller --tail=2000 2>&1 | grep -iE 'forbidden|cannot (list|watch|get|create)|failed to (list|watch)|krateo-sandbox-run|krateo-sandbox-writeback' | tail -15 | cut -c1-400 | sed 's/^/      /'
}

# A rolled-out Deployment is not a serving webhook: wait until Kyverno's policy-validation webhook answers the exact path
# the first policy install takes, a server-side dry run of a minimal valid ValidatingPolicy (bounded, 180s).
policy_probe() {
  cat <<YAML | k apply --dry-run=server -f - 2>&1
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata: {name: readiness-probe}
spec:
  validationActions: [Audit]
  matchConstraints: {resourceRules: [{apiGroups: [""], apiVersions: [v1], operations: [CREATE], resources: [configmaps]}]}
  validations: [{expression: "true", message: "probe"}]
YAML
}

step "0. The cluster, Kyverno 3.9.2, blueprint-rollout (working tree), the real runner image"
kind create cluster --name "$NAME" --kubeconfig "$KC" --wait 180s > "$S/kind.log" 2>&1 || { tail -5 "$S/kind.log"; exit 1; }
kind load docker-image "$RUNNER_IMAGE" --name "$NAME" > "$S/load.log" 2>&1 && pass "runner image $RUNNER_IMAGE loaded into the cluster" || { tail -3 "$S/load.log"; fail "image load"; exit 1; }
h upgrade --install kyverno oci://ghcr.io/kyverno/charts/kyverno --version 3.9.2 -n kyverno --create-namespace --wait --timeout 8m > "$S/kyverno.log" 2>&1 \
  && pass "Kyverno chart 3.9.2" || { tail -5 "$S/kyverno.log"; fail "Kyverno install"; exit 1; }
for d in kyverno-admission-controller kyverno-background-controller kyverno-cleanup-controller kyverno-reports-controller; do
  k -n kyverno rollout status "deployment/$d" --timeout=180s >/dev/null 2>&1 && pass "$d is rolled out" || { fail "$d did not roll out"; exit 1; }
done
waitFor 90 policy_probe && pass "Kyverno policy webhook answers" || { fail "the Kyverno policy-validation webhook did not answer within 180s: $(policy_probe | head -c 300)"; exit 1; }
k create ns krateo-system >/dev/null 2>&1   # the rollout chart installs into it and does not create it
h upgrade --install blueprint-rollout "$S/rollout" --set imageIndex.platformAnchor.version=v0-1-0 --set imageIndex.platformAnchor.namespace=krateo-system --set imageIndex.platformAnchor.name=installer -n kyverno --wait > "$S/rollout.log" 2>&1 \
  && pass "blueprint-rollout (working tree)" || { tail -5 "$S/rollout.log"; fail "rollout install"; exit 1; }
k -n krateo-system get cm blueprint-rollout >/dev/null 2>&1 || k -n krateo-system create cm blueprint-rollout >/dev/null

step "1. The test charts, served by digest from a registry:2 pod ($REG_HOST)"
k create ns $RNS >/dev/null
cat <<YAML | k apply -f - >/dev/null
apiVersion: apps/v1
kind: Deployment
metadata: {name: registry, namespace: $RNS}
spec:
  replicas: 1
  selector: {matchLabels: {app: registry}}
  template:
    metadata: {labels: {app: registry}}
    spec:
      containers:
        - {name: registry, image: $REGISTRY_IMAGE, ports: [{containerPort: 5000}]}
---
apiVersion: v1
kind: Service
metadata: {name: registry, namespace: $RNS}
spec: {selector: {app: registry}, ports: [{port: 5000, targetPort: 5000}]}
YAML
k -n $RNS rollout status deploy/registry --timeout=180s >/dev/null 2>&1 && pass "the registry is rolled out" || { fail "registry"; exit 1; }
k -n $RNS port-forward svc/registry 15000:5000 > "$S/pf.log" 2>&1 & PF=$!
waitFor 30 curl -sf http://127.0.0.1:15000/v2/ && pass "the registry answers through the port-forward" || { cat "$S/pf.log"; fail "registry port-forward"; exit 1; }
mkchart lpass ok; mkchart ladapt ok; mkchart lfail badimage; mkchart lclus clusterrole; fixturechart contract-fixture-metered
D_lpass=$(push lpass); D_ladapt=$(push ladapt); D_lfail=$(push lfail); D_lclus=$(push lclus); D_meter=$(push contract-fixture-metered)
helm version --short
for n in lpass ladapt lfail lclus; do
  v=D_$n; [[ "${!v}" =~ ^sha256:[0-9a-f]{64}$ ]] && pass "$n is in the registry at ${!v}" || { fail "push of $n gave '${!v}'"; exit 1; }
done
# each chart has its own digest (Chart.yaml name differs), so a result can only name the one that was run
[[ "$D_meter" =~ ^sha256:[0-9a-f]{64}$ ]] && pass "contract-fixture-metered is in the registry at $D_meter" || { fail "push of contract-fixture-metered gave '$D_meter'"; exit 1; }
[ "$(printf '%s\n' "$D_lpass" "$D_ladapt" "$D_lfail" "$D_lclus" "$D_meter" | sort -u | wc -l | tr -d ' ')" = 5 ] && pass "the five digests differ" || fail "two charts share a digest"
REG_POD_IP=$(k -n $RNS get pod -l app=registry -o jsonpath='{.items[0].status.podIP}'); REG_SVC_IP=$(k -n $RNS get svc registry -o jsonpath='{.spec.clusterIP}')
echo "      registry pod $REG_POD_IP, service $REG_SVC_IP"

step "2. The platform's ClickHouse fixture, in the cluster (namespace clickhouse-fixture)"
k create ns clickhouse-fixture >/dev/null
k -n clickhouse-fixture create cm fixture-users --from-file=sandbox-reader.yaml="$FIXTURE_DIR/users.d/sandbox-reader.yaml" >/dev/null
k -n clickhouse-fixture create cm fixture-config --from-file=sandbox-verdict.yaml="$FIXTURE_DIR/config.d/sandbox-verdict.yaml" >/dev/null
PW="$(openssl rand -hex 16)"; echo "::add-mask::${PW}"
# The fixture's HTTP interface serves only /sandbox-verdict (its http_handlers carry no default rule), so the gateway
# inserts over the native port. The stand-in gateway's ClickHouse login: INSERT and SELECT on the three metric tables, nothing else. Only its SHA-256 reaches ClickHouse.
GWPW="$(openssl rand -hex 16)"; echo "::add-mask::${GWPW}"
cat > "$S/gateway-writer.yaml" <<'YAML'
users:
  gateway-writer:
    grants:
    - query: GRANT SELECT ON default.otel_metrics_gauge, SELECT ON default.otel_metrics_sum, SELECT ON default.otel_metrics_histogram, INSERT ON default.otel_metrics_gauge, INSERT ON default.otel_metrics_sum, INSERT ON default.otel_metrics_histogram
    networks:
      ip: '::/0'
    password_sha256_hex:
      '@from_env': CLICKHOUSE_USER_GATEWAY_WRITER_SHA256
    profile: default
    quota: default
YAML
k -n clickhouse-fixture create cm fixture-users-writer --from-file=gateway-writer.yaml="$S/gateway-writer.yaml" >/dev/null
cat <<YAML | k apply -f - >/dev/null
apiVersion: apps/v1
kind: Deployment
metadata: {name: clickhouse-fixture, namespace: clickhouse-fixture}
spec:
  replicas: 1
  selector: {matchLabels: {app: clickhouse-fixture}}
  template:
    metadata: {labels: {app: clickhouse-fixture}}
    spec:
      containers:
        - name: clickhouse
          image: $CLICKHOUSE_IMAGE
          env:
            - {name: CLICKHOUSE_USER_SANDBOX_READER_SHA256, value: "$(printf %s "$PW" | sha256sum | cut -d' ' -f1)"}
            - {name: CLICKHOUSE_USER_GATEWAY_WRITER_SHA256, value: "$(printf %s "$GWPW" | sha256sum | cut -d' ' -f1)"}
            - {name: CLICKHOUSE_SKIP_USER_SETUP, value: "1"}
          ports: [{containerPort: 8123}, {containerPort: 9000}]
          volumeMounts:
            - {name: users, mountPath: /etc/clickhouse-server/users.d/sandbox-reader.yaml, subPath: sandbox-reader.yaml, readOnly: true}
            - {name: users-writer, mountPath: /etc/clickhouse-server/users.d/gateway-writer.yaml, subPath: gateway-writer.yaml, readOnly: true}
            - {name: config, mountPath: /etc/clickhouse-server/config.d/sandbox-verdict.yaml, subPath: sandbox-verdict.yaml, readOnly: true}
      volumes:
        - {name: users, configMap: {name: fixture-users}}
        - {name: users-writer, configMap: {name: fixture-users-writer}}
        - {name: config, configMap: {name: fixture-config}}
---
apiVersion: v1
kind: Service
metadata: {name: clickhouse-fixture, namespace: clickhouse-fixture}
spec: {selector: {app: clickhouse-fixture}, ports: [{name: http, port: 8123, targetPort: 8123}, {name: native, port: 9000, targetPort: 9000}]}
YAML
waitFor 120 k -n clickhouse-fixture exec deploy/clickhouse-fixture -- clickhouse-client --query 'SELECT 1' && pass "ClickHouse answers" || { fail "ClickHouse did not answer"; k -n clickhouse-fixture logs deploy/clickhouse-fixture --tail=30 2>&1 | cut -c1-300; exit 1; }
k -n clickhouse-fixture exec -i deploy/clickhouse-fixture -- clickhouse-client --multiquery < "$FIXTURE_DIR/ddl.sql" && pass "the fixture's DDL is applied" || { fail "ddl"; exit 1; }

step "2b. A stand-in telemetry gateway: krateo-otel-gateway in krateo-system, OTLP/gRPC in, the ClickHouse fixture out"
# The per-run collector forwards plaintext OTLP/gRPC to krateo-otel-gateway.krateo-system.svc:4317. This is an OpenTelemetry
# Collector (the image the metered fixture's emitter runs) that stamps krateo.blueprint, which the platform's gateway reads from
# the run namespace, and inserts into the fixture's tables as gateway-writer. Its pods carry the label the runs' NetworkPolicy names.
k -n krateo-system create secret generic gateway-standin --from-literal=password="$GWPW" >/dev/null
cat <<YAML | k apply -f - >/dev/null
apiVersion: v1
kind: ConfigMap
metadata: {name: gateway-standin, namespace: krateo-system}
data:
  config.yaml: |
    receivers:
      otlp: {protocols: {grpc: {endpoint: "0.0.0.0:4317"}}}
    processors:
      resource/blueprint:
        attributes: [{key: krateo.blueprint, value: contract-fixture-metered, action: upsert}]
    exporters:
      clickhouse:
        endpoint: tcp://clickhouse-fixture.clickhouse-fixture.svc:9000
        database: default
        username: gateway-writer
        password: \${env:CH_PASSWORD}
        create_schema: false
        async_insert: false
      debug: {verbosity: basic}
    service:
      pipelines:
        metrics: {receivers: [otlp], processors: [resource/blueprint], exporters: [clickhouse, debug]}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: krateo-otel-gateway, namespace: krateo-system}
spec:
  replicas: 1
  selector: {matchLabels: {app: gateway-standin}}
  template:
    metadata: {labels: {app: gateway-standin, app.kubernetes.io/component: krateo-otel-gateway}}
    spec:
      containers:
        - name: gateway
          image: $GATEWAY_IMAGE
          args: ["--config=/etc/gateway/config.yaml"]
          env: [{name: CH_PASSWORD, valueFrom: {secretKeyRef: {name: gateway-standin, key: password}}}]
          ports: [{containerPort: 4317}]
          volumeMounts: [{name: config, mountPath: /etc/gateway, readOnly: true}]
      volumes: [{name: config, configMap: {name: gateway-standin}}]
---
apiVersion: v1
kind: Service
metadata: {name: krateo-otel-gateway, namespace: krateo-system}
spec: {selector: {app: gateway-standin}, ports: [{name: otlp-grpc, port: 4317, targetPort: 4317}]}
YAML
k -n krateo-system rollout status deploy/krateo-otel-gateway --timeout=240s >/dev/null 2>&1 \
  && pass "the stand-in gateway is rolled out" || { fail "the stand-in gateway did not roll out"; k -n krateo-system logs deploy/krateo-otel-gateway --tail=30 2>&1 | cut -c1-300; exit 1; }

step "3. blueprint-sandbox (working tree) in real mode with the real runner; the endpoint Secret is provisioned AFTER it"
API=$(k get endpoints kubernetes -o jsonpath='{.subsets[0].addresses[0].ip}'); DNS=$(k -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}')
echo "      API server $API, DNS $DNS"
h upgrade --install blueprint-sandbox "$S/chart" -n kyverno --wait \
  --set runner.mode=real --set runner.imageRepository="$RUNNER_REPO" --set "runner.plainHttpRegistries={$REG_HOST}" \
  --set ttl=3h --set activeDeadlineSeconds=900 \
  --set verdict.attempts=5 --set verdict.startAfterSeconds=10 --set verdict.observationSeconds=120 --set verdict.settleSeconds=0 \
  --set "networkPolicy.apiServerCIDRs={$API/32}" --set 'networkPolicy.egressDenyCIDRs={10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,169.254.0.0/16}' \
  --set "networkPolicy.dnsCIDRs={$DNS/32}" --set "networkPolicy.allowCIDRs={$REG_POD_IP/32,$REG_SVC_IP/32}" \
  --set verdict.clickhouse.namespaceSelector.matchLabels.kubernetes\\.io/metadata\\.name=clickhouse-fixture \
  --set verdict.clickhouse.podSelector.matchLabels.app=clickhouse-fixture --set verdict.clickhouse.port=8123 > "$S/sbx.log" 2>&1 \
  && pass "blueprint-sandbox installed in real mode" || { tail -8 "$S/sbx.log"; fail "sandbox install"; exit 1; }
waitFor 30 k get ns $VNS && pass "the chart created $VNS" || { fail "no $VNS"; exit 1; }
k -n $VNS create secret generic clickhouse-sandbox-endpoint --from-literal=server-url=http://clickhouse-fixture.clickhouse-fixture.svc:8123 \
  --from-literal=username=sandbox-reader --from-literal=password="$PW" >/dev/null && pass "the Secret clickhouse-sandbox-endpoint is in $VNS"
cat <<'YAML' | k apply -f - >/dev/null
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: harness-records, namespace: krateo-blueprint-records}
rules: [{apiGroups: [""], resources: [configmaps], verbs: [create, get, list, update, patch]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: harness-records, namespace: krateo-blueprint-records}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: harness-records}
subjects: [{apiGroup: rbac.authorization.k8s.io, kind: Group, name: admins}]
YAML
for _ in $(seq 1 60); do o=$(k create ns bp-sbx-readiness 2>&1); grep -qF "set by the platform only" <<<"$o" && break; sleep 2; done
contains "$o" "set by the platform only" "the sandbox namespace guard is in force"
ready() { [ "$(k get generatingpolicy krateo-sandbox-run -o jsonpath='{.status.conditionStatus.ready}')" = true ]; }
waitFor 60 ready && pass "the run policy is ready" || fail "the run policy is not ready"; sleep 20

step "4. Four runs at once: records, requests, and what the runner leaves behind while it holds"
USAGE='[{"name":"instances.count","unit":"count","kind":"gauge"}]'
record lpass "$D_lpass" "" ""; record ladapt "$D_ladapt" adapter "$USAGE"; record lfail "$D_lfail" "" ""; record lclus "$D_lclus" "" ""
# The fixture declares its metering the way a registered blueprint does: its record carries chart.metering=adapter and chart.usage.
METER_USAGE='[{"name":"instances.count","unit":"{instance}","kind":"gauge"}]'
record contract-fixture-metered "$D_meter" adapter "$METER_USAGE"
declare -A R
for n in lpass ladapt lfail lclus contract-fixture-metered; do
  run_flow "$n" && { R[$n]=$RID; pass "request for $n created, run $RID"; } || { fail "request for $n"; exit 1; }
done
plant "${R[ladapt]}" ladapt && pass "rows planted for ${R[ladapt]} (an adapter's data, standing in for it)" || fail "plant"
# While the runs go on: keep each runner's log and descriptor (both die with the run) until the result is written.
poll() {
  for _ in $(seq 1 400); do
    for n in "$@"; do
      r=${R[$n]}
      k -n krateo-sandbox logs -l "krateo.io/sandbox-run-id=$r" --tail=-1 > "$S/runner-$n.log.new" 2>/dev/null && [ -s "$S/runner-$n.log.new" ] && mv "$S/runner-$n.log.new" "$S/runner-$n.log"
      k -n "bp-sbx-$r" get cm sandbox-descriptor -o jsonpath='{.data.descriptor\.json}' > "$S/desc-$n.json.new" 2>/dev/null && [ -s "$S/desc-$n.json.new" ] && mv "$S/desc-$n.json.new" "$S/desc-$n.json"
    done
    sleep 3
  done
}
poll lpass ladapt lfail lclus contract-fixture-metered & POLLER=$!
NS_lclus="bp-sbx-${R[lclus]}"

step "5. Preflight refusal: a chart with a ClusterRole"
waitFor 300 filled lt lclus; L=$(lt lclus)
case "$L" in "Failed;${R[lclus]};20"*"Z;preflight:cluster-scoped:clusterrole/lclus-role") pass "lclus.last-test = $L";; *) fail "lclus.last-test = '$L'"; diag lclus "${R[lclus]}";; esac
expect "$(rollout lclus.tested-digest)" "$D_lclus" "lclus.tested-digest is the chart digest"
expect "$(k get clusterrole lclus-role -o name 2>&1 | grep -c 'lclus-role$')" 0 "the ClusterRole was never created"
if k get ns "$NS_lclus" >/dev/null 2>&1; then
  expect "$( (k -n "$NS_lclus" get deploy,secret -o name; k -n "$NS_lclus" get cm sandbox-descriptor -o name) 2>/dev/null | wc -l | tr -d ' ')" 0 "nothing of the chart, no Helm release and no collector, was written to the run namespace (refused before step 4)"
else echo "      (the run namespace was already torn down: the nothing-written check is not made)"; fi

step "6. Failed: a Deployment whose image can never be pulled"
waitFor 300 filled lt lfail; L=$(lt lfail)
case "$L" in "Failed;${R[lfail]};20"*"Z;install:not-ready:deployment/lfail") pass "lfail.last-test = $L";; *) fail "lfail.last-test = '$L'"; diag lfail "${R[lfail]}";; esac
expect "$(rollout lfail.tested-digest)" "$D_lfail" "lfail.tested-digest is the chart digest"

step "7. Passed (install-only): a host-metered chart whose Deployment becomes Ready"
waitFor 300 filled lt lpass; L=$(lt lpass)
case "$L" in "Passed (install-only);${R[lpass]};20"*Z) pass "lpass.last-test = $L";; *) fail "lpass.last-test = '$L'"; diag lpass "${R[lpass]}";; esac
expect "$(rollout lpass.tested-digest)" "$D_lpass" "lpass.tested-digest is the chart digest"
expect "$(k -n $VNS get cm "sandbox-verdict-${R[lpass]}" -o jsonpath='{.data.verdict}' 2>/dev/null)" install-only "the result ConfigMap says install-only"

step "8. Passed: an adapter-metered chart, the telemetry verdict from the fixture's handler"
waitFor 300 filled lt ladapt; L=$(lt ladapt)
case "$L" in "Passed;${R[ladapt]};20"*Z) pass "ladapt.last-test = $L";; *) fail "ladapt.last-test = '$L'"; diag ladapt "${R[ladapt]}";; esac
expect "$(rollout ladapt.tested-digest)" "$D_ladapt" "ladapt.tested-digest is the chart digest"
expect "$(k -n $VNS get cm "sandbox-verdict-${R[ladapt]}" -o jsonpath='{.data.verdict}' 2>/dev/null)" pass "the result ConfigMap says pass"

step "8b. Passed with nothing planted: the fixture's own emitter, the per-run collector, the stand-in gateway, ClickHouse, the verdict"
M=contract-fixture-metered; MR=${R[$M]}
waitFor 300 filled lt $M; L=$(lt $M)
case "$L" in "Passed;$MR;20"*Z) pass "$M.last-test = $L (a full Passed, not install-only)";; *) fail "$M.last-test = '$L'"; diag $M "$MR"; k -n krateo-system logs deploy/krateo-otel-gateway --tail=200 2>&1 | grep -E 'failed|error|rror' | sed 's/{"resource": {[^}]*}, //' | cut -c1-900 | sort -u | head -6 | sed 's/^/      gateway: /'; k -n clickhouse-fixture logs deploy/clickhouse-fixture --tail=400 2>&1 | grep -iE 'gateway-writer|exception|denied' | cut -c1-500 | tail -6 | sed 's/^/      clickhouse: /';; esac
expect "$(rollout $M.tested-digest)" "$D_meter" "$M.tested-digest is the chart digest"
expect "$(k -n $VNS get cm "sandbox-verdict-$MR" -o jsonpath='{.data.verdict}' 2>/dev/null)" pass "$M: the result ConfigMap says pass"
CHQ() { k -n clickhouse-fixture exec deploy/clickhouse-fixture -- clickhouse-client --query "$1" 2>/dev/null; }
expect "$(CHQ "SELECT count() > 0 FROM default.otel_metrics_gauge WHERE ResourceAttributes['krateo.sandbox.run_id'] = '$MR' AND ResourceAttributes['krateo.blueprint'] = '$M' AND ServiceName = 'sandbox-adapter' AND MetricName = 'krateo.usage.instances.count' AND MetricUnit = '{instance}' AND Attributes['krateo.usage.kind'] = 'gauge'")" 1 "$M: the usage row reached ClickHouse through the collector and the gateway, stamped with the run id"
expect "$(CHQ "SELECT count() > 0 FROM default.otel_metrics_gauge WHERE ResourceAttributes['krateo.sandbox.run_id'] = '$MR' AND MetricName = 'krateo.service.health.status' AND Value = 1 AND Attributes['krateo.health.status'] = 'OK'")" 1 "$M: the health row reached ClickHouse"

step "9. What the real runner did, from its own descriptor and log"
for n in lpass ladapt lfail contract-fixture-metered; do
  if [ -s "$S/desc-$n.json" ]; then
    expect "$(python3 -c '
import json,sys
d=json.load(open(sys.argv[1]))
print(d["chart"]["pulledManifestDigest"]==d["chart"]["digest"], d["chart"]["tagResolvedTo"]==d["chart"]["digest"], d["collector"]["digest"].startswith("sha256:"),
      any(w["kind"]=="Deployment" and w["name"]==sys.argv[2] for w in d["workloads"]), d["metering"])' "$S/desc-$n.json" "$n")" \
      "True True True True $([ "$n" = ladapt ] || [ "$n" = contract-fixture-metered ] && echo adapter || echo host)" "$n: the runner pulled the digest it was given, the tag still resolves to it, the Deployment was ready, metering as recorded" || true
  elif [ "$n" = lfail ]; then
    echo "      (lfail never became ready: it has no descriptor, by design)"
  else fail "$n: no descriptor was captured"; fi
done
contains "$(cat "$S/runner-lpass.log" 2>/dev/null)" "collector ready" "the runner's log shows the per-run collector ready before the blueprint"
echo "      --- lpass runner log (informational) ---"; tail -n 25 "$S/runner-lpass.log" 2>/dev/null | cut -c1-300 | sed 's/^/      /'

step "10. Teardown: the run namespace, its Jobs and everything the chart installed are gone"
gone() { ! k get ns "$1" >/dev/null 2>&1; }
nopods() { [ "$(k get pods -A -l "krateo.io/sandbox-run-id=$1" -o name 2>/dev/null | wc -l | tr -d ' ')" = 0 ]; }
nojobs() { [ "$(k get jobs -A -o name 2>/dev/null | grep -cF "$1")" = 0 ]; }
# Planted control: a pod of a run whose namespace never existed, in the verdict namespace, is what a verdict Job leaves
# behind. The any-namespace assertion below must see it (nopods fails while it stands), and the policy must reap it.
k -n $VNS run orphan-control --image=registry.k8s.io/pause:3.9 --restart=Never --labels="krateo.io/sandbox-run-id=rctl" >/dev/null 2>&1
nopods rctl && fail "planted control: the any-namespace check did not see the orphan pod in $VNS" || pass "planted control: the any-namespace check sees an orphan pod in $VNS"
waitFor 150 nopods rctl && pass "the orphan pod planted in $VNS was reaped by krateo-sandbox-teardown-pods" || fail "the orphan pod planted in $VNS remains"
for n in lclus lfail lpass ladapt contract-fixture-metered; do
  r=${R[$n]}
  waitFor 150 gone "bp-sbx-$r" && pass "$n: the run namespace bp-sbx-$r is gone" || { fail "$n: the run namespace bp-sbx-$r still exists"; k get ns "bp-sbx-$r" -o jsonpath='{.status.phase}'; echo; }
  expect "$(A -n krateo-sandbox get cm "run-$n" -o name 2>/dev/null | wc -l | tr -d ' ')" 0 "$n: the request is deleted"
  waitFor 60 nojobs "$r"
  expect "$(k get jobs -A -o name 2>/dev/null | grep -cF "$r")" 0 "$n: no Job of run $r remains (runner and verdict)"
  # Kyverno deletes a generated Job without its pod: krateo-sandbox-teardown-pods removes it, in the sandbox and verdict namespaces, on its own schedule (a minute).
  waitFor 120 nopods "$r"
  expect "$(k get pods -A -l "krateo.io/sandbox-run-id=$r" -o name 2>/dev/null | wc -l | tr -d ' ')" 0 "$n: no pod of run $r remains in any namespace (runner and verdict pods, removed by krateo-sandbox-teardown-pods)"
  expect "$(k get deploy,pods -A -l "app.kubernetes.io/instance=$n" -o name 2>/dev/null | wc -l | tr -d ' ')" 0 "$n: nothing the chart installed remains in the cluster"
done
expect "$(k get ns -o name | grep -c 'bp-sbx-r')" 0 "no run namespace remains"
expect "$(k get clusterrole lclus-role -o name 2>&1 | grep -c 'lclus-role$')" 0 "still no ClusterRole lclus-role"
expect "$(k -n krateo-system get job -o name 2>/dev/null | wc -l | tr -d ' ')" 0 "no Job exists in krateo-system"

step "11. The runner's NetworkPolicy, informational: does this cluster enforce it"
echo "      (the runner reached the registry over plain HTTP, DNS, the API server and ghcr.io with these policies in place: $(k -n krateo-sandbox get networkpolicy -o name | tr '\n' ' '))"

step "12. The verdict endpoint Secret is ABSENT from $VNS: an adapter-metered run fails at once, a host-metered run needs no Secret"
# The four runs are torn down. Remove the Secret the platform's observability chart would provision. Default deadlines throughout:
# what is asserted is that nothing waits for the verdict Job's hard deadline.
k -n $VNS delete secret clickhouse-sandbox-endpoint >/dev/null && pass "the Secret clickhouse-sandbox-endpoint is deleted from $VNS"
mkchart lnoh ok; mkchart lnosec ok
D_lnoh=$(push lnoh); D_lnosec=$(push lnosec)
for n in lnoh lnosec; do v=D_$n; [[ "${!v}" =~ ^sha256:[0-9a-f]{64}$ ]] && pass "$n is in the registry" || { fail "push of $n gave '${!v}'"; exit 1; }; done
record lnoh "$D_lnoh" "" ""; record lnosec "$D_lnosec" adapter "$USAGE"
T0=$(date +%s)
for n in lnoh lnosec; do run_flow "$n" && { R[$n]=$RID; pass "request for $n created, run $RID"; } || { fail "request for $n"; exit 1; }; done
vpod() { k -n $VNS get pod -l "job-name=sandbox-verdict-$1" "${@:2}"; }

step "12a. Adapter-metered, Secret absent: the verdict Job fails within seconds and names the missing Secret"
Z=${R[lnosec]}
waitFor 150 k -n $VNS get job "sandbox-verdict-$Z" && pass "the verdict Job sandbox-verdict-$Z was generated" || fail "no verdict Job"
expect "$(k -n $VNS get job "sandbox-verdict-$Z" -o jsonpath='{.spec.template.spec.volumes[0].secret.optional}' 2>/dev/null)" true "its Secret volume is optional"
vfailed() { [ "$(vpod "$Z" -o jsonpath='{.items[0].status.phase}' 2>/dev/null)" = Failed ]; }
waitFor 60 vfailed
expect "$(vpod "$Z" -o jsonpath='{.items[0].status.phase}' 2>/dev/null)" Failed "the verdict pod ran and failed (it was not held in ContainerCreating)"
expect "$(vpod "$Z" -o jsonpath='{.items[0].status.containerStatuses[0].state.terminated.exitCode}' 2>/dev/null)" 1 "  with exit code 1"
contains "$(k -n $VNS logs -l "job-name=sandbox-verdict-$Z" 2>&1)" "credential missing: clickhouse-sandbox-endpoint/$VNS" "its log names the missing Secret and namespace"
waitFor 150 filled lt lnosec; L=$(lt lnosec); T1=$(date +%s)
case "$L" in "Failed;$Z;20"*"Z;verdict-unavailable") pass "lnosec.last-test = $L";; *) fail "lnosec.last-test = '$L'"; diag lnosec "$Z";; esac
[ $((T1-T0)) -lt 240 ] && pass "the result was written $((T1-T0))s after the request (not after the verdict Job's hard deadline, $(k -n $VNS get job "sandbox-verdict-$Z" -o jsonpath='{.spec.activeDeadlineSeconds}')s)" || fail "the result took $((T1-T0))s"
expect "$(k -n $VNS get job "sandbox-verdict-$Z" -o jsonpath='{.status.conditions[?(@.type=="Failed")].reason}' 2>/dev/null)" BackoffLimitExceeded "the verdict Job failed by its own exit, not by DeadlineExceeded"
case "$L" in Passed*) fail "a Passed was written with no verdict";; *) pass "no Passed was written for lnosec";; esac
expect "$(k -n $VNS get cm "sandbox-verdict-$Z" -o name 2>/dev/null | wc -l | tr -d ' ')" 0 "no result ConfigMap exists for lnosec"

step "12b. Host-metered, Secret absent: no Secret volume, and the run passes install-only"
Y=${R[lnoh]}
waitFor 150 k -n $VNS get job "sandbox-verdict-$Y" && pass "the verdict Job sandbox-verdict-$Y was generated" || fail "no verdict Job"
expect "$(k -n $VNS get job "sandbox-verdict-$Y" -o jsonpath='{.spec.template.spec.volumes}' 2>/dev/null)" "" "its pod template has no volume (no Secret is mounted)"
waitFor 300 filled lt lnoh; L=$(lt lnoh)
case "$L" in "Passed (install-only);$Y;20"*Z) pass "lnoh.last-test = $L";; *) fail "lnoh.last-test = '$L'"; diag lnoh "$Y";; esac

step "12c. Teardown of both runs"
for n in lnosec lnoh; do
  r=${R[$n]}
  waitFor 150 gone "bp-sbx-$r" && pass "$n: the run namespace bp-sbx-$r is gone" || fail "$n: the run namespace bp-sbx-$r still exists"
  expect "$(A -n krateo-sandbox get cm "run-$n" -o name 2>/dev/null | wc -l | tr -d ' ')" 0 "$n: the request is deleted"
  waitFor 60 nojobs "$r"
  expect "$(k get jobs -A -o name 2>/dev/null | grep -cF "$r")" 0 "$n: no Job of run $r remains (runner and verdict)"
  waitFor 120 nopods "$r"
  expect "$(k get pods -A -l "krateo.io/sandbox-run-id=$r" -o name 2>/dev/null | wc -l | tr -d ' ')" 0 "$n: no pod of run $r remains in any namespace"
  expect "$(k get deploy,pods -A -l "app.kubernetes.io/instance=$n" -o name 2>/dev/null | wc -l | tr -d ' ')" 0 "$n: nothing the chart installed remains in the cluster"
done

step "13. The blueprint contract, through the real runner: blueprints that opted in with contract.version v2"
h upgrade --install blueprint-contract "$S/contract" -n kyverno --set record.enabled=false --wait > "$S/contract.log" 2>&1 \
  && pass "blueprint-contract (working tree, sandbox policy in Deny)" || { tail -5 "$S/contract.log"; fail "contract install"; exit 1; }
cready() { [ "$(k get validatingpolicy krateo-blueprint-descriptor-sandbox -o jsonpath='{.status.conditionStatus.ready}')" = true ]; }
waitFor 60 cready && pass "the sandbox contract policy is ready" || fail "the sandbox contract policy is not ready"; sleep 20
declare -A DG
fixturechart contract-fixture-conforming; fixturechart contract-fixture-bad-contract; mkchart cnone ok
for n in contract-fixture-conforming contract-fixture-bad-contract cnone; do
  D=$(push "$n"); [[ "$D" =~ ^sha256:[0-9a-f]{64}$ ]] && pass "$n is in the registry" || { fail "push of $n gave '$D'"; exit 1; }
  record "$n" "$D" "" ""
  A -n krateo-blueprint-records patch cm "blueprint-record-$n" --type merge -p '{"data":{"contract.version":"v2"}}' >/dev/null && pass "blueprint-record-$n opted in (contract.version v2)"
  DG[$n]=$D
  run_flow "$n" && { R[$n]=$RID; pass "request for $n created, run $RID"; } || { fail "request for $n"; exit 1; }
  expect "$(k get ns "bp-sbx-$RID" -o jsonpath='{.metadata.labels.krateo\.io/contract-version}' 2>/dev/null)" v2 "$n: the run namespace carries the contract stamp"
done

poll contract-fixture-conforming contract-fixture-bad-contract cnone & POLLER2=$!

step "13a. A descriptor that breaks a rule: Kyverno refuses it, the real runner reports install:contract:<rule id>"
waitFor 300 filled lt contract-fixture-bad-contract; L=$(lt contract-fixture-bad-contract)
case "$L" in "Failed;${R[contract-fixture-bad-contract]};20"*"Z;install:contract:ticketing-queue") pass "contract-fixture-bad-contract.last-test = $L";; *) fail "contract-fixture-bad-contract.last-test = '$L'"; diag contract-fixture-bad-contract "${R[contract-fixture-bad-contract]}";; esac
expect "$(rolloutHas contract-fixture-bad-contract.tested-contract)/$(rollout contract-fixture-bad-contract.tested-contract)" "yes/" "contract-fixture-bad-contract.tested-contract is written, empty: a stamped run that failed proves nothing"
contains "$(cat "$S/runner-contract-fixture-bad-contract.log" 2>/dev/null)" "blueprint-contract[ticketing-queue]" "the runner's log carries the policy's refusal"

step "13b. A conforming descriptor: Passed (install-only) and tested-contract v2 in the same write"
waitFor 300 filled lt contract-fixture-conforming; L=$(lt contract-fixture-conforming)
case "$L" in "Passed (install-only);${R[contract-fixture-conforming]};20"*Z) pass "contract-fixture-conforming.last-test = $L";; *) fail "contract-fixture-conforming.last-test = '$L'"; diag contract-fixture-conforming "${R[contract-fixture-conforming]}";; esac
expect "$(rollout contract-fixture-conforming.tested-digest)" "${DG[contract-fixture-conforming]}" "contract-fixture-conforming.tested-digest is the chart digest"
expect "$(rollout contract-fixture-conforming.tested-contract)" v2 "contract-fixture-conforming.tested-contract = v2"

step "13c. An opted-in blueprint that renders no descriptor"
waitFor 300 filled lt cnone; L=$(lt cnone)
case "$L" in "Failed;${R[cnone]};20"*"Z;install:contract:descriptor-missing") pass "cnone.last-test = $L";; *) fail "cnone.last-test = '$L'"; diag cnone "${R[cnone]}";; esac
expect "$(rolloutHas cnone.tested-contract)/$(rollout cnone.tested-contract)" "yes/" "cnone.tested-contract is written, empty"
expect "$(rolloutHas lpass.tested-contract)" no "a blueprint that has not opted in (lpass, an earlier run) has no tested-contract at all"

step "13d. Teardown of the three contract runs"
for n in contract-fixture-bad-contract contract-fixture-conforming cnone; do
  r=${R[$n]}
  waitFor 150 gone "bp-sbx-$r" && pass "$n: the run namespace bp-sbx-$r is gone" || fail "$n: the run namespace bp-sbx-$r still exists"
  waitFor 60 nojobs "$r"
  expect "$(k get jobs -A -o name 2>/dev/null | grep -cF "$r")" 0 "$n: no Job of run $r remains"
  waitFor 120 nopods "$r"
  expect "$(k get pods -A -l "krateo.io/sandbox-run-id=$r" -o name 2>/dev/null | wc -l | tr -d ' ')" 0 "$n: no pod of run $r remains in any namespace"
  expect "$(k get deploy,pods,cm -A -l "app.kubernetes.io/instance=$n" -o name 2>/dev/null | wc -l | tr -d ' ')" 0 "$n: nothing the chart installed remains in the cluster (descriptor included)"
done
