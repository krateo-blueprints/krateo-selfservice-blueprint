#!/usr/bin/env bash
# The second layer's verdict path, live, on a disposable local kind cluster: Kyverno chart 3.9.2, blueprint-rollout 0.2.89
# from the registry, this chart from the working tree in runner.mode real, and the platform's ClickHouse fixture (the real
# /sandbox-verdict handler, pinned by commit) running IN the cluster. The runner image is a stand-in (hack/l2-standin) whose
# /runner ends at once and whose /verdict is the real binary: what is proven is the generation of the runner and verdict
# Jobs under the narrow Kyverno grants, the verdict Job's ConfigMap read, its Secret mount and NetworkPolicies, the verdict
# against the real handler, and the write-back on the verdict Job's status. Not a chart install (the runner's tests cover it).
#
#   usage (CI only): SCRATCH=<empty dir> STANDIN_REPO=<local image repository, tag 0.0.0-ci already built> FIXTURE_DIR=<fixture checkout dir> \
#                    CLICKHOUSE_IMAGE=<image> bash hack/kind-l2.sh
#
# One script holds the cluster's whole life. Every kubectl and helm call names --kubeconfig and --context. The ClickHouse
# login is generated here, only its SHA-256 reaches the fixture, the password goes into the Secret the platform's
# observability chart would provision and is never printed or written to a file.
set -uo pipefail
: "${SCRATCH:?}" "${STANDIN_REPO:?}" "${FIXTURE_DIR:?}" "${CLICKHOUSE_IMAGE:?}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
NAME=${NAME:-bpsbx-l2}
STANDIN_IMAGE="$STANDIN_REPO:0.0.0-ci"
KC="$SCRATCH/kubeconfig"; CTX="kind-$NAME"
VNS=krateo-sandbox-verdict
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
cleanup() {
  rc=$?
  echo; echo "== delete the cluster $NAME =="
  kind delete cluster --name "$NAME" 2>&1 | tail -2
  if kind get clusters 2>/dev/null | grep -qx "$NAME" || docker ps -a --format '{{.Names}}' | grep -q "^$NAME-"; then echo "FAIL  cluster $NAME still exists"; rc=1
  else echo "PASS  cluster $NAME is gone"; fi
  [ "$FAILS" = 0 ] || rc=1
  echo; echo "$N checks, $FAILS failed"; exit "$rc"
}
trap cleanup EXIT
command -v kind >/dev/null && command -v helm >/dev/null && command -v kubectl >/dev/null || { echo "need kind, helm and kubectl"; exit 2; }
S=$(mktemp -d); export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
cp -R "$HERE" "$S/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$S/chart/Chart.yaml"
RID_OF() { A -n krateo-sandbox get cm "run-$1" -o jsonpath='{.metadata.uid}' 2>/dev/null | tr -d - | cut -c1-12 | sed 's/^/r/'; }
rollout() { k -n krateo-system get cm blueprint-rollout -o json | python3 -c "import json,sys;print(json.load(sys.stdin).get('data',{}).get(sys.argv[1],''))" "$1"; }
DIG=sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
# record NAME METERING USAGE: register and validate a record as admin-a (the portal's Register and Validate steps)
record() {
  python3 - "$1" "$2" "$3" "$DIG" <<'PY' | A apply -f - >/dev/null
import json, sys
name, metering, usage, dig = sys.argv[1:5]
d = {"registered.by": "admin-a", "registered.at": "2026-12-05T08:00:00Z", "chart.url": "oci://example/" + name, "chart.version": "1.0.0",
     "chart.digest": dig, "chart.by": "admin-a", "chart.at": "2026-12-05T08:00:00Z"}
if metering: d["chart.metering"] = metering
if usage: d["chart.usage"] = usage
print(json.dumps({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "blueprint-record-" + name, "namespace": "krateo-blueprint-records"}, "data": d}))
PY
  A -n krateo-blueprint-records patch cm "blueprint-record-$1" --type merge -p "{\"data\":{\"validated.version\":\"1.0.0\",\"validated.digest\":\"$DIG\",\"validated.by\":\"admin-a\",\"validated.at\":\"2026-12-05T08:01:00Z\"}}" >/dev/null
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
diag() {   # what Kyverno and the Jobs said, when a step fails
  echo "      --- diag: background controller (Job, forbidden, generate) ---"
  k -n kyverno logs -l app.kubernetes.io/component=background-controller --tail=2000 2>&1 | grep -iE 'forbidden|cannot (list|watch|get|create)|failed to (list|watch)|jobs|krateo-sandbox-run|krateo-sandbox-writeback' | tail -40 | cut -c1-400 | sed 's/^/      /'
  echo "      --- diag: jobs ---"; k get jobs -A 2>&1 | sed 's/^/      /'
  echo "      --- diag: verdict pod logs ---"; k -n $VNS logs -l krateo.io/sandbox-role=verdict --tail=30 2>&1 | cut -c1-300 | sed 's/^/      /'
  echo "      --- diag: verdict Job ---"; k -n $VNS describe jobs 2>&1 | tail -30 | sed 's/^/      /'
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

step "0. The cluster, Kyverno 3.9.2, blueprint-rollout 0.2.89, the stand-in image"
kind create cluster --name "$NAME" --kubeconfig "$KC" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 180s > "$S/kind.log" 2>&1 || { tail -5 "$S/kind.log"; exit 1; }
kind load docker-image "$STANDIN_IMAGE" --name "$NAME" > "$S/load.log" 2>&1 && pass "stand-in image $STANDIN_IMAGE loaded into the cluster" || { tail -3 "$S/load.log"; fail "image load"; exit 1; }
h upgrade --install kyverno oci://ghcr.io/kyverno/charts/kyverno --version 3.9.2 -n kyverno --create-namespace --wait --timeout 8m > "$S/kyverno.log" 2>&1 \
  && pass "Kyverno chart 3.9.2" || { tail -5 "$S/kyverno.log"; fail "Kyverno install"; exit 1; }
# Kyverno serves, not only installed: the admission controller, its Service endpoint and the policy webhook (hack/wait-kyverno-ready.sh)
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/hack/wait-kyverno-ready.sh" kubectl --kubeconfig "$KC" --context "$CTX" || exit 1
for d in kyverno-admission-controller kyverno-background-controller kyverno-cleanup-controller kyverno-reports-controller; do
  k -n kyverno rollout status "deployment/$d" --timeout=180s >/dev/null 2>&1 && pass "$d is rolled out" || { fail "$d did not roll out"; exit 1; }
done
waitFor 90 policy_probe && pass "Kyverno policy webhook answers" || { fail "the Kyverno policy-validation webhook did not answer within 180s: $(policy_probe | head -c 300)"; exit 1; }
h upgrade --install blueprint-rollout oci://ghcr.io/krateo-blueprints/charts/blueprint-rollout --version 0.2.89 -n kyverno --wait > "$S/rollout.log" 2>&1 \
  && pass "blueprint-rollout 0.2.89" || { tail -5 "$S/rollout.log"; fail "rollout install"; exit 1; }
k create ns krateo-system >/dev/null 2>&1; k -n krateo-system create cm blueprint-rollout >/dev/null

step "1. The platform's ClickHouse fixture, in the cluster (namespace clickhouse-fixture)"
k create ns clickhouse-fixture >/dev/null
k -n clickhouse-fixture create cm fixture-users --from-file=sandbox-reader.yaml="$FIXTURE_DIR/users.d/sandbox-reader.yaml" >/dev/null
k -n clickhouse-fixture create cm fixture-config --from-file=sandbox-verdict.yaml="$FIXTURE_DIR/config.d/sandbox-verdict.yaml" >/dev/null
PW="$(openssl rand -hex 16)"; echo "::add-mask::${PW}"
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
            - {name: CLICKHOUSE_SKIP_USER_SETUP, value: "1"}
          ports: [{containerPort: 8123}]
          volumeMounts:
            - {name: users, mountPath: /etc/clickhouse-server/users.d/sandbox-reader.yaml, subPath: sandbox-reader.yaml, readOnly: true}
            - {name: config, mountPath: /etc/clickhouse-server/config.d/sandbox-verdict.yaml, subPath: sandbox-verdict.yaml, readOnly: true}
      volumes:
        - {name: users, configMap: {name: fixture-users}}
        - {name: config, configMap: {name: fixture-config}}
---
apiVersion: v1
kind: Service
metadata: {name: clickhouse-fixture, namespace: clickhouse-fixture}
spec: {selector: {app: clickhouse-fixture}, ports: [{port: 8123, targetPort: 8123}]}
YAML
waitFor 120 k -n clickhouse-fixture exec deploy/clickhouse-fixture -- clickhouse-client --query 'SELECT 1' && pass "ClickHouse answers" || { fail "ClickHouse did not answer"; k -n clickhouse-fixture logs deploy/clickhouse-fixture --tail=30 2>&1 | cut -c1-300; exit 1; }
k -n clickhouse-fixture exec -i deploy/clickhouse-fixture -- clickhouse-client --multiquery < "$FIXTURE_DIR/ddl.sql" && pass "the fixture's DDL is applied" || { fail "ddl"; exit 1; }

step "2. blueprint-sandbox (working tree) in real mode; the endpoint Secret is provisioned AFTER it (the documented order)"
API=$(k get endpoints kubernetes -o jsonpath='{.subsets[0].addresses[0].ip}'); DNS=$(k -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}')
echo "      API server $API, DNS $DNS"
h upgrade --install blueprint-sandbox "$S/chart" -n kyverno --wait \
  --set runner.mode=real --set runner.imageRepository="$STANDIN_REPO" --set ttl=3h --set activeDeadlineSeconds=180 --set teardownSchedule="0 0 1 1 *" \
  --set verdict.attempts=5 --set verdict.startAfterSeconds=10 --set verdict.observationSeconds=20 --set verdict.settleSeconds=0 \
  --set "networkPolicy.apiServerCIDRs={$API/32}" --set 'networkPolicy.egressDenyCIDRs={10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,169.254.0.0/16}' --set "networkPolicy.dnsCIDRs={$DNS/32}" \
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
# The policies are in force when their webhooks refuse: wait for the sandbox namespace guard's refusal.
for _ in $(seq 1 60); do o=$(k create ns bp-sbx-readiness 2>&1); grep -qF "set by the platform only" <<<"$o" && break; sleep 2; done
contains "$o" "set by the platform only" "the sandbox namespace guard is in force"
ready() { [ "$(k get generatingpolicy krateo-sandbox-run -o jsonpath='{.status.conditionStatus.ready}')" = true ]; }
waitFor 60 ready && pass "the run policy is ready" || fail "the run policy is not ready"; sleep 20

step "3. The grants: what Kyverno's background controller holds, and where"
BG="system:serviceaccount:kyverno:kyverno-background-controller"
c() { k --as="$BG" auth can-i "$@" 2>&1; }
expect "$(c create jobs.batch -n krateo-sandbox)" yes "it can create Jobs in krateo-sandbox"
expect "$(c create jobs.batch -n $VNS)" yes "it can create Jobs in $VNS"
expect "$(c create jobs.batch -n krateo-system)" no "it cannot create a Job in krateo-system"
expect "$(c create jobs.batch -n default)" no "it cannot create a Job in default"
# Which ClusterRoles grant the controller Jobs verbs, and which of them this chart renders. Informational: Kyverno's own
# roles are not this chart's, so what it must show is that NOTHING THIS CHART RENDERS grants Jobs cluster-wide.
k get clusterrole,clusterrolebinding -o json | python3 -c '
import json, sys
items = json.load(sys.stdin)["items"]
roles = {i["metadata"]["name"]: i for i in items if i["kind"] == "ClusterRole"}
bound = [b["roleRef"]["name"] for b in items if b["kind"] == "ClusterRoleBinding"
         and any(x.get("kind") == "ServiceAccount" and x.get("name") == "kyverno-background-controller" for x in b.get("subjects") or [])]
def jobs(r):
    return [x for x in r.get("rules") or [] if any(g in ("batch", "*") for g in x.get("apiGroups") or []) and any(v in ("jobs", "*") for v in x.get("resources") or [])]
for n in bound:
    j = jobs(roles[n])
    print("      ClusterRole bound to the background controller: %s%s" % (n, " -> Jobs rules: %s" % json.dumps(j) if j else ""))
    for a in (roles[n].get("aggregationRule") or {}).get("clusterRoleSelectors") or []:
        sel = a.get("matchLabels") or {}
        for rn, r in roles.items():
            if all((r["metadata"].get("labels") or {}).get(kk) == vv for kk, vv in sel.items()) and jobs(r):
                print("        aggregated from %s (%s) -> %s" % (rn, "THIS CHART" if rn.startswith("krateo-sandbox") else "not this chart", json.dumps(jobs(r))))
'
expect "$(k get clusterrole krateo-sandbox-kyverno-background -o json | python3 -c 'import json,sys;print(sum(1 for r in json.load(sys.stdin).get("rules") or [] if "jobs" in (r.get("resources") or []) and "batch" in (r.get("apiGroups") or [])))')" 0 "the ClusterRole this chart aggregates to Kyverno has no Jobs rule in real mode"
echo "      cluster-wide list on Jobs for the controller (from Kyverno's own roles, see above): $(c list jobs.batch --all-namespaces)"
expect "$(c get configmaps -n $VNS)" yes "it can read ConfigMaps in $VNS (the write-back's result read)"
expect "$(c get secrets -n $VNS)" no "it cannot read Secrets in $VNS"
VER="system:serviceaccount:$VNS:sandbox-verdict"
expect "$(k --as=$VER auth can-i get secrets -n $VNS 2>&1)" no "the verdict account holds no Secret verb"
expect "$(k --as=$VER auth can-i create configmaps -n $VNS 2>&1)" yes "the verdict account can create its result ConfigMap"
expect "$(k --as=$VER auth can-i update configmaps -n $VNS 2>&1)" no "  but not update it"
expect "$(k --as=$VER auth can-i get jobs.batch -n krateo-sandbox 2>&1)" yes "the verdict account can read the runner Job"
expect "$(k --as=$VER auth can-i create jobs.batch -n krateo-sandbox 2>&1)" no "  but not create one"

run_flow() {   # run_flow NAME: create the request, returns the run id in RID
  A -n krateo-sandbox create cm "run-$1" --from-literal=blueprint="$1" >/dev/null || return 1
  RID=$(RID_OF "$1"); [ -n "$RID" ]
}
await_jobs() {   # await_jobs RID: the runner Job and the verdict Job exist
  waitFor 90 k -n krateo-sandbox get job "sandbox-runner-$1" && pass "the runner Job sandbox-runner-$1 was generated in krateo-sandbox" || { fail "the runner Job was not generated"; diag; return 1; }
  waitFor 90 k -n $VNS get job "sandbox-verdict-$1" && pass "the verdict Job sandbox-verdict-$1 was generated in $VNS" || { fail "the verdict Job was not generated"; diag; return 1; }
}
lt() { rollout "$1.last-test"; }

step "4. Passed: an adapter-metered blueprint that declares instances.count, with its rows in ClickHouse"
USAGE='[{"name":"instances.count","unit":"count","kind":"gauge"}]'
record vpass adapter "$USAGE"; run_flow vpass && pass "request for vpass created, run $RID" || { fail "request"; exit 1; }
P=$RID; await_jobs "$P" || true
plant "$P" vpass && pass "rows planted for $P" || fail "plant"
waitFor 120 filled lt vpass; LT=$(lt vpass)
case "$LT" in "Passed;$P;20"*Z) pass "vpass.last-test = $LT";; *) fail "vpass.last-test = '$LT'"; diag;; esac
expect "$(k -n $VNS get cm "sandbox-verdict-$P" -o jsonpath='{.data.verdict}' 2>/dev/null)" pass "the result ConfigMap sandbox-verdict-$P says pass"
expect "$(k -n $VNS get cm "sandbox-verdict-$P" -o jsonpath='{.data.runId}/{.data.blueprint}' 2>/dev/null)" "$P/vpass" "  and echoes the run id and the blueprint"
expect "$(k -n $VNS get job "sandbox-verdict-$P" -o jsonpath='{.status.conditions[?(@.type=="Complete")].status}' 2>/dev/null)" True "the verdict Job is Complete"
expect "$(k -n $VNS get pod -l krateo.io/sandbox-role=verdict -o jsonpath='{.items[0].metadata.namespace}' 2>/dev/null)" "$VNS" "the verdict pod ran in $VNS"
expect "$(k -n krateo-system get job -o name 2>/dev/null | wc -l | tr -d ' ')" 0 "no Job exists in krateo-system"
expect "$(rollout vpass.tested-digest)" "$DIG" "vpass.tested-digest is the stamped digest"

step "5. Failed with a reason: the same declaration, no rows"
record vfail adapter "$USAGE"; run_flow vfail && pass "request for vfail created, run $RID" || { fail "request"; exit 1; }
F=$RID; await_jobs "$F" || true
waitFor 150 filled lt vfail; LF=$(lt vfail)
case "$LF" in "Failed;$F;20"*"Z;verdict:declared-missing,health-missing") pass "vfail.last-test = $LF";; *) fail "vfail.last-test = '$LF'"; diag;; esac
expect "$(k -n $VNS get cm "sandbox-verdict-$F" -o jsonpath='{.data.verdict}/{.data.reason}' 2>/dev/null)" "fail/declared-missing,health-missing" "the result ConfigMap says fail with the handler's reason words"

step "6. Passed (install-only): a host-metered blueprint, no ClickHouse rows needed"
record vhost "" ""; run_flow vhost && pass "request for vhost created, run $RID" || { fail "request"; exit 1; }
H=$RID; await_jobs "$H" || true
waitFor 120 filled lt vhost; LH=$(lt vhost)
case "$LH" in "Passed (install-only);$H;20"*Z) pass "vhost.last-test = $LH";; *) fail "vhost.last-test = '$LH'"; diag;; esac
expect "$(k -n $VNS get cm "sandbox-verdict-$H" -o jsonpath='{.data.verdict}' 2>/dev/null)" install-only "the result ConfigMap says install-only"

step "7. The verdict pod's network, informational: does this cluster enforce NetworkPolicy"
expect "$(k -n $VNS get networkpolicy -o name | wc -l | tr -d ' ')" 4 "the four verdict NetworkPolicies exist"
echo "      (the verdict Job reached ClickHouse, the API server and DNS with these policies in place; whether kindnet enforces them is not asserted here)"
