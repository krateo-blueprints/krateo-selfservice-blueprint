#!/usr/bin/env bash
# Spike, fallback: a platform Job calls the endpoint and writes a ConfigMap; the write-back's seam reads that ConfigMap.
# Runs after verdict-http.sh on the same cluster (it reuses the stub and the endpoint Secret).
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=${WORK:-$(mktemp -d)}; export WORK
. "$HERE/lib.sh"; . "$HERE/policy.sh"

kubectl -n verdict-stub get deploy verdict-stub >/dev/null 2>&1 || { fail "run verdict-http.sh first (stub missing)"; exit 1; }
PW=$(kubectl -n krateo-system get secret verdict-endpoint -o jsonpath='{.data.password}' | base64 -d); echo "::add-mask::$PW"
stats() { kubectl -n verdict-stub exec deploy/verdict-stub -- python -c "import urllib.request;print(urllib.request.urlopen('http://127.0.0.1:8123/_stats').read().decode())" 2>/dev/null; }
calls_for() { stats | jq -r --arg r "$1" '.by_run[$r] // 0'; }
cm_key() { kubectl -n krateo-system get cm blueprint-rollout -o json | jq -r --arg k "$1" '.data[$k] // empty'; }
wait_key() { local t0=$SECONDS; while [ $((SECONDS-t0)) -lt "${2:-120}" ]; do [ -n "$(cm_key "$1")" ] && return 0; sleep 2; done; return 1; }

step "1. Platform Job fixtures (its own ServiceAccount, a Role that can create ConfigMaps in one namespace only)"
kubectl create ns verdict-platform >/dev/null 2>&1; kubectl create ns sbx-jobs >/dev/null 2>&1
kubectl -n sbx-jobs create secret generic verdict-endpoint --from-literal=username=sandbox-reader --from-literal=password="$PW" >/dev/null 2>&1
kubectl apply -f - >/dev/null <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata: {name: verdict-writer, namespace: sbx-jobs}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: write-verdict, namespace: verdict-platform}
rules: [{apiGroups: [""], resources: [configmaps], verbs: [create]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: write-verdict, namespace: verdict-platform}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: write-verdict}
subjects: [{kind: ServiceAccount, name: verdict-writer, namespace: sbx-jobs}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: read-verdict-cm, namespace: verdict-platform}
rules: [{apiGroups: [""], resources: [configmaps], verbs: [get, list, watch]}]
YAML
# The background controller already reads configmaps cluster-wide through the aggregated grant of lib.sh.
platform_job() {   # platform_job <job-name> <run-id> <blueprint>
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
      serviceAccountName: verdict-writer
      restartPolicy: Never
      containers:
        - name: verdict
          image: python:3-alpine
          env:
            - {name: RUN, value: "$2"}
            - {name: BP, value: "$3"}
            - {name: U, valueFrom: {secretKeyRef: {name: verdict-endpoint, key: username}}}
            - {name: P, valueFrom: {secretKeyRef: {name: verdict-endpoint, key: password}}}
          command:
            - python
            - -c
            - |
              import base64, json, os, ssl, urllib.request
              run, bp = os.environ["RUN"], os.environ["BP"]
              auth = "Basic " + base64.b64encode((os.environ["U"] + ":" + os.environ["P"]).encode()).decode()
              r = urllib.request.Request("http://verdict-stub.verdict-stub.svc:8123/sandbox-verdict?param_run_id=%s&param_blueprint=%s" % (run, bp), headers={"Authorization": auth})
              d = json.loads(urllib.request.urlopen(r, timeout=15).read())
              tok = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read()
              cm = {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "sandbox-verdict-" + run},
                    "data": {"verdict": d["verdict"], "reasons": ",".join(x.get("reason", "") for x in d["reasons"]), "run_id": d["run_id"], "blueprint": d["blueprint"]}}
              q = urllib.request.Request("https://kubernetes.default.svc/api/v1/namespaces/verdict-platform/configmaps", data=json.dumps(cm).encode(),
                                         headers={"Authorization": "Bearer " + tok, "Content-Type": "application/json"}, method="POST")
              ctx = ssl.create_default_context(cafile="/var/run/secrets/kubernetes.io/serviceaccount/ca.crt")
              print("created", urllib.request.urlopen(q, context=ctx, timeout=15).status)
YAML
}

step "2. Write-back whose seam reads the ConfigMap (background.enabled: false)"
policy_yaml platform-writeback platform false >"$WORK/policy-platform.yaml"
if out=$(kubectl apply -f "$WORK/policy-platform.yaml" 2>&1); then pass "policy accepted: $out"; else fail "policy refused: $(trim 1500 <<<"$out")"; exit 1; fi
waitFor 120 bash -c "kubectl get mutatingpolicies.policies.kyverno.io platform-writeback -o jsonpath='{.status.conditionStatus.ready}' | grep -q true" && pass "policy Ready" || fail "policy not Ready"

step "3. Platform Job -> ConfigMap -> write-back"
platform_job job-plat r-plat bplat
kubectl -n sbx-jobs wait --for=condition=complete job/job-plat --timeout=180s >/dev/null && pass "platform Job completed" || { fail "platform Job did not complete"; kubectl -n sbx-jobs logs job/job-plat | tail -5; }
echo "verdict ConfigMap: $(kubectl -n verdict-platform get cm sandbox-verdict-r-plat -o json | jq -c .data)"
wait_key bplat.last-test 150 && pass "write-back patched from the ConfigMap: $(cm_key bplat.last-test)" || fail "no patch from the ConfigMap"
grep -Eq '^Passed;r-plat;' <<<"$(cm_key bplat.last-test)" && pass "content is Passed;r-plat;<time>" || fail "unexpected content"
[ "$(calls_for r-plat)" = 1 ] && pass "the endpoint was called once, by the platform Job (not by Kyverno)" || fail "calls for r-plat: $(calls_for r-plat)"

step "4. A labelled Job that ends with NO verdict ConfigMap"
kubectl apply -f - >/dev/null <<'YAML'
apiVersion: batch/v1
kind: Job
metadata: {name: job-nocm, namespace: sbx-jobs, labels: {krateo.io/sandbox-run-id: r-nocm, krateo.io/sandbox-blueprint: bnocm}}
spec:
  backoffLimit: 0
  template: {spec: {restartPolicy: Never, containers: [{name: c, image: "python:3-alpine", command: [python, -c, "pass"]}]}}
YAML
kubectl -n sbx-jobs wait --for=condition=complete job/job-nocm --timeout=120s >/dev/null; sleep 45
[ -z "$(cm_key bnocm.last-test)" ] && pass "no ConfigMap -> no patch (resource.Get error stops the evaluation)" || note "no ConfigMap wrote: $(cm_key bnocm.last-test)"
echo "background-controller lines (last 90 s):"; kubectl -n kyverno logs deploy/kyverno-background-controller --since=90s 2>&1 | sed -E 's/\x1b\[[0-9;]*m//g' | grep -v 'setup/\|logger=klog\|logger=config' | cut -c1-420 | tail -8

step "5. Platform Job against an endpoint that answers 500 (the Job itself fails; nothing is written)"
platform_job job-plat500 r-500plat b500plat
sleep 60
echo "job status: $(kubectl -n sbx-jobs get job job-plat500 -o jsonpath='{.status.conditions[*].type}')"
grep -Eq '^Failed;r-500plat;.*;verdict-unavailable$' <<<"$(cm_key b500plat.last-test)" && pass "the failed platform Job is written as Failed (never Passed), and no verdict ConfigMap exists: $(cm_key b500plat.last-test)" || fail "unexpected: '$(cm_key b500plat.last-test)'"
kubectl -n verdict-platform get cm sandbox-verdict-r-500plat >/dev/null 2>&1 && fail "a verdict ConfigMap exists for the failed run" || pass "no verdict ConfigMap was written for the failed run"
kubectl get cm -n verdict-platform -o name | sed 's/^/  platform cm: /'

kubectl delete mutatingpolicies.policies.kyverno.io platform-writeback >/dev/null 2>&1
summary
