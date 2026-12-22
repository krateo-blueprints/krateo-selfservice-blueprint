#!/usr/bin/env bash
# End-to-end test of the USD credit state on a kind cluster (run by .github/workflows/trial-reaper-credits.yaml).
#
#   real showback 0.4.0 (over a real ClickHouse, reads authenticated by TokenReview) seeded with `gateway` usage records -> the REAL trial-reaper
#   chart -> krateo-system/llm-credit-state -> the REAL selfservice chart rendered with helm's server-side
#   lookup (what a composition's reconcile does) -> the gateway key's metadata JSON.
#
# Two tenants: tenant-trial-t (owner alice, trial, over its allowance) and tenant-std-s (owner bob, standard,
# under it). Asserts: the key carries `owner` from the namespace label; suspended trial -> `suspended:
# trial_exhausted`; standard under -> no field; standard over -> monthly_limit + suspended_until; showback
# down -> nothing changes and an Event is raised; simulated window rollover (the reaper's injectable clock,
# CREDIT_NOW) -> the field is removed; upgrade trial -> standard -> fresh window, field removed. The reaper
# must never touch a key Secret (their UIDs are compared). An admin allowance override (ConfigMap
# tenant-credit-allowances, keyed by owner) suspends a tenant far under the plan allowance while an identical tenant
# without an entry stays active; deleting the entry restores it. Secret CONTENT is never read or printed.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
NS=krateo-system
INTERVAL=15
SHOWBACK_VERSION=0.4.0
WORK="$(mktemp -d)"
dump(){ echo "::group::reaper log"; kubectl -n $NS logs deploy/trial-reaper --tail=200 || true; echo "::endgroup::"
        echo "::group::showback log"; kubectl -n $NS logs deploy/showback --tail=100 || true; echo "::endgroup::"
        echo "::group::llm-credit-state"; kubectl -n $NS get cm llm-credit-state -o jsonpath='{.data}' || true; echo; echo "::endgroup::"
        echo "::group::events"; kubectl -n $NS get events --field-selector involvedObject.name=llm-credit-state || true; echo "::endgroup::"; }
trap 'rc=$?; kill ${PF:-} 2>/dev/null || true; [ $rc = 0 ] || dump' EXIT
fail(){ echo "::error::$*"; exit 1; }
wait_for(){ local t=$1; shift; local i; for i in $(seq 1 "$t"); do if eval "$*" >/dev/null 2>&1; then return 0; fi; sleep 2; done; fail "timed out: $*"; }

# --- stamp the placeholder, work on copies
cp -R "$ROOT/trial-reaper" "$WORK/reaper"; cp -R "$ROOT/chart" "$WORK/chart"
cp -R "$ROOT/child-platform-profile" "$WORK/profile"; cp -R "$ROOT/child-platform-profile-crd" "$WORK/profile-crd"
sed -i "s/CHART_VERSION/0.0.0-ci/" "$WORK/reaper/Chart.yaml" "$WORK/chart/Chart.yaml" "$WORK/profile/Chart.yaml" "$WORK/profile-crd/Chart.yaml"

# --- the selfservice chart reads the platform-wide settings from the ChildPlatformProfile `default` (a lookup) and refuses to render
# without it: install the CRD (child-platform-profile-crd) and then the default CR (child-platform-profile), as the platform does.
helm template profile-crd "$WORK/profile-crd" | kubectl apply -f -
kubectl wait --for=condition=Established crd/childplatformprofiles.selfservice.krateo.io --timeout=60s
helm template profile "$WORK/profile" -s templates/profile.yaml | kubectl apply -f -

# --- ClickHouse (showback's store) and showback 0.4.0, the published chart
# The test store runs with the default user open (CLICKHOUSE_SKIP_USER_SETUP, a throwaway cluster-internal ClickHouse,
# nothing in it but test rows). Reads (GET /v1/usage/sum) are allowed to the reaper's ServiceAccount, for llm_cost_usd only.
kubectl create namespace $NS
kubectl apply -f - <<YAML
apiVersion: v1
kind: Service
metadata: {name: clickhouse, namespace: $NS}
spec: {selector: {app: clickhouse}, ports: [{name: http, port: 8123}, {name: native, port: 9000}]}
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
          image: mirror.gcr.io/clickhouse/clickhouse-server:26.11.25.11-alpine@sha256:a0e767d4da1247655e5a57ff43aa0b98744e5b71ee1d42847bd4984943458f81
          env:
            - {name: CLICKHOUSE_SKIP_USER_SETUP, value: "1"}
          ports: [{containerPort: 8123}, {containerPort: 9000}]
          readinessProbe: {httpGet: {path: /ping, port: 8123}, periodSeconds: 2}
          volumeMounts: [{name: data, mountPath: /var/lib/clickhouse}]
  volumeClaimTemplates:
    - metadata: {name: data}
      spec: {accessModes: [ReadWriteOnce], resources: {requests: {storage: 1Gi}}}
YAML
kubectl -n $NS rollout status statefulset/clickhouse --timeout=300s
kubectl -n $NS create serviceaccount seeder
helm install showback oci://ghcr.io/krateo-platformops/charts/showback --version "$SHOWBACK_VERSION" -n $NS \
  --set clickhouse.address=clickhouse.$NS.svc:9000 \
  --set "auth.writers[0].user=system:serviceaccount:$NS:seeder" --set "auth.writers[0].sources={gateway}" --set "auth.writers[0].admin=true" \
  --set "auth.readers[0].user=system:serviceaccount:$NS:trial-reaper" --set "auth.readers[0].metrics={llm_cost_usd}"
kubectl -n $NS rollout status deploy/showback --timeout=300s
kubectl -n $NS port-forward svc/showback 18080:8080 >/dev/null 2>&1 & PF=$!
wait_for 30 'curl -fsS localhost:18080/readyz'
TOKEN="$(kubectl -n $NS create token seeder --audience showback --duration 1h)"; echo "::add-mask::$TOKEN"
sb_post(){ curl -fsS -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' "localhost:18080$1" -d "$2" >/dev/null; }
# Unpriced on purpose: no price list is created, the raw read counts usage whatever its price.
# Time: the reaper's injectable clock (CREDIT_NOW) is set one hour ahead, so the 5-minute windows seeded after the
# tenants' signup instant are in the past of the reaper's `now`.
BASE="$(( $(date -u +%s) / 300 * 300 ))"; SEQ=0
at(){ date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
addspend(){ # $1 owner $2 usd: one gateway record in a 5-minute window after the signup, source gateway, tenant = the owner
  SEQ=$((SEQ + 1)); local ws=$((BASE + SEQ * 300))
  sb_post /v1/usage "{\"org\":\"krateo\",\"tenant\":\"$1\",\"blueprint\":\"llm-gateway\",\"resourceId\":\"gateway-$SEQ\",\"metric\":\"llm_cost_usd\",\"quantity\":$2,\"unit\":\"USD\",\"windowStart\":\"$(at $ws)\",\"windowEnd\":\"$(at $((ws + 300)))\",\"source\":\"gateway\"}"; }

# --- the fake composition CRD, the two tenants (owner = the namespace label), their keys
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
for t in trial-t:acme:alice std-s:globex:bob; do
  IFS=: read -r short inst owner <<<"$t"; ns="tenant-$short"
  kubectl create namespace "$ns"; kubectl label namespace "$ns" krateo.io/tenant=true "krateo.io/tenant-user=$owner"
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
# The reaper chart now creates krateo-system/tenant-onboarding, which selfservice-krateo takes as the sign of a PLATFORM: a tenant's own settings
# (here the gateway address) are then ignored and the platform's ConfigMap decides, as on a real platform.
kubectl -n $NS create configmap selfservice-platform --from-literal=llm-gateway-url=https://llm.test/v1
uid(){ kubectl -n $NS get secret "$1" -o jsonpath='{.metadata.uid}'; }
UID_ACME="$(uid acme-llm-client-key)"; UID_GLOBEX="$(uid globex-llm-client-key)"
addspend alice 4.0; addspend alice 3.6; addspend bob 3.0
addspend carol 999        # another owner: must not count

# --- install the reaper (real chart), enforcing, a short interval; showback at its default URL
# This cluster has no Kyverno (the re-login policy and the credit sync have their own e2e, trial-reaper/tests/kind/): no policy CRDs to apply.
helm install trial-reaper "$WORK/reaper" -n $NS -f "$WORK/reaper/ci/render-values.yaml" --set dryRun=false --set trial.acceptEndingAtHours=168 --set intervalSeconds=$INTERVAL --set credits.enabled=true --set reloginPolicy.enabled=false --set creditSync.enabled=false
kubectl -n $NS set env deploy/trial-reaper CREDIT_NOW="$(at $((BASE + 3600)))"
kubectl -n $NS rollout status deploy/trial-reaper --timeout=300s

state(){ kubectl -n $NS get cm llm-credit-state -o jsonpath="{.data.$1}" 2>/dev/null | jq -c .; }
sfield(){ state "$1" | jq -r ".$2 // empty"; }
# the key metadata the selfservice chart renders for a tenant, with the cluster's own state via lookup
keymeta(){ # $1 namespace $2 instanceName
  helm template "$2" "$WORK/chart" --dry-run=server -n "$1" --set instanceName="$2" --set childAdmin.username=a \
    --set childKrateo.agents.enabled=true --set childKrateo.agents.llmGatewayUrl=https://llm.test/v1 \
    | grep -F '"keyHash"' | sed 's/^ *//' | jq -c .metadata; }
num_eq(){ awk -v x="$1" -v y="$2" 'BEGIN{exit !(x != "" && x+0 == y+0)}'; }
meta_has(){ keymeta "$1" "$2" | jq -e "$3" >/dev/null; }

echo "== A trial over its lifetime allowance is suspended; standard under it is not"
wait_for 60 '[ "$(sfield tenant-trial-t state)" = suspended ]'
[ "$(sfield tenant-trial-t reason)" = trial_exhausted ] || fail "trial reason"
num_eq "$(sfield tenant-trial-t spentUsd)" 7.6 || fail "trial spend $(sfield tenant-trial-t spentUsd) != 7.6 (another owner's records must not count)"
[ "$(sfield tenant-trial-t owner)" = alice ] || fail "owner not taken from the namespace label"
[ -z "$(sfield tenant-trial-t suspendedUntil)" ] || fail "a trial has no end"
wait_for 30 '[ "$(sfield tenant-std-s state)" = active ]'
num_eq "$(sfield tenant-std-s spentUsd)" 3 || fail "standard spend $(sfield tenant-std-s spentUsd) != 3"
meta_has tenant-trial-t acme '.suspended == "trial_exhausted" and (has("suspended_until") | not) and .tenant == "acme" and .owner == "alice"' || fail "rendered key lacks suspended: trial_exhausted / owner: $(keymeta tenant-trial-t acme)"
meta_has tenant-std-s globex '(has("suspended") | not) and .owner == "bob"' || fail "active tenant's key: $(keymeta tenant-std-s globex)"

echo "== B standard over its monthly allowance: monthly_limit until the window ends"
addspend bob 38
wait_for 60 '[ "$(sfield tenant-std-s state)" = suspended ]'
[ "$(sfield tenant-std-s reason)" = monthly_limit ] || fail "std reason"
[ -n "$(sfield tenant-std-s suspendedUntil)" ] || fail "std suspendedUntil missing"
meta_has tenant-std-s globex ".suspended == \"monthly_limit\" and .suspended_until == \"$(sfield tenant-std-s suspendedUntil)\"" || fail "rendered key: $(keymeta tenant-std-s globex)"

echo "== C showback down: nobody is suspended or restored, an Event is raised"
before="$(kubectl -n $NS get cm llm-credit-state -o jsonpath='{.data}')"
kubectl -n $NS scale deploy/showback --replicas=0
wait_for 60 'kubectl -n $NS get events --field-selector reason=LLMCreditSpendUnavailable -o name | grep -q .'
sleep $((INTERVAL * 2))
[ "$(kubectl -n $NS get cm llm-credit-state -o jsonpath='{.data}')" = "$before" ] || fail "state changed while spend was unreadable"
kubectl -n $NS logs deploy/trial-reaper --tail=100 | grep -q 'spend unknown' || fail "no 'spend unknown' log"
kubectl -n $NS port-forward deploy/trial-reaper 19102:9102 >/dev/null 2>&1 & PF2=$!
wait_for 15 'curl -fsS localhost:19102/metrics | grep -q "^reaper_spend_read_errors_total{code=\"network\"} [1-9]"' || { kill $PF2; fail "reaper_spend_read_errors_total{code=network} not exposed"; }
kill $PF2 2>/dev/null || true
kubectl -n $NS scale deploy/showback --replicas=1
kubectl -n $NS rollout status deploy/showback --timeout=300s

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

echo "== G admin allowance override: one tenant with a tiny override is suspended, a twin without one is not"
# tenant-ovr-t (owner dave) has an entry of 0.05 USD in krateo-system/tenant-credit-allowances; tenant-ctl-t (owner erin) has none.
# Both trials get the same seeded spend (1.0 USD), far under the 7.5 plan allowance and far over 0.05.
for t in ovr-t:dave ctl-t:erin; do
  IFS=: read -r short owner <<<"$t"; ns="tenant-$short"
  kubectl create namespace "$ns"; kubectl label namespace "$ns" krateo.io/tenant=true "krateo.io/tenant-user=$owner"
done
# the port-forward from the start pointed at the showback pod scaled away in C: open a new one
kill "$PF" 2>/dev/null || true
kubectl -n $NS port-forward svc/showback 18080:8080 >/dev/null 2>&1 & PF=$!
wait_for 30 'curl -fsS localhost:18080/readyz'
BASE="$(( $(date -u +%s) / 300 * 300 ))"   # windows after the new tenants' signup, before the reaper clock (D moved it +40 days)
addspend dave 1.0; addspend erin 1.0
kubectl -n $NS create configmap tenant-credit-allowances --from-literal=dave=0.05
wait_for 60 '[ "$(sfield tenant-ovr-t state)" = suspended ]'
[ "$(sfield tenant-ovr-t reason)" = trial_exhausted ] || fail "override tenant reason"
[ "$(sfield tenant-ovr-t allowanceSource)" = override ] || fail "override tenant source: $(state tenant-ovr-t)"
num_eq "$(sfield tenant-ovr-t allowanceUsd)" 0.05 || fail "override tenant allowance $(sfield tenant-ovr-t allowanceUsd) != 0.05"
wait_for 60 '[ "$(sfield tenant-ctl-t state)" = active ]'
[ "$(sfield tenant-ctl-t allowanceSource)" = plan ] || fail "control tenant source: $(state tenant-ctl-t)"
num_eq "$(sfield tenant-ctl-t allowanceUsd)" 7.5 || fail "control tenant allowance $(sfield tenant-ctl-t allowanceUsd) != 7.5"
num_eq "$(sfield tenant-ctl-t spentUsd)" 1 || fail "control tenant spend $(sfield tenant-ctl-t spentUsd) != 1"
meta_has tenant-ovr-t ovr '.suspended == "trial_exhausted" and .owner == "dave"' || fail "override tenant's key not suspended: $(keymeta tenant-ovr-t ovr)"
meta_has tenant-ctl-t ctl '(has("suspended") | not) and .owner == "erin"' || fail "control tenant's key: $(keymeta tenant-ctl-t ctl)"
echo "== G2 removing the override restores the plan allowance"
kubectl -n $NS delete configmap tenant-credit-allowances
wait_for 60 '[ "$(sfield tenant-ovr-t state)" = active ] && [ "$(sfield tenant-ovr-t allowanceSource)" = plan ]'

echo "== F the reaper never touched a key Secret"
[ "$(uid acme-llm-client-key)" = "$UID_ACME" ] && [ "$(uid globex-llm-client-key)" = "$UID_GLOBEX" ] || fail "a key Secret was recreated"
echo "all assertions passed"
