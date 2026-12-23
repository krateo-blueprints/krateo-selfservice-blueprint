#!/usr/bin/env bash
# Live proof of the credit sync's vcluster half, on a throw-away kind cluster with a REAL vcluster 0.37.9 (loft chart from charts.loft.sh).
# Run by .github/workflows/credit-fromhost-kind.yaml. The cluster's life is inside this script (create, test, delete by exact name, trap).
#
# What is real: the vcluster values are the Vcluster CR spec rendered by THIS chart (chart/, helm template --dry-run=server against the
# chart/ci platform), so the real sync.fromHost.configMaps mapping is used, not a copy. Only experimental.deploy (the nested Krateo
# installer), the control plane's resource requests / etcd sidecar and the step-up authentication-config volume are dropped, to fit a CI node; the `sync` section is untouched.
# The composition controller passes the CR spec to the loft/vcluster chart as its values, which is what `helm install -f` does here.
# OSS vcluster 0.37.9 (chart loft/vcluster): sync.fromHost.configMaps is an OSS feature; this is the chart version the platform pins
# (selfservice-status/hack/kind-live.sh), so it is the same sync engine the children run.
#
# The child is read through a probe pod in the host namespace that mounts the vcluster's own kubeconfig Secret as a volume; this script
# never reads that Secret. Steps (each prints its own STEP/PASS line):
#   3 a host ConfigMap tenant-credit appears in the child as krateo-system/tenant-credit with identical data
#   4 a change of the host copy reaches the child
#   5 an edit of the child copy is overwritten from the host (one way); the host copy is unchanged
#   6 the vcluster config Secret, the StatefulSet's pod template (its config hash annotation) and the control-plane pod are untouched across 3-5
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
cluster="credit-fromhost-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
ns=tenant-vc; name=vc
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
die() { echo "FAIL: $1"; K -n "$ns" get pods,pvc -o wide 2>&1 | head -20; K -n "$ns" describe pod "$name-0" 2>&1 | tail -30; K -n "$ns" get events 2>&1 | tail -15; echo "values used:"; head -c 3000 "$work/values.yaml" 2>/dev/null; K -n "$ns" logs "statefulset/$name" --tail=60 2>&1 | tail -60 || true; exit 1; }
pass() { echo "PASS: $1"; }
# the child, through the probe pod
C() { K -n "$ns" exec probe -- kubectl --kubeconfig /kc/config --server "https://$name.$ns:443" "$@"; }
child_state() { C -n krateo-system get cm tenant-credit -o jsonpath='{.data.state}|{.data.reason}|{.data.allowanceUsd}' 2>/dev/null; }
host_state() { K -n "$ns" get cm tenant-credit -o jsonpath='{.data.state}|{.data.reason}|{.data.allowanceUsd}'; }
poll() { local t=$1 want=$2 fn=$3 i; for i in $(seq 1 "$t"); do [ "$($fn)" = "$want" ] && return 0; sleep 2; done; return 1; }
untouched() { # the things a config change would touch
  echo "secret-rv=$(K -n "$ns" get secret "vc-config-$name" -o jsonpath='{.metadata.resourceVersion}') sts-gen=$(K -n "$ns" get sts "$name" -o jsonpath='{.metadata.generation}') pod-uid=$(K -n "$ns" get pod "$name-0" -o jsonpath='{.metadata.uid}') tmpl=$(K -n "$ns" get sts "$name" -o jsonpath='{.spec.template.metadata.annotations}' | sha256sum | cut -c1-16)"; }

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
for f in "$root"/chart/ci/crds/*.yaml; do K apply -f "$f" >/dev/null; done
K wait --for=condition=Established crd --all --timeout=120s >/dev/null
K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null
K create namespace "$ns" >/dev/null

echo "STEP 1: render the child vcluster values from this chart"
cp -R "$root/chart" "$work/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
H template "$name" "$work/chart" --dry-run=server -n "$ns" -f "$root/chart/ci/render-values.yaml" --set instanceName="$name" -s templates/vcluster.yaml > "$work/vc-cr.yaml"
python3 -I - "$work/vc-cr.yaml" "$work/values.yaml" <<'PY'
import sys, yaml, json
d = [x for x in yaml.safe_load_all(open(sys.argv[1])) if x and x.get("kind") == "Vcluster"][0]
spec = d["spec"]
# the credit mapping, plus the trial-info mapping (hack/kind-trial-info.sh proves that one)
# and the tag-properties mapping (hack/vcluster-config-determinism.sh; its host ConfigMap does not exist here, so it syncs nothing)
assert spec["sync"]["fromHost"]["configMaps"] == {"enabled": True, "mappings": {"byName": {"/tenant-credit": "krateo-system/tenant-credit", "/vc-trial-info": "krateo-system/tenant-trial-info", "/vc-tag-properties": "krateo-system/cmp-tag-properties"}}}, spec["sync"]
spec.get("experimental", {}).pop("deploy", None)
cp = spec.setdefault("controlPlane", {})
cp.get("statefulSet", {}).pop("resources", None)
cp.setdefault("backingStore", {}).setdefault("etcd", {}).setdefault("deploy", {})["enabled"] = False
# the child apiserver's step-up authentication-config (a host ConfigMap this test does not create) is not under test
api = cp.get("distro", {}).get("k8s", {}).get("apiServer", {})
api["extraArgs"] = [a for a in api.get("extraArgs", []) if "authentication-config" not in a]
per = cp.get("statefulSet", {}).get("persistence", {})
per.pop("addVolumes", None); per.pop("addVolumeMounts", None)
for k in ("sleep",): spec.pop(k, None)
yaml.safe_dump(spec, open(sys.argv[2], "w"))
print("fromHost:", json.dumps(spec["sync"]["fromHost"], sort_keys=True))
PY
pass "STEP 1: values rendered by the chart carry sync.fromHost.configMaps /tenant-credit -> krateo-system/tenant-credit"

echo "STEP 2: install vcluster 0.37.9 with those values"
# chart/ci declares a stand-in default StorageClass (no provisioner behind it) for the render gate (used above); kind's own `standard` provisions volumes.
K delete storageclass zzz-ci-default --ignore-not-found >/dev/null
H install "$name" vcluster --repo https://charts.loft.sh --version 0.37.9 -n "$ns" -f "$work/values.yaml" --wait --timeout 4m \
  || die "vcluster did not install"
K -n "$ns" wait --for=condition=Ready "pod/$name-0" --timeout=300s >/dev/null || die "vcluster pod not ready"
K -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: probe}
spec:
  containers:
    - name: kubectl
      image: mirror.gcr.io/alpine/k8s:1.37.4@sha256:cab28545efcaa712d0493994d01040683f625ee4db65aa43c37d8e666a65a887
      command: [sleep, "3600"]
      volumeMounts: [{name: kc, mountPath: /kc, readOnly: true}]
  volumes:
    - name: kc
      secret: {secretName: "vc-$name", items: [{key: config, path: config}]}
YAML
K -n "$ns" wait --for=condition=Ready pod/probe --timeout=180s >/dev/null || die "probe pod not ready"
for i in $(seq 1 60); do C get ns >/dev/null 2>&1 && break; sleep 3; done
C get ns >/dev/null 2>&1 || die "the child API did not answer"
C get ns krateo-system >/dev/null 2>&1 || C create namespace krateo-system >/dev/null
pass "STEP 2: vcluster 0.37.9 is up, the child answers, krateo-system exists in the child"
BEFORE="$(untouched)"; echo "vcluster config state before: $BEFORE"

echo "STEP 3: create host ConfigMap $ns/tenant-credit"
K -n "$ns" create configmap tenant-credit --from-literal=metered=true --from-literal=state=suspended --from-literal=reason=trial_exhausted \
  --from-literal=allowanceUsd=7.5 --from-literal=windowEnd= --from-literal=suspendedUntil= >/dev/null
poll 60 'suspended|trial_exhausted|7.5' child_state || die "the host ConfigMap did not appear in the child: '$(child_state)'"
H1="$(K -n "$ns" get cm tenant-credit -o json | python3 -I -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["data"], sort_keys=True))')"
C1="$(C -n krateo-system get cm tenant-credit -o json | python3 -I -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["data"], sort_keys=True))')"
[ "$H1" = "$C1" ] || die "child data differs from the host's: host=$H1 child=$C1"
pass "STEP 3: host $ns/tenant-credit appeared as krateo-system/tenant-credit in the child with identical data: $C1"

echo "STEP 4: update the host copy"
K -n "$ns" patch configmap tenant-credit --type merge -p '{"data":{"state":"active","reason":"","allowanceUsd":"40"}}' >/dev/null
poll 60 'active||40' child_state || die "the child copy did not follow the host: '$(child_state)'"
pass "STEP 4: the child copy followed the host update: state|reason|allowanceUsd = $(child_state)"

echo "STEP 5: edit the child copy"
HOST_BEFORE="$(host_state)"
C -n krateo-system patch configmap tenant-credit --type merge -p '{"data":{"state":"tampered","allowanceUsd":"999"}}' >/dev/null || die "could not edit the child copy"
echo "  child copy right after the edit: $(child_state)"
poll 90 "$HOST_BEFORE" child_state || die "the child edit was NOT overwritten from the host: child='$(child_state)' host='$HOST_BEFORE'"
[ "$(host_state)" = "$HOST_BEFORE" ] || die "the host copy changed after a child edit: $(host_state)"
pass "STEP 5: the child edit was overwritten from the host ($(child_state)); the host copy is unchanged ($(host_state))"

echo "STEP 6: the vcluster config did not change across steps 3-5"
AFTER="$(untouched)"; echo "vcluster config state after:  $AFTER"
[ "$BEFORE" = "$AFTER" ] || die "the vcluster config state changed: before=[$BEFORE] after=[$AFTER]"
pass "STEP 6: config Secret resourceVersion, StatefulSet generation, pod template (config hash) and control-plane pod UID are identical before and after: $AFTER"
