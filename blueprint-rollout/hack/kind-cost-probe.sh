#!/usr/bin/env bash
# How the guards scale (hack/kind-scale.sh): the rollout guard against a ConfigMap of growing size, the record guard against the largest
# permitted record, one ordinary write each, on a throw-away kind cluster with
# the real Kyverno the chart targets (Kyverno 3.9.2 = v1.19.2, as docs/blueprint-rollout.md requires).
#
# The cluster's whole life is inside this one script: create, install, test, delete by its exact name (trap, so
# also on failure). Run it inside one heavy-job slot:   ~/krateo/heavy.sh blueprint-rollout/hack/kind-test.sh
# It never touches another cluster, writes only its own kubeconfig (every kubectl/helm call names it), refuses to
# start with less than 10 GiB free in the container runtime, and never reads a Secret.
# Needs kind, kubectl, helm and docker on PATH. Env: KIND_NODE_IMAGE (default mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5, pinned by digest).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
kyverno_chart=3.9.2
cluster="rollout-scale-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }

docker pull -q "$node_image" >/dev/null
free_kb="$(docker run --rm --entrypoint df "$node_image" -Pk / | awk 'NR==2{print $4}')"; echo "free in the container runtime: ${free_kb} KiB"
[ -n "$free_kb" ] && [ "$free_kb" -ge $((10 * 1024 * 1024)) ] || { echo "FAIL: less than 10 GiB free in the container runtime (${free_kb:-unknown} KiB)"; exit 1; }

cp -R "$here" "$work/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
for i in kyverno kyvernopre background-controller; do
  img="reg.kyverno.io/kyverno/$i:v1.19.2"
  if docker image inspect "$img" >/dev/null 2>&1; then kind load docker-image "$img" --name "$cluster" >/dev/null; fi
done
helm --kubeconfig "$kc" --kube-context "kind-$cluster" install kyverno kyverno --repo https://kyverno.github.io/kyverno \
  --version "$kyverno_chart" -n kyverno --create-namespace --wait --timeout 6m \
  --set cleanupController.enabled=false --set reportsController.enabled=false --set admissionController.replicas=1
# Kyverno serves, not only installed: the admission controller, its Service endpoint and the policy webhook (hack/wait-kyverno-ready.sh)
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/hack/wait-kyverno-ready.sh" kubectl --kubeconfig "$kc" --context "kind-$cluster" || exit 1
K -n kyverno get deploy -o wide | sed -n 1,5p
# A ready Deployment is not a serving webhook: wait (bounded, 180s) until Kyverno's policy-validation webhook answers a
# server-side dry run of a minimal valid ValidatingPolicy, the path the chart install takes next.
webhook_deadline=$((SECONDS + 180))
until K apply --dry-run=server -f - >/dev/null 2>"$work/probe.err" <<'YAML'
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata: {name: readiness-probe}
spec:
  validationActions: [Audit]
  matchConstraints: {resourceRules: [{apiGroups: [""], apiVersions: [v1], operations: [CREATE], resources: [configmaps]}]}
  validations: [{expression: "true", message: "probe"}]
YAML
do
  [ "$SECONDS" -lt "$webhook_deadline" ] || { echo "FAIL: the Kyverno policy-validation webhook did not answer within 180s: $(head -c 300 "$work/probe.err")"; exit 1; }
  sleep 2
done
echo "PASS: Kyverno policy webhook answers"


set +e
ns=probe
K create namespace "$ns" >/dev/null
K create role harness -n "$ns" --verb='*' --resource=configmaps >/dev/null
K create rolebinding harness -n "$ns" --role=harness --user=admin-b >/dev/null
ADM() { K --as=admin-b --as-group=admins "$@"; }
# variants: name|expression (od = old data, nd = new data)
cat > "$work/variants.txt" <<'EOF'
I-optional-new|size(dyn(object.data).map(k, k).filter(k, dyn(object.data)[k] != dyn(oldObject.data)[?k].orValue("-"))) >= 0
J-optional-old|size(dyn(oldObject.data).map(k, k).filter(k, dyn(oldObject.data)[k] != dyn(object.data)[?k].orValue("-"))) >= 0
K-bound|cel.bind(od, dyn(oldObject.data), cel.bind(nd, dyn(object.data), size(nd.map(k, k).filter(k, nd[k] != od[?k].orValue("-")) + od.map(k, k).filter(k, nd[?k].orValue("-") == "-")) >= 0))
EOF
mk() { python3 - "$1" "$2" > "$3" <<'PY'
import json, sys
n, ver = int(sys.argv[1]), sys.argv[2]
d = {"bp%05d.last-test" % i: "Passed;run-1;2026-12-01T12:00:00Z" for i in range(n)}
d["rev"] = ver
json.dump({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "c", "namespace": "probe"}, "data": d}, sys.stdout)
PY
}
while IFS='|' read -r vname expr; do
  [ -n "$vname" ] || continue
  K delete validatingpolicy probe --ignore-not-found >/dev/null 2>&1
  python3 - "$expr" > "$work/pol.json" <<'PY'
import json, sys
json.dump({"apiVersion": "policies.kyverno.io/v1", "kind": "ValidatingPolicy", "metadata": {"name": "probe"},
  "spec": {"validationActions": ["Deny"], "failurePolicy": "Fail", "evaluation": {"admission": {"enabled": True}, "background": {"enabled": False}},
   "autogen": {"validatingAdmissionPolicy": {"enabled": False}},
   "matchConstraints": {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "probe"}}, "resourceRules": [{"apiGroups": [""], "apiVersions": ["v1"], "operations": ["UPDATE"], "resources": ["configmaps"]}]},
   "validations": [{"expression": sys.argv[1], "message": "probe says no"}]}}, sys.stdout)
PY
  K apply -f "$work/pol.json" >/dev/null || { echo "PROBE $vname: policy refused"; continue; }
  sleep 15
  line="PROBE $vname:"
  for N in 100 300 600 1200 2400; do
    K -n "$ns" delete configmap c --ignore-not-found >/dev/null 2>&1
    mk "$N" 1 "$work/c1.json"; K apply -f "$work/c1.json" >/dev/null 2>&1
    mk "$N" 2 "$work/c2.json"
    out="$(ADM apply -f "$work/c2.json" 2>&1)"; rc=$?
    if [ $rc = 0 ]; then r=ok; elif grep -qi "cost" <<<"$out"; then r=COST; else r="other($(head -c 60 <<<"$out" | tr '\n' ' '))"; fi
    line="$line N=$N:$r"
  done
  echo "$line"
done < "$work/variants.txt"
echo "PROBE done"
