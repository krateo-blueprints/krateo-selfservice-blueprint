#!/usr/bin/env bash
# The real race on the record guard (hack/kind-race.py): one client approves and one rejects the same digest at the same moment, as
# patches and as full replaces, with and without a resourceVersion, on a throw-away kind cluster with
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
cluster="rollout-race-$$"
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

ns=krateo-blueprint-records
K create namespace krateo-system
# The rollout ConfigMap the record guard reads at approval time (rule 18) is created, empty, by the chart itself
# (templates/config.yaml): no test result in it.
# Setup as cluster-admin, BEFORE the guards exist: the blueprint record for "web" (approved digest A) and a
# record that has no approval yet ("raw"). The registrant's RBAC is not the chart's job (docs), so grant it here.
K create namespace "$ns"
K label namespace "$ns" app.kubernetes.io/part-of=krateo-blueprint-rollout
D="sha256:$(printf 'c%.0s' $(seq 64))"
rounds="${ROUNDS:-50}"
names="sana sanr"
for m in patch patchrv put putrv; do
  for i in $(seq 0 $((rounds-1))); do names="$names $m$i"; done
  for o in ar ra; do names="$names sq$m$o"; done
done
python3 - "$ns" "$D" $names > "$work/records.json" <<'PY'
import json, sys
ns, D, names = sys.argv[1], sys.argv[2], sys.argv[3:]
items = []
for n in names:
    items.append({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "blueprint-record-" + n, "namespace": ns}, "data": {
        "chart.url": "oci://ghcr.io/example/charts/web", "chart.version": "1.2.0", "chart.digest": D,
        "registered.by": "admin-a", "registered.at": "2026-12-01T10:00:00Z",
        "validated.version": "1.2.0", "validated.digest": D, "validated.by": "admin-a", "validated.at": "2026-12-01T11:00:00Z",
        "chart.by": "admin-a", "chart.at": "2026-12-01T10:00:00Z"}})
json.dump({"apiVersion": "v1", "kind": "List", "items": items}, sys.stdout)
PY
K apply -f "$work/records.json" >/dev/null
echo "records created: $(K -n "$ns" get configmap -o name | wc -l)"
K -n "$ns" create role registrant --verb=get,create,update,patch,delete --resource=configmaps
K -n "$ns" create rolebinding registrant --role=registrant --user=reg-user
# The two racers may replace a record as well as patch it (the portal's approver role only patches): this is harness RBAC.
K -n "$ns" create rolebinding racers --role=registrant --user=admin-b --user=admin-c
# The test result the approval reads (rule 18) is written by the platform only. With ~600 keys the rollout guard's own cost limit refuses a
# later write, so the ConfigMap is created whole BEFORE the guards exist (the chart is told not to create it: createConfig=false).
python3 - "$D" $names > "$work/rollout.json" <<'PY'
import json, sys
D, names = sys.argv[1], sys.argv[2:]
d = {}
for n in names:
    d[n + ".stage"] = "platform"
    d[n + ".last-test"] = "Passed;run-1;2026-12-01T12:00:00Z"
    d[n + ".tested-digest"] = D
json.dump({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "blueprint-rollout", "namespace": "krateo-system", "labels": {"app.kubernetes.io/part-of": "krateo-blueprint-rollout"}}, "data": d}, sys.stdout)
PY
K apply -f "$work/rollout.json" >/dev/null
helm --kubeconfig "$kc" --kube-context "kind-$cluster" install blueprint-rollout "$work/chart" \
  --set createRecordNamespace=false --set createConfig=false
if ! K wait --for=jsonpath='{.status.conditionStatus.ready}'=true validatingpolicy/krateo-blueprint-record --timeout=120s; then
  K get validatingpolicy krateo-blueprint-record -o jsonpath='{.status}{"\n"}'; K -n kyverno logs deploy/kyverno-admission-controller --tail=40 || true; exit 1
fi
# Admission webhooks for a new policy are configured asynchronously: wait until a refusal is served.
for i in $(seq 60); do
  out="$(K -n "$ns" --as reg-user create configmap blueprint-record-probe --from-literal=chart.url=x 2>&1 || true)"
  case "$out" in *"registered.by must be the username"*) break;; esac; sleep 2
done
case "$out" in *"registered.by must be the username"*) ;; *) echo "FAIL: guard never became active: $out"; exit 1;; esac

# The harness works only if one approval and one rejection, alone, are accepted.
A_() { K -n "$ns" --as=admin-b --as-group=admins --as-group=krateo:loa:2 "$@"; }
R_() { K -n "$ns" --as=admin-c --as-group=admins --as-group=krateo:loa:2 "$@"; }
A_ patch configmap blueprint-record-sana --type merge -p "{\"data\":{\"approved.by\":\"admin-b\",\"approved.at\":\"2026-12-10T10:00:00Z\",\"approved.version\":\"1.2.0\",\"approved.digest\":\"$D\"}}" \
  || { echo "FAIL: one approval alone is refused, the race would prove nothing"; exit 1; }
R_ patch configmap blueprint-record-sanr --type merge -p "{\"data\":{\"rejected.by\":\"admin-c\",\"rejected.at\":\"2026-12-10T10:00:00Z\",\"rejected.version\":\"1.2.0\",\"rejected.digest\":\"$D\",\"rejected.reason\":\"The chart runs a privileged pod.\"}}" \
  || { echo "FAIL: one rejection alone is refused, the race would prove nothing"; exit 1; }
echo "harness: one approval and one rejection, alone, are accepted"

python3 "$(dirname "$0")/kind-race.py" "$kc" "kind-$cluster" "$ns" "$rounds" "$D"
