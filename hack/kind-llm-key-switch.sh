#!/usr/bin/env bash
# What the rotation's `switch` does inside the child, on a REAL vcluster 0.37.9 (kind, created and deleted inside this script; placeholder keys):
# the host Secret <cluster>-llm-client is changed IN PLACE, and vcluster's fromHost sync must carry the new content to krateo-system/llm-client-credential
# WITHOUT touching the vcluster config (no control-plane restart). Run by .github/workflows/llm-key-switch-kind.yaml.
# Measured: how long the child takes to see the new key, what a consumer that mounts the Secret and one that reads it as an env var each do, and that
# the config Secret, the StatefulSet generation and the control-plane pod are untouched. The agents' own roll when the key changes (kagent) is NOT
# covered here: see the pull request.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
cluster="llmswitch-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"; ns=tenant-vc; name=vc; cns=krateo-system
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
die() { echo "FAIL: $1"; K -n "$ns" get pods -o wide 2>&1 | head; K -n "$ns" logs "$name-0" --tail=30 2>&1 | tail -30; exit 1; }
pass() { echo "PASS: $1"; }
C() { K -n "$ns" exec probe -- kubectl --kubeconfig /kc/config --server "https://$name.$ns:443" "$@"; }
Ci() { K -n "$ns" exec -i probe -- kubectl --kubeconfig /kc/config --server "https://$name.$ns:443" "$@"; }
now() { date +%s.%N; }
sha() { sha256sum | cut -d' ' -f1; }
child_hash() { C -n "$cns" get secret llm-client-credential -o jsonpath='{.data.apiKey}' 2>/dev/null | base64 -d 2>/dev/null | sha; }
is_hash() { [ "$(child_hash)" = "$1" ]; }
poll() { local t=$1; shift; local i; for i in $(seq 1 "$t"); do "$@" && return 0; sleep 1; done; return 1; }
untouched() { echo "secret-rv=$(K -n "$ns" get secret "vc-config-$name" -o jsonpath='{.metadata.resourceVersion}') sts-gen=$(K -n "$ns" get sts "$name" -o jsonpath='{.metadata.generation}') pod-uid=$(K -n "$ns" get pod "$name-0" -o jsonpath='{.metadata.uid}') restarts=$(K -n "$ns" get pod "$name-0" -o jsonpath='{.status.containerStatuses[0].restartCount}')"; }

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
for f in "$root"/chart/ci/crds/*.yaml; do K apply -f "$f" >/dev/null; done
K wait --for=condition=Established crd --all --timeout=120s >/dev/null
K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null
K create namespace "$ns" >/dev/null
echo "STEP 1: render THIS chart (agents on) and take its Vcluster spec"
cp -R "$root/chart" "$work/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
H template "$name" "$work/chart" --dry-run=server -n "$ns" -f "$work/chart/ci/render-values.yaml" --set instanceName="$name" -s templates/vcluster.yaml > "$work/render.yaml"
python3 -I - "$work/render.yaml" "$work/values.yaml" "$work/host.yaml" <<'PY'
import sys, yaml
docs = [x for x in yaml.safe_load_all(open(sys.argv[1])) if x]
spec = [d for d in docs if d.get("kind") == "Vcluster"][0]["spec"]
spec.get("experimental", {}).get("deploy", {}).get("vcluster", {}).pop("helm", None)
cp = spec.setdefault("controlPlane", {})
cp.get("statefulSet", {}).pop("resources", None)
cp.setdefault("backingStore", {}).setdefault("etcd", {}).setdefault("deploy", {})["enabled"] = False
api = cp.get("distro", {}).get("k8s", {}).get("apiServer", {})
api["extraArgs"] = [a for a in api.get("extraArgs", []) if "authentication-config" not in a]
per = cp.get("statefulSet", {}).get("persistence", {})
per.pop("addVolumes", None); per.pop("addVolumeMounts", None)
spec.pop("sleep", None)
assert spec["sync"]["fromHost"]["secrets"]["mappings"]["byName"]["/vc-llm-client"] == "krateo-system/llm-client-credential"
yaml.safe_dump(spec, open(sys.argv[2], "w"))
host = [d for d in docs if d.get("kind") == "Secret" and d["metadata"]["name"] == "vc-llm-client"]
assert len(host) == 1
yaml.safe_dump(host[0], open(sys.argv[3], "w"))
PY
K delete storageclass zzz-ci-default --ignore-not-found >/dev/null
K1="$(python3 -I -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1]))["stringData"]["apiKey"])' "$work/host.yaml")"
H1="$(printf %s "$K1" | sha)"
pass "STEP 1: the spec maps /vc-llm-client to llm-client-credential and carries no key"
grep -q "$K1" "$work/values.yaml" && die "the Vcluster spec carries the key"
echo "STEP 2: vcluster 0.37.9 with that spec and the host Secret"
K -n "$ns" apply -f "$work/host.yaml" >/dev/null
H install "$name" vcluster --repo https://charts.loft.sh --version 0.37.9 -n "$ns" -f "$work/values.yaml" --wait --timeout 5m || die "vcluster did not install"
K -n "$ns" wait --for=condition=Ready "pod/$name-0" --timeout=300s >/dev/null || die "vcluster pod not ready"
K -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: probe}
spec:
  containers:
    - name: kubectl
      image: mirror.gcr.io/alpine/k8s:1.37.4@sha256:cab28545efcaa712d0493994d01040683f625ee4db65aa43c37d8e666a65a887
      command: [sleep, "7200"]
      volumeMounts: [{name: kc, mountPath: /kc, readOnly: true}]
  volumes:
    - name: kc
      secret: {secretName: "vc-$name", items: [{key: config, path: config}]}
YAML
K -n "$ns" wait --for=condition=Ready pod/probe --timeout=180s >/dev/null || die "probe pod not ready"
for i in $(seq 1 90); do C get ns "$cns" >/dev/null 2>&1 && break; sleep 3; done
poll 90 is_hash "$H1" || die "the synced Secret did not appear with the key"
pass "STEP 2: the child holds llm-client-credential with the first key"
echo "STEP 3: consumers on the synced Secret"
dep() { local n=$1 mode=$2 envblk="" volblk="" mntblk="" probe
  if [ "$mode" = env ]; then envblk="env: [{name: KEY, valueFrom: {secretKeyRef: {name: llm-client-credential, key: apiKey}}}]"; probe='test -n "$KEY"'
  else mntblk="volumeMounts: [{name: k, mountPath: /k, readOnly: true}]"; volblk="volumes: [{name: k, secret: {secretName: llm-client-credential}}]"; probe='test -s /k/apiKey'; fi
  Ci -n "$cns" apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: $n}
spec:
  replicas: 1
  selector: {matchLabels: {app: $n}}
  template:
    metadata: {labels: {app: $n}}
    spec:
      securityContext: {runAsNonRoot: true, runAsUser: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: c
          image: mirror.gcr.io/library/busybox:1.38.0@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5
          command: [sh, -c, "while true; do sleep 5; done"]
          securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
          $envblk
          $mntblk
          readinessProbe: {exec: {command: [sh, -c, '$probe']}, periodSeconds: 2}
      $volblk
YAML
}
dep consumer-env env; dep consumer-mount mount
C -n "$cns" rollout status deploy/consumer-env --timeout=240s >/dev/null || die "env consumer not ready"
C -n "$cns" rollout status deploy/consumer-mount --timeout=240s >/dev/null || die "mount consumer not ready"
envuid="$(C -n "$cns" get pod -l app=consumer-env -o jsonpath='{.items[0].metadata.uid}')"
BEFORE="$(untouched)"; echo "vcluster state before: $BEFORE"
pass "STEP 3: both consumers Ready on the first key"
echo "STEP 4: the switch: the host Secret takes the new key, in place"
K2="switch-$(head -c 24 /dev/urandom | base64 | tr -dc A-Za-z0-9)-0123456789-0123456789"; H2="$(printf %s "$K2" | sha)"
t=$(now)
K -n "$ns" patch secret vc-llm-client --type merge -p "{\"stringData\":{\"apiKey\":\"$K2\"}}" >/dev/null
poll 120 is_hash "$H2" || die "the child's Secret did not take the new key within 120 s"
tc="$(python3 -c "print('%.1f' % ($(now) - $t))")"
echo "SWITCH child Secret holds the new key ${tc}s after the host Secret changed"
mhash() { C -n "$cns" exec deploy/consumer-mount -- cat /k/apiKey 2>/dev/null | sha; }
is_m() { [ "$(mhash)" = "$H2" ]; }
poll 180 is_m || die "the mounted file did not follow"
tm="$(python3 -c "print('%.1f' % ($(now) - $t))")"
echo "SWITCH the volume-mounted file shows the new key ${tm}s after the host Secret changed (no pod restart)"
[ "$(C -n "$cns" exec deploy/consumer-env -- sh -c 'printf %s "$KEY"' | sha)" = "$H1" ] || echo "NOTE: the env consumer already shows the new key"
echo "SWITCH the env consumer, not restarted, still holds the first key: $([ "$(C -n "$cns" exec deploy/consumer-env -- sh -c 'printf %s "$KEY"' | sha)" = "$H1" ] && echo yes || echo no) (an env var is read at container start: the agents roll)"
[ "$(C -n "$cns" get pod -l app=consumer-env -o jsonpath='{.items[0].metadata.uid}')" = "$envuid" ] || die "the env consumer pod was replaced"
AFTER="$(untouched)"; echo "vcluster state after:  $AFTER"
[ "$BEFORE" = "$AFTER" ] || die "the vcluster config / control plane changed: before=[$BEFORE] after=[$AFTER]"
python3 -c "import sys; sys.exit(0 if $tc < 120 else 1)" || die "the child took ${tc}s"
pass "STEP 4: the new key reached the child in ${tc}s (file mount ${tm}s) with the config Secret, StatefulSet generation, pod UID and restart count unchanged: $AFTER"
echo "STEP 5: a restarted env consumer picks up the new key"
C -n "$cns" rollout restart deploy/consumer-env >/dev/null; C -n "$cns" rollout status deploy/consumer-env --timeout=240s >/dev/null
[ "$(C -n "$cns" exec deploy/consumer-env -- sh -c 'printf %s "$KEY"' | sha)" = "$H2" ] || die "the restarted env consumer does not hold the new key"
pass "STEP 5: after a restart the env consumer holds the new key"
echo "DONE"
