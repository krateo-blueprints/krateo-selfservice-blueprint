#!/usr/bin/env bash
# Spike: the write-back's verdict seam calls an HTTP endpoint from inside Kyverno (CEL http.Get).
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=${WORK:-$(mktemp -d)}; export WORK
. "$HERE/lib.sh"; . "$HERE/policy.sh"

# The test credential: generated here, masked, never printed. It is only ever grepped for ABSENCE.
PW=$(openssl rand -hex 16); echo "::add-mask::$PW"
USERNAME=sandbox-reader

jobs_cmd='pass'
run_job() {   # run_job <job-name> <run-id> <blueprint> [exit-code]
  local ec=${4:-0}
  kubectl apply -f - >/dev/null <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: $1
  namespace: sbx-jobs
  labels: {krateo.io/sandbox-run-id: "$2", krateo.io/sandbox-blueprint: "$3"}
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers: [{name: c, image: "python:3-alpine", command: ["python", "-c", "import sys; sys.exit($ec)"]}]
YAML
}
stats() { kubectl -n verdict-stub exec deploy/verdict-stub -- python -c "import urllib.request;print(urllib.request.urlopen('http://127.0.0.1:8123/_stats').read().decode())" 2>/dev/null; }
calls_for() { stats | jq -r --arg r "$1" '.by_run[$r] // 0'; }
cm_key() { kubectl -n krateo-system get cm blueprint-rollout -o json | jq -r --arg k "$1" '.data[$k] // empty'; }
wait_key() { local t0=$SECONDS; while [ $((SECONDS-t0)) -lt "${2:-120}" ]; do [ -n "$(cm_key "$1")" ] && return 0; sleep 2; done; return 1; }
collect_logs() {   # collect_logs <label>: every container of every Kyverno pod, plus events
  : >"$WORK/logs-$1.txt"
  for p in $(kubectl -n kyverno get pods -o name); do kubectl -n kyverno logs "$p" --all-containers --prefix >>"$WORK/logs-$1.txt" 2>&1; kubectl -n kyverno logs "$p" --all-containers --previous >>"$WORK/logs-$1.txt" 2>/dev/null; done
  kubectl get events -A -o json >"$WORK/events-$1.json"
}
absent() {   # absent <what> <file>: the password is not in the file. A control proves grep can see it.
  cp "$2" "$WORK/ctl.txt"; printf '%s\n' "$PW" >>"$WORK/ctl.txt"
  grep -qF -e "$PW" "$WORK/ctl.txt" || { fail "grep instrument cannot find a planted needle"; return; }
  if grep -qF -e "$PW" "$2"; then fail "the password IS present in $1 ($(wc -c <"$2") bytes scanned)"; else pass "the password is absent from $1 ($(wc -c <"$2") bytes scanned, planted-needle control found)"; fi
}

step "0. Kyverno $KYVERNO_VERSION with the platform values"
install_kyverno || exit 1
kyverno_ready || exit 1

step "1. Fixtures: stub server, one Secret, namespaced Role on that ONE Secret, rollout ConfigMap"
kubectl create ns krateo-system >/dev/null 2>&1; kubectl create ns verdict-stub >/dev/null; kubectl create ns sbx-jobs >/dev/null
kubectl -n krateo-system create secret generic verdict-endpoint --from-literal=username="$USERNAME" --from-literal=password="$PW" >/dev/null
kubectl -n krateo-system create cm blueprint-rollout --from-literal=seed=1 >/dev/null
kubectl -n verdict-stub create secret generic stub-expect --from-literal=user="$USERNAME" --from-literal=pass="$PW" >/dev/null
kubectl -n verdict-stub create cm stub-code --from-file=stub.py="$HERE/stub.py" >/dev/null
kubectl apply -f - >/dev/null <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata: {name: verdict-stub, namespace: verdict-stub}
spec:
  replicas: 1
  selector: {matchLabels: {app: verdict-stub}}
  template:
    metadata: {labels: {app: verdict-stub}}
    spec:
      containers:
        - name: stub
          image: python:3-alpine
          command: [python, -u, /code/stub.py]
          env:
            - {name: EXPECT_USER, valueFrom: {secretKeyRef: {name: stub-expect, key: user}}}
            - {name: EXPECT_PASS, valueFrom: {secretKeyRef: {name: stub-expect, key: pass}}}
          ports: [{containerPort: 8123}]
          readinessProbe: {tcpSocket: {port: 8123}}
          volumeMounts: [{name: code, mountPath: /code}]
      volumes: [{name: code, configMap: {name: stub-code}}]
---
apiVersion: v1
kind: Service
metadata: {name: verdict-stub, namespace: verdict-stub}
spec: {selector: {app: verdict-stub}, ports: [{port: 8123, targetPort: 8123}]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: read-verdict-endpoint, namespace: krateo-system}
rules: [{apiGroups: [""], resources: [secrets], resourceNames: [verdict-endpoint], verbs: [get]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: read-verdict-endpoint, namespace: krateo-system}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: read-verdict-endpoint}
subjects: [{kind: ServiceAccount, name: kyverno-background-controller, namespace: kyverno}]
YAML
kubectl -n verdict-stub rollout status deploy/verdict-stub --timeout=180s >/dev/null && pass "stub server is up" || { fail "stub did not start"; kubectl -n verdict-stub describe pods | tail -20; exit 1; }
BG=system:serviceaccount:kyverno:kyverno-background-controller
for what in "get secret/verdict-endpoint -n krateo-system" "patch configmap/blueprint-rollout -n krateo-system" "get job -n sbx-jobs"; do
  echo "can-i $what as background controller: $(kubectl auth can-i $what --as=$BG 2>&1)"
done
echo "can-i get secrets (other name) in krateo-system: $(kubectl auth can-i get secret/something-else -n krateo-system --as=$BG 2>&1)  (the platform values grant secrets get cluster-wide; so the Role below is redundant on that install)"
echo "ClusterRoleBindings naming the kyverno background SA with secrets: $(kubectl get clusterrole -o json | jq -r '[.items[] | select(.rules[]? | (.resources // []) | index("secrets")) | .metadata.name] | map(select(test("kyverno"))) | join(",")')"
kubectl get role -n krateo-system read-verdict-endpoint -o json | jq -c '{kind, ns: .metadata.namespace, rules}'
echo "ClusterRole created by this spike for the Secret: none"
waitFor 60 bash -c "kubectl auth can-i patch configmap/blueprint-rollout -n krateo-system --as=$BG | grep -q yes" && pass "aggregated grants reached the background controller" || fail "aggregation of configmap patch grant"

step "2. The policy (http source, background.enabled: false)"
policy_yaml verdict-http-writeback http false >"$WORK/policy-http-false.yaml"
if out=$(kubectl apply -f "$WORK/policy-http-false.yaml" 2>&1); then pass "policy accepted: $out"; else fail "policy refused (http.Get/base64 availability): $(trim 1500 <<<"$out")"; echo "$out"; exit 1; fi
waitFor 120 bash -c "kubectl get mutatingpolicies.policies.kyverno.io verdict-http-writeback -o jsonpath='{.status.conditionStatus.ready}' | grep -q true" && pass "policy Ready" || { fail "policy not Ready"; kubectl get mutatingpolicies.policies.kyverno.io verdict-http-writeback -o json | jq -c .status; }
kubectl get mutatingpolicies.policies.kyverno.io verdict-http-writeback -o json | jq -c .status

step "3. Happy path: a labelled Job reaches Complete (assertions 1-3)"
before=$(calls_for r-ok); echo "stub calls for r-ok before: $before"
run_job job-ok r-ok b
kubectl -n sbx-jobs wait --for=condition=complete job/job-ok --timeout=180s >/dev/null && pass "Job job-ok reached Complete" || fail "Job did not complete"
if wait_key b.last-test 150; then pass "ConfigMap patched after Complete"; else fail "no patch within 150s"; fi
sleep 30   # settle: any duplicate evaluation would land by now
n=$(calls_for r-ok)
[ "$n" -ge 1 ] && pass "1. the call happened when the labelled Job reached Complete (stub saw $n)" || fail "1. no call reached the stub"
[ "$n" -eq 1 ] && pass "2. exactly one call for that terminal Job" || fail "2. calls for r-ok = $n (want 1)"
v=$(cm_key b.last-test); echo "patched b.last-test = $v"
grep -Eq '^Passed;r-ok;[0-9T:Z-]+$' <<<"$v" && pass "3. last-test content is Passed;<run>;<time>" || fail "3. unexpected last-test content: $v"
echo "ConfigMap data keys now: $(kubectl -n krateo-system get cm blueprint-rollout -o json | jq -c '.data | keys')"
echo "stub log (header names + user, no password):"; kubectl -n verdict-stub logs deploy/verdict-stub | grep r-ok | trim 800; echo
stats | jq -c '{total, auth_bad}' ; [ "$(stats | jq .auth_bad)" = 0 ] && pass "stub saw a correct Basic credential on every request" || fail "stub rejected a credential"

step "4. A Failed Job (same labels): written as Failed, no call"
run_job job-failed r-failed bf 1
sleep 5; wait_key bf.last-test 150 && pass "Failed Job produced a patch: $(cm_key bf.last-test)" || fail "no patch for the Failed Job"
sleep 20; n=$(calls_for r-failed); [ "$n" -eq 0 ] && pass "a Failed Job writes without calling the endpoint (the call is only evaluated for a Complete Job): calls=$n" || fail "calls for r-failed = $n (want 0)"

step "5. Endpoint answers 500, garbage, a foreign run id, and 500 carrying a PASS body (assertion 4)"
SCEN="r-500:b500 r-garbage:bgarb r-wrongrun:bwrong r-500json:b500json"
for pair in $SCEN; do
  rid=${pair%%:*}; bp=${pair##*:}
  run_job "job-$rid" "$rid" "$bp"
  kubectl -n sbx-jobs wait --for=condition=complete "job/job-$rid" --timeout=180s >/dev/null || fail "job $rid not complete"
done
sleep 60
for pair in $SCEN; do
  rid=${pair%%:*}; bp=${pair##*:}
  c=$(calls_for "$rid"); k=$(cm_key "$bp.last-test")
  echo "$rid: stub calls=$c, $bp.last-test='${k}', $bp.diag(what http.Get returned)='$(cm_key "$bp.diag")'"
  [ "$c" -ge 1 ] && pass "4. the stub received the call for $rid ($c)" || fail "4. no call for $rid"
  if [ -z "$k" ]; then pass "4. $rid: NO patch applied"
  elif grep -q '^Passed;' <<<"$k"; then fail "4. $rid: a PASSED verdict was written from a failed/garbage/foreign answer: $k (diag $(cm_key "$bp.diag"))"
  else pass "4. $rid: a patch WAS applied, but only Failed;...;verdict-unavailable, never Passed"; fi
done
echo "--- Kyverno background controller: what it logged about these runs (normal level, trimmed, timestamps stripped) ---"
collect_logs mid
grep 'kyverno-background-controller' "$WORK/logs-mid.txt" | grep -E 'r-500|r-garbage|r-wrongrun|b500|bgarb|request failed|sandbox-verdict|verdict-stub|UpdateRequest|mutate' | sed -E 's/\x1b\[[0-9;]*m//g; s/\x1b\[[0-9;]*m//g' | cut -c1-330 | head -20
echo "(count of background-controller lines naming a run id or the endpoint: $(grep 'kyverno-background-controller' "$WORK/logs-mid.txt" | grep -cE 'r-500|r-garbage|r-wrongrun|sandbox-verdict|verdict-stub'))"

step "6. Idempotence: a repeated update of an evaluated Job neither calls nor writes"
before=$(calls_for r-ok); kubectl -n sbx-jobs annotate job job-ok touch=1 --overwrite >/dev/null; kubectl -n sbx-jobs patch job job-ok --subresource=status --type=merge -p '{"status":{"ready":0}}' >/dev/null 2>&1 || true
sleep 25; after=$(calls_for r-ok); [ "$before" = "$after" ] && pass "no extra call after a repeat status update ($before -> $after)" || note "extra call after repeat update ($before -> $after)"

step "7. A slow endpoint (60 s) does not wedge later runs"
run_job job-slow r-slow bslow
sleep 5
run_job job-after r-after bafter
t0=$SECONDS; wait_key bafter.last-test 150 && pass "a later run was still written while the slow one was in flight ($((SECONDS-t0))s)" || fail "a later run was not written within 150s of a slow call"
sleep 70; echo "slow run (60 s answer): calls=$(calls_for r-slow) patch='$(cm_key bslow.last-test)' (a call that outlives Kyverno's apiCallTimeout=30s fails; Kyverno retries the evaluation)"; collect_logs slow; grep -E 'r-slow|bslow|deadline|timeout' "$WORK/logs-slow.txt" | cut -c1-420 | sort -u | head -8

step "8. Debug-level logging, then the password check (assertion 5)"
echo "background controller args before: $(kubectl -n kyverno get deploy kyverno-background-controller -o jsonpath='{.spec.template.spec.containers[0].args}')"
kubectl -n kyverno patch deploy kyverno-background-controller --type json -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--v=6"}]' >/dev/null
kubectl -n kyverno rollout status deploy/kyverno-background-controller --timeout=180s >/dev/null && pass "background controller restarted at --v=6" || fail "restart at --v=6"
kyverno_ready >/dev/null 2>&1; sleep 20
run_job job-debug r-debug bdebug
wait_key bdebug.last-test 150 && pass "run at debug level patched: $(cm_key bdebug.last-test)" || fail "debug-level run not patched"
sleep 20
echo "debug-level lines naming the run or the call (trimmed):"; collect_logs final
sed -E 's/\x1b\[[0-9;]*m//g' "$WORK/logs-final.txt" >"$WORK/logs-final-plain.txt"
echo "(lines naming the debug run or the endpoint: $(grep -cE 'r-debug|sandbox-verdict|verdict-stub' "$WORK/logs-final-plain.txt"); background-controller lines at --v=6 by logger:)"
grep 'kyverno-background-controller' "$WORK/logs-final-plain.txt" | grep -o 'logger=[^ ]*' | sort | uniq -c | sort -rn | head -8
grep -E 'r-debug|sandbox-verdict|verdict-stub' "$WORK/logs-final-plain.txt" | cut -c1-300 | head -8
absent "all Kyverno logs, normal and --v=6 (all controllers, current+previous)" "$WORK/logs-final.txt"
absent "Kyverno logs at normal level (mid snapshot)" "$WORK/logs-mid.txt"
absent "cluster Events" "$WORK/events-final.json"
echo "events mentioning the policy (trimmed): $(jq -r '.items[] | select((.message // "") | test("verdict|writeback")) | "\(.involvedObject.kind)/\(.involvedObject.name): \(.message)"' "$WORK/events-final.json" | cut -c1-250 | sort -u | head -5)"
echo "stub log still holds no password: $(kubectl -n verdict-stub logs deploy/verdict-stub | grep -cF -e "$PW") matches"

step "9. background.enabled true vs false for the mutateExisting path (assertion 6)"
echo "r-slow calls so far (retries of a call that outlives the 30 s timeout): $(calls_for r-slow); deleting that Job so it cannot be confused with a background scan"
kubectl -n sbx-jobs delete job job-slow >/dev/null; sleep 5
echo "per-run calls before switching: $(stats | jq -c .by_run)"
kubectl delete mutatingpolicies.policies.kyverno.io verdict-http-writeback >/dev/null
policy_yaml verdict-http-writeback http true >"$WORK/policy-http-true.yaml"
if out=$(kubectl apply -f "$WORK/policy-http-true.yaml" 2>&1); then pass "background.enabled: true is accepted with mutateExisting ($out)"; BGOK=1; else note "background.enabled: true REFUSED: $(trim 600 <<<"$out")"; BGOK=0; fi
if [ "$BGOK" = 1 ]; then
  waitFor 120 bash -c "kubectl get mutatingpolicies.policies.kyverno.io verdict-http-writeback -o jsonpath='{.status.conditionStatus.ready}' | grep -q true" && note "background:true policy Ready" || note "background:true policy not Ready: $(kubectl get mutatingpolicies.policies.kyverno.io verdict-http-writeback -o json | jq -c .status)"
  t=$(stats | jq .total); b1=$(stats | jq -c .by_run); sleep 150; t2=$(stats | jq .total)
  echo "existing, already-terminal Jobs re-evaluated by a background scan within 150s: calls $t -> $t2"; echo "per-run before: $b1"; echo "per-run after:  $(stats | jq -c .by_run)"
  [ "$t" = "$t2" ] && pass "6. background:true caused NO extra calls from existing Jobs (idle 150s)" || note "6. background:true caused $((t2-t)) extra calls from pre-existing Jobs"
  run_job job-bgtrue r-bgtrue bbgtrue
  if wait_key bbgtrue.last-test 150; then pass "6. mutateExisting also fires with background:true: $(cm_key bbgtrue.last-test)"; else note "6. background:true: the mutateExisting path did NOT patch"; fi
  sleep 20; n=$(calls_for r-bgtrue); echo "calls for r-bgtrue: $n"; [ "$n" -eq 1 ] && pass "6. background:true: exactly one call per Job" || note "6. background:true: $n calls for one Job"
fi

step "10. Transport failures (connection reset, then connection refused): the evaluation errors, nothing is written"
kubectl delete mutatingpolicies.policies.kyverno.io verdict-http-writeback >/dev/null 2>&1
kubectl apply -f "$WORK/policy-http-false.yaml" >/dev/null
waitFor 120 bash -c "kubectl get mutatingpolicies.policies.kyverno.io verdict-http-writeback -o jsonpath='{.status.conditionStatus.ready}' | grep -q true" || note "policy not Ready"
# Warm-up: a run that must succeed proves the policy is compiled and serving before the failure cases are created.
run_job job-warm r-warm bwarm
wait_key bwarm.last-test 150 && pass "10. warm-up run written (policy compiled and serving): $(cm_key bwarm.last-test)" || { fail "10. warm-up not written; the failure cases would not be trustworthy"; summary; exit 1; }
bg_lines() { kubectl -n kyverno logs deploy/kyverno-background-controller --since="$1" 2>&1 | sed -E 's/\x1b\[[0-9;]*m//g' | grep -v 'setup/\|logger=klog\|logger=config' | cut -c1-520 | tail -"${2:-12}"; }
run_job job-reset r-reset breset
kubectl -n sbx-jobs wait --for=condition=complete job/job-reset --timeout=120s >/dev/null || fail "job-reset not complete"
sleep 45; c1=$(calls_for r-reset); sleep 120; c2=$(calls_for r-reset)
echo "r-reset: the stub counted $c1 call(s) after 45 s and $c2 after 165 s (each one answered by closing the socket)"
[ "$c1" -ge 1 ] && pass "10. the call was made and the connection was reset" || fail "10. no call reached the stub"
[ -z "$(cm_key breset.last-test)" ] && pass "10. connection reset: NO patch applied (an evaluation error, not a verdict)" || fail "10. wrote on reset: $(cm_key breset.last-test)"
[ "$c2" -gt 1 ] && note "10. Kyverno RETRIED the failed evaluation ($c2 attempts in 165 s)" || note "10. Kyverno did NOT retry the failed evaluation (attempts: $c2)"
echo "background-controller lines (v=6) from the last 4 minutes:"; bg_lines 4m 14
echo "UpdateRequests now: $(kubectl -n kyverno get updaterequests.kyverno.io -o json 2>/dev/null | jq -c '[.items[] | {n: .metadata.name, state: .status.state, msg: (.status.message // "" | .[0:200])}] | .[0:8]')"
kubectl -n verdict-stub scale deploy/verdict-stub --replicas=0 >/dev/null; kubectl -n verdict-stub wait --for=delete pod -l app=verdict-stub --timeout=60s >/dev/null 2>&1
echo "stub endpoints while down: '$(kubectl -n verdict-stub get endpointslices -o jsonpath='{.items[*].endpoints}')'"
run_job job-refused r-refused brefused
kubectl -n sbx-jobs wait --for=condition=complete job/job-refused --timeout=120s >/dev/null || fail "job-refused not complete"
sleep 60
[ -z "$(cm_key brefused.last-test)" ] && pass "10. connection refused: NO patch applied" || fail "10. wrote on refused: $(cm_key brefused.last-test)"
echo "background-controller lines about the refused call (last 90 s):"; bg_lines 90s 10
kubectl -n verdict-stub scale deploy/verdict-stub --replicas=1 >/dev/null; kubectl -n verdict-stub rollout status deploy/verdict-stub --timeout=120s >/dev/null
if wait_key brefused.last-test 120; then note "10. after the endpoint came back the pending evaluation was retried and wrote: $(cm_key brefused.last-test)"; else note "10. the refused evaluation was NOT retried within 120s of the endpoint coming back (the run stays unwritten)"; fi
collect_logs refused
absent "Kyverno logs after the transport-failure cases" "$WORK/logs-refused.txt"
kubectl delete mutatingpolicies.policies.kyverno.io verdict-http-writeback >/dev/null 2>&1

summary
