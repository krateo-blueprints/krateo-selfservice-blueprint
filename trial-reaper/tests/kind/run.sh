#!/usr/bin/env bash
# End-to-end test of the USD credit state on a kind cluster (run by .github/workflows/trial-reaper-credits.yaml).
#
#   real ClickHouse (SELECT-only user, queried readonly=2) -> the REAL trial-reaper chart ->
#   krateo-system/llm-credit-state -> the REAL selfservice chart rendered with helm's server-side
#   lookup (what a composition's reconcile does) -> the gateway key's metadata JSON.
#
# Two tenants: tenant-trial-t (trial, over its allowance) and tenant-std-s (standard, under it).
# Asserts: suspended trial -> `suspended: trial_exhausted` on the rendered key; standard under ->
# no field; standard over -> monthly_limit + suspended_until; ClickHouse down -> nothing changes and
# an Event is raised; simulated window rollover (the reaper's injectable clock, CREDIT_NOW) -> the
# field is removed; upgrade trial -> standard -> fresh window, field removed. The reaper must never
# touch a key Secret (their UIDs are compared). Secret CONTENT is never read or printed.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
NS=krateo-system
INTERVAL=15
WORK="$(mktemp -d)"
dump(){ echo "::group::reaper log"; kubectl -n $NS logs deploy/trial-reaper --tail=200 || true; echo "::endgroup::"
        echo "::group::llm-credit-state"; kubectl -n $NS get cm llm-credit-state -o jsonpath='{.data}' || true; echo; echo "::endgroup::"
        echo "::group::events"; kubectl -n $NS get events --field-selector involvedObject.name=llm-credit-state || true; echo "::endgroup::"; }
trap 'rc=$?; [ $rc = 0 ] || dump' EXIT
fail(){ echo "::error::$*"; exit 1; }
wait_for(){ local t=$1; shift; local i; for i in $(seq 1 "$t"); do if eval "$*" >/dev/null 2>&1; then return 0; fi; sleep 2; done; fail "timed out: $*"; }

# --- stamp the placeholder, work on copies
cp -R "$ROOT/trial-reaper" "$WORK/reaper"; cp -R "$ROOT/chart" "$WORK/chart"
sed -i "s/CHART_VERSION/0.0.0-ci/" "$WORK/reaper/Chart.yaml" "$WORK/chart/Chart.yaml"

# --- ClickHouse: an admin only to seed, and the reaper's SELECT-only user. Passwords are generated here.
ADMIN_PW="$(openssl rand -hex 16)"; CRED_PW="$(openssl rand -hex 16)"
echo "::add-mask::$ADMIN_PW"; echo "::add-mask::$CRED_PW"
kubectl create namespace $NS
kubectl -n $NS create secret generic ch-admin --from-literal=password="$ADMIN_PW"
kubectl -n $NS create secret generic clickhouse-credit-enforcer-credentials --from-literal=username=credit_enforcer --from-literal=password="$CRED_PW"
kubectl apply -f - <<YAML
apiVersion: v1
kind: Service
metadata: {name: clickhouse, namespace: $NS}
spec: {selector: {app: clickhouse}, ports: [{name: http, port: 8123}]}
---
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: clickhouse, namespace: $NS}
spec:
  serviceName: clickhouse
  replicas: 1
  selector: {matchLabels: {app: clickhouse}}
  template:
    metadata: {labels: {app: clickhouse}}
    spec:
      containers:
        - name: clickhouse
          image: clickhouse/clickhouse-server:26.8.36.3-alpine
          env:
            - {name: CLICKHOUSE_USER, value: admin}
            - {name: CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT, value: "1"}
            - name: CLICKHOUSE_PASSWORD
              valueFrom: {secretKeyRef: {name: ch-admin, key: password}}
          ports: [{containerPort: 8123}]
          readinessProbe: {httpGet: {path: /ping, port: 8123}, periodSeconds: 2}
          volumeMounts: [{name: data, mountPath: /var/lib/clickhouse}]
  volumeClaimTemplates:
    - metadata: {name: data}
      spec: {accessModes: [ReadWriteOnce], resources: {requests: {storage: 1Gi}}}
YAML
kubectl -n $NS rollout status statefulset/clickhouse --timeout=300s
chq(){ kubectl -n $NS exec -i clickhouse-0 -- sh -c 'clickhouse-client --user "$CLICKHOUSE_USER" --password "$CLICKHOUSE_PASSWORD" --multiquery'; }
chq <<SQL
CREATE TABLE IF NOT EXISTS default.otel_logs (
  Timestamp DateTime64(9) CODEC(Delta, ZSTD(1)),
  ServiceName LowCardinality(String),
  ScopeName String,
  Body String,
  LogAttributes Map(LowCardinality(String), String)
) ENGINE = MergeTree ORDER BY (ServiceName, Timestamp);
CREATE USER IF NOT EXISTS credit_enforcer IDENTIFIED BY '$CRED_PW';
GRANT SELECT ON default.otel_logs TO credit_enforcer;
SQL
# gateway access rows: tenant = the key's metadata.tenant = the CR's spec.instanceName
addspend(){ # $1 tenant $2 usd [$3 scope]
  echo "INSERT INTO default.otel_logs (Timestamp, ServiceName, ScopeName, Body, LogAttributes) VALUES (now64(9), 'krateo-gateway', '${3:-agentgateway.access}', 'access', map('tenant','$1','cost_usd','$2'));" | chq; }

# --- the fake composition CRD, the two tenants, their keys
kubectl apply -f - <<'YAML'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: selfservicekrateoes.composition.krateo.io}
spec:
  group: composition.krateo.io
  names: {kind: SelfserviceKrateo, plural: selfservicekrateoes, singular: selfservicekrateo}
  scope: Namespaced
  versions:
    - name: v1
      served: true
      storage: true
      schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}
YAML
for t in trial-t:acme std-s:globex; do
  ns="tenant-${t%%:*}"; inst="${t#*:}"
  kubectl create namespace "$ns"; kubectl label namespace "$ns" krateo.io/tenant=true
  kubectl -n "$ns" apply -f - <<YAML
apiVersion: composition.krateo.io/v1
kind: SelfserviceKrateo
metadata: {name: $inst}
spec: {instanceName: $inst}
YAML
  # a stand-in key Secret (dummy value): the reaper must leave it alone
  kubectl -n $NS create secret generic "$inst-llm-client-key" --from-literal="$inst"='{"keyHash":"sha256:00","metadata":{"tenant":"'"$inst"'"}}'
done
kubectl -n $NS create configmap tenant-plans --from-literal=tenant-std-s=standard
uid(){ kubectl -n $NS get secret "$1" -o jsonpath='{.metadata.uid}'; }
UID_ACME="$(uid acme-llm-client-key)"; UID_GLOBEX="$(uid globex-llm-client-key)"
sleep 2
addspend acme 4.0; addspend acme 3.6; addspend globex 3.0
addspend globex 500 some.other.scope   # not a gateway access row: must not count
addspend someone-else 999              # another tenant: must not count

# --- install the reaper (real chart), enforcing, a short interval
helm install trial-reaper "$WORK/reaper" -n $NS --set dryRun=false --set intervalSeconds=$INTERVAL \
  --set credits.enabled=true --set credits.clickhouse.url=http://clickhouse.$NS.svc:8123
kubectl -n $NS rollout status deploy/trial-reaper --timeout=300s

state(){ kubectl -n $NS get cm llm-credit-state -o jsonpath="{.data.$1}" 2>/dev/null | jq -c .; }
sfield(){ state "$1" | jq -r ".$2 // empty"; }
# the key metadata the selfservice chart renders for a tenant, with the cluster's own state via lookup
keymeta(){ # $1 namespace $2 instanceName
  helm template "$2" "$WORK/chart" --dry-run=server -n "$1" --set instanceName="$2" --set childAdmin.username=a \
    --set childAdmin.password=p --set childKrateo.agents.enabled=true --set childKrateo.agents.llmGatewayUrl=https://llm.test/v1 \
    | grep -F '"keyHash"' | sed 's/^ *//' | jq -c .metadata; }
num_eq(){ awk -v x="$1" -v y="$2" 'BEGIN{exit !(x != "" && x+0 == y+0)}'; }
meta_has(){ keymeta "$1" "$2" | jq -e "$3" >/dev/null; }

echo "== A trial over its lifetime allowance is suspended; standard under it is not"
wait_for 60 '[ "$(sfield tenant-trial-t state)" = suspended ]'
[ "$(sfield tenant-trial-t reason)" = trial_exhausted ] || fail "trial reason"
num_eq "$(sfield tenant-trial-t spentUsd)" 7.6 || fail "trial spend $(sfield tenant-trial-t spentUsd) != 7.6 (the other-scope/other-tenant rows must not count)"
[ -z "$(sfield tenant-trial-t suspendedUntil)" ] || fail "a trial has no end"
wait_for 30 '[ "$(sfield tenant-std-s state)" = active ]'
num_eq "$(sfield tenant-std-s spentUsd)" 3 || fail "standard spend $(sfield tenant-std-s spentUsd) != 3"
meta_has tenant-trial-t acme '.suspended == "trial_exhausted" and (has("suspended_until") | not) and .tenant == "acme"' || fail "rendered key lacks suspended: trial_exhausted: $(keymeta tenant-trial-t acme)"
meta_has tenant-std-s globex 'has("suspended") | not' || fail "active tenant's key carries a suspension: $(keymeta tenant-std-s globex)"

echo "== B standard over its monthly allowance: monthly_limit until the window ends"
addspend globex 38
wait_for 60 '[ "$(sfield tenant-std-s state)" = suspended ]'
[ "$(sfield tenant-std-s reason)" = monthly_limit ] || fail "std reason"
[ -n "$(sfield tenant-std-s suspendedUntil)" ] || fail "std suspendedUntil missing"
meta_has tenant-std-s globex ".suspended == \"monthly_limit\" and .suspended_until == \"$(sfield tenant-std-s suspendedUntil)\"" || fail "rendered key: $(keymeta tenant-std-s globex)"

echo "== C ClickHouse down: nobody is suspended or restored, an Event is raised"
before="$(kubectl -n $NS get cm llm-credit-state -o jsonpath='{.data}')"
kubectl -n $NS scale statefulset/clickhouse --replicas=0
wait_for 60 'kubectl -n $NS get events --field-selector reason=LLMCreditSpendUnavailable -o name | grep -q .'
sleep $((INTERVAL * 2))
[ "$(kubectl -n $NS get cm llm-credit-state -o jsonpath='{.data}')" = "$before" ] || fail "state changed while spend was unreadable"
kubectl -n $NS logs deploy/trial-reaper --tail=100 | grep -q 'spend unknown' || fail "no 'spend unknown' log"
kubectl -n $NS scale statefulset/clickhouse --replicas=1
kubectl -n $NS rollout status statefulset/clickhouse --timeout=300s

echo "== D simulated window rollover (reaper clock +40 days): the standard tenant's field is removed, the lifetime trial stays suspended"
FUTURE="$(date -u -d '+40 days' +%Y-%m-%dT%H:%M:%SZ)"
kubectl -n $NS set env deploy/trial-reaper CREDIT_NOW="$FUTURE"
kubectl -n $NS rollout status deploy/trial-reaper --timeout=300s
wait_for 60 '[ "$(sfield tenant-std-s state)" = active ]'
[ -z "$(sfield tenant-std-s reason)" ] && [ -z "$(sfield tenant-std-s suspendedUntil)" ] || fail "std reason survived the rollover"
meta_has tenant-std-s globex '(has("suspended") | not) and (has("suspended_until") | not)' || fail "field not removed after rollover: $(keymeta tenant-std-s globex)"
[ "$(sfield tenant-trial-t state)" = suspended ] || fail "lifetime trial must stay suspended"
kubectl -n $NS get events --field-selector reason=LLMCreditRestored -o name | grep -q . || fail "no LLMCreditRestored Event"

echo "== E upgrade trial -> standard: a fresh window, trial spend not carried"
kubectl -n $NS patch configmap tenant-plans --type merge -p '{"data":{"tenant-trial-t":"standard"}}'
wait_for 60 '[ "$(sfield tenant-trial-t plan)" = standard ] && [ "$(sfield tenant-trial-t state)" = active ]'
num_eq "$(sfield tenant-trial-t spentUsd)" 0 || fail "trial spend carried over"
meta_has tenant-trial-t acme 'has("suspended") | not' || fail "field not removed after upgrade: $(keymeta tenant-trial-t acme)"

echo "== F the reaper never touched a key Secret"
[ "$(uid acme-llm-client-key)" = "$UID_ACME" ] && [ "$(uid globex-llm-client-key)" = "$UID_GLOBEX" ] || fail "a key Secret was recreated"
echo "all assertions passed"
