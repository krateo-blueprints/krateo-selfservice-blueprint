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
ns=krateo-blueprint-records
K create namespace krateo-system >/dev/null
K create namespace "$ns" >/dev/null
K label namespace "$ns" app.kubernetes.io/part-of=krateo-blueprint-rollout >/dev/null
bg=system:serviceaccount:kyverno:kyverno-background-controller
# harness RBAC: the platform's identity and an administrator may write the rollout ConfigMap and the records (only the guards may refuse)
K -n krateo-system create role harness --verb=get,patch,update,create,delete --resource=configmaps >/dev/null
K -n krateo-system create rolebinding harness --role=harness --user="$bg" --user=admin-b >/dev/null
K -n "$ns" create role harness --verb=get,patch,update,create,delete --resource=configmaps >/dev/null
K -n "$ns" create rolebinding harness --role=harness --user=admin-b --user=reg-user >/dev/null
PLAT() { K --as="$bg" --as-group=system:serviceaccounts --as-group=system:serviceaccounts:kyverno "$@"; }
ADM() { K --as=admin-b --as-group=admins --as-group=krateo:loa:2 "$@"; }
D="sha256:$(printf 'c%.0s' $(seq 64))"
helm_install() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" upgrade --install blueprint-rollout "$work/chart" --set createRecordNamespace=false "$@" >/dev/null; }
helm_remove() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" uninstall blueprint-rollout >/dev/null 2>&1 || true; }
ready() { # the rollout and the record guards enforce: a platform-only key written by an administrator is refused by a message of the guard
  for i in $(seq 90); do
    out="$(ADM -n krateo-system patch configmap blueprint-rollout --type merge -p '{"data":{"probe.last-test":"x"}}' 2>&1 || true)"
    case "$out" in *"platform only"*|*"cost limit"*|*"cost"*) return 0;; esac; sleep 2
  done
  echo "FAIL: the guard never answered: $out"; return 1
}
verdict() { # <exit code> <output>
  if [ "$1" = 0 ]; then echo ok; elif grep -qi "cost limit\|cost budget\|exceeded" <<<"$2"; then echo "COST-ERROR"; else echo "refused: $(head -c 110 <<<"$2")"; fi
}
tm() { # <label> <identity function> <kubectl args...>: prints "label result seconds"
  local label=$1 who=$2; shift 2
  local t0 t1 out rc
  t0=$(date +%s.%N); out="$("$who" "$@" 2>&1)"; rc=$?; t1=$(date +%s.%N)
  printf 'SCALE %-44s %-14s %6.2fs\n' "$label" "$(verdict $rc "$out" | cut -c1-14)" "$(python3 -c "print($t1 - $t0)")"
  [ "$rc" = 0 ] || printf 'SCALE      detail: %s\n' "$(head -c 700 <<<"$out" | tr '\n' ' ')"
}
mkcm() { # <blueprints> <file>: a rollout ConfigMap of that many blueprints, 3 keys each (the guard's own keys)
  python3 - "$1" "$D" > "$2" <<'PY'
import json, sys
n, D = int(sys.argv[1]), sys.argv[2]
d = {}
for i in range(n):
    b = "bp%04d" % i
    d[b + ".stage"] = "platform"; d[b + ".last-test"] = "Passed;run-1;2026-12-01T12:00:00Z"; d[b + ".tested-digest"] = D
json.dump({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "blueprint-rollout", "namespace": "krateo-system", "labels": {"app.kubernetes.io/part-of": "krateo-blueprint-rollout"}}, "data": d}, sys.stdout)
PY
}
echo "SCALE == rollout guard: the ConfigMap holds N blueprints (3 keys each); one blueprint is added, as one write"
for N in ${SCALE_N:-1 2 3 5 8 12 20 30}; do
  helm_remove; K -n krateo-system delete configmap blueprint-rollout --ignore-not-found >/dev/null
  mkcm "$N" "$work/cm.json"; K apply -f "$work/cm.json" >/dev/null
  helm_install --set createConfig=false
  ready || continue
  echo "SCALE -- blueprints=$N keys=$((N*3))"
  tm "N=$N platform adds one blueprint (3 keys)" PLAT -n krateo-system patch configmap blueprint-rollout --type merge -p "{\"data\":{\"new.stage\":\"platform\",\"new.last-test\":\"Passed;run-2;2026-12-02T12:00:00Z\",\"new.tested-digest\":\"$D\"}}"
  tm "N=$N administrator adds an ordinary key" ADM -n krateo-system patch configmap blueprint-rollout --type merge -p '{"data":{"note":"x"}}'
  tm "N=$N platform changes ONE existing key" PLAT -n krateo-system patch configmap blueprint-rollout --type merge -p '{"data":{"bp0000.last-test":"Passed;run-3;2026-12-03T12:00:00Z"}}'
  python3 -c "import json;print(json.dumps({'data':{'bp%04d.last-test'%i:'Passed;run-4;2026-12-04T12:00:00Z' for i in range(min($N,100))}}))" > "$work/bulk.json"
  tm "N=$N platform changes $( [ "$N" -lt 100 ] && echo "$N" || echo 100) existing keys in one write" PLAT -n krateo-system patch configmap blueprint-rollout --type merge --patch-file "$work/bulk.json"
done
echo "SCALE == record guard: the largest permitted record, then an approval of it"
helm_remove; K -n krateo-system delete configmap blueprint-rollout --ignore-not-found >/dev/null
python3 - "$ns" "$D" > "$work/big.json" <<'PY'
import json, sys
ns, D = sys.argv[1:3]
usage = json.dumps([{"name": "m%03d" % i + "x" * 100, "unit": "u" * 32, "kind": "gauge"} for i in range(200)], separators=(",", ":"))
groups = json.dumps(sorted("g%03d.example.io/p" % i for i in range(100)), separators=(",", ":"))
d = {"chart.url": "oci://ghcr.io/example/charts/web", "chart.version": "1.2.0", "chart.digest": D, "registered.by": "admin-a", "registered.at": "2026-12-01T10:00:00Z",
     "validated.version": "1.2.0", "validated.digest": D, "validated.by": "admin-a", "validated.at": "2026-12-01T11:00:00Z", "chart.by": "admin-a", "chart.at": "2026-12-01T10:00:00Z",
     "chart.usage": usage, "chart.groups": groups}
json.dump({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "blueprint-record-big", "namespace": ns}, "data": d}, sys.stdout)
PY
K apply -f "$work/big.json" >/dev/null
python3 - "$D" > "$work/roll1.json" <<'PY'
import json, sys
D = sys.argv[1]
json.dump({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "blueprint-rollout", "namespace": "krateo-system", "labels": {"app.kubernetes.io/part-of": "krateo-blueprint-rollout"}},
           "data": {"big.stage": "platform", "big.last-test": "Passed;run-1;2026-12-01T12:00:00Z", "big.tested-digest": D}}, sys.stdout)
PY
K apply -f "$work/roll1.json" >/dev/null
helm_install --set createConfig=false
ready
usage="$(python3 -c "import json;print(json.load(open('$work/big.json'))['data']['chart.usage'])")"
groups="$(python3 -c "import json;print(json.load(open('$work/big.json'))['data']['chart.groups'])")"
python3 - "$D" "$usage" "$groups" > "$work/approve.json" <<'PY'
import json, sys
D, usage, groups = sys.argv[1:4]
json.dump({"data": {"approved.by": "admin-b", "approved.at": "2026-12-10T10:00:00Z", "approved.version": "1.2.0", "approved.digest": D, "approved.usage": usage, "approved.groups": groups}}, sys.stdout)
PY
echo "SCALE record: chart.usage $(wc -c <<<"$usage" | tr -d ' ') bytes (200 entries), chart.groups 100 names"
tm "record: an approval of the largest record" ADM -n "$ns" patch configmap blueprint-record-big --type merge --patch-file "$work/approve.json"
tm "record: an ordinary extra key on it (administrator)" ADM -n "$ns" patch configmap blueprint-record-big --type merge -p '{"data":{"note":"x"}}'
echo "SCALE done"
