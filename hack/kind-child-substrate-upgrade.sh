#!/usr/bin/env bash
# Live proof that an EXISTING child survives the move of the substrate pins: loft/vcluster 0.36.0 -> 0.37.9 (one minor, the path vcluster
# supports), Kubernetes v1.36.0 -> v1.36.8, etcd 3.6.8-0 -> 3.6.18-0, CoreDNS 1.14.2 -> 1.15.0. Run by
# .github/workflows/child-substrate-upgrade-kind.yaml on a throw-away kind cluster created and deleted inside this script.
#
# What is real: both vcluster releases (loft chart from charts.loft.sh), the k8s distro with an etcd backing store (a StatefulSet
# `<name>-etcd` and a Deployment control plane, as a child with datastore etcd runs), the values the platform ships (the `vcluster` tree of
# child-platform-profile, rendered by helm), a helm upgrade of the release (what a CompositionDefinition bump makes the Composition
# Dynamic Controller do), the child's CoreDNS and a pod resolving through it. What is a stand-in: the VolumeSnapshot API is a bare CRD
# and a loop in this script marks each snapshot ready (kind has no CSI snapshot driver); the real snapshot script
# (chart/files/etcd-snapshot.sh) runs unchanged against the real `<name>-etcd` StatefulSet, with the chart's Role rules.
#
# OLD = the profile with its three image pins removed (what 0.2.153 shipped: vcluster's own defaults at 0.36.0).
# NEW = the profile as it is in this checkout, at the chart version in VC_NEW.
# Proof, after the upgrade: the child API answers and reports the new Kubernetes; a namespace (same UID) and a ConfigMap written before
# the upgrade are unchanged; the etcd and CoreDNS images are the pinned ones and healthy; a pod resolves a service name; the snapshot job
# succeeds and prints its success line.
set -euo pipefail
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
vc_old="${VC_OLD:-0.36.0}"
vc_new="${VC_NEW:-0.37.9}"
cluster="vsub-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"
busybox="mirror.gcr.io/library/busybox:1.38.0@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5"
tools="mirror.gcr.io/alpine/k8s:1.37.4@sha256:cab28545efcaa712d0493994d01040683f625ee4db65aa43c37d8e666a65a887"
ns=tenant-up; name=vc
snap_pid=""
cleanup() {
  [ -z "$snap_pid" ] || kill "$snap_pid" >/dev/null 2>&1 || true
  kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"
}
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
# kubectl against the CHILD, from a probe pod on the host (it survives the control-plane restarts), through the child's Service.
KC() { K -n "$ns" exec probe -- env HOME=/tmp kubectl --kubeconfig /kc/config --server "https://$name.$ns:443" "$@"; }
pass() { echo "PASS: $1"; }
die() { echo "FAIL: $1"; dump; exit 1; }
dump() {
  echo "--- host pods ---"; K -n "$ns" get pods -o wide 2>&1 | head -40 || true
  echo "--- control plane log (tail) ---"; K -n "$ns" logs "deploy/$name" --tail=400 2>&1 | grep -E "ERROR|WARN" | tail -15 || true
  echo "--- etcd log (tail) ---"; K -n "$ns" logs "$name-etcd-0" --tail=200 2>&1 | grep -E "\"level\":\"(warn|error)" | tail -10 || true
}
poll() { local t=$1; shift; local i; for i in $(seq 1 "$t"); do "$@" && return 0; sleep 3; done; return 1; }

echo "STEP 0: the two value sets (OLD = the profile's vcluster tree without its image pins, NEW = as shipped)"
cp -R child-platform-profile "$work/profile"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' "$work/profile/Chart.yaml"; rm -f "$work/profile/Chart.yaml.bak"
helm template child-platform-profile "$work/profile" -s templates/profile.yaml > "$work/profile-cr.yaml"
python3 -I - "$work" <<'PY'
import sys, copy, yaml
w = sys.argv[1]
doc = next(d for d in yaml.safe_load_all(open(f"{w}/profile-cr.yaml")) if d)
new = doc["spec"]["vcluster"]
# A kind runner is small: the platform's requests and limits are for a real node. The etcd store is on, as for a child with datastore etcd.
new["controlPlane"]["statefulSet"]["resources"] = {"requests": {"cpu": "100m", "memory": "256Mi"}, "limits": {"cpu": "2", "memory": "2Gi"}}
etcd = new["controlPlane"]["backingStore"]["etcd"]["deploy"]
etcd["enabled"] = True
etcd["statefulSet"]["resources"] = {"requests": {"cpu": "50m", "memory": "128Mi"}, "limits": {"cpu": "1", "memory": "1Gi"}}
# Only the three image pins distinguish the two (the pins ARE the change under test); fail loudly when they are not there.
pins = {"k8s": new["controlPlane"]["distro"]["k8s"]["image"]["tag"], "coredns": new["controlPlane"]["coredns"]["deployment"]["image"],
        "etcd": etcd["statefulSet"]["image"]["tag"]}
assert all("@sha256:" in v for v in pins.values()), pins
old = copy.deepcopy(new)
del old["controlPlane"]["distro"]
del old["controlPlane"]["coredns"]
del old["controlPlane"]["backingStore"]["etcd"]["deploy"]["statefulSet"]["image"]
yaml.safe_dump(new, open(f"{w}/new.yaml", "w")); yaml.safe_dump(old, open(f"{w}/old.yaml", "w"))
yaml.safe_dump(pins, open(f"{w}/pins.yaml", "w"))
PY
k8s_tag="$(python3 -I -c 'import sys,yaml;print(yaml.safe_load(open(sys.argv[1]))["k8s"])' "$work/pins.yaml")"
coredns_img="$(python3 -I -c 'import sys,yaml;print(yaml.safe_load(open(sys.argv[1]))["coredns"])' "$work/pins.yaml")"
etcd_tag="$(python3 -I -c 'import sys,yaml;print(yaml.safe_load(open(sys.argv[1]))["etcd"])' "$work/pins.yaml")"
want_k8s="${k8s_tag%%@*}"; want_etcd="${etcd_tag%%@*}"; want_etcd="${want_etcd%-0}"
echo "pins: kubernetes $k8s_tag; coredns $coredns_img; etcd $etcd_tag"

kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
K create namespace "$ns" >/dev/null

echo "STEP 1: a child at the released pins (vcluster $vc_old, vcluster's default images)"
H install "$name" vcluster --repo https://charts.loft.sh --version "$vc_old" -n "$ns" -f "$work/old.yaml" --wait --timeout 8m >/dev/null || die "vcluster $vc_old did not install"
K -n "$ns" rollout status "deploy/$name" --timeout=300s >/dev/null || die "control plane not ready"
K -n "$ns" rollout status "sts/$name-etcd" --timeout=300s >/dev/null || die "etcd not ready"
K -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: probe}
spec:
  containers:
    - name: tools
      image: $tools
      command: [sleep, "7200"]
      volumeMounts: [{name: kc, mountPath: /kc, readOnly: true}]
  volumes:
    - name: kc
      secret: {secretName: "vc-$name", items: [{key: config, path: config}]}
YAML
K -n "$ns" wait --for=condition=Ready pod/probe --timeout=180s >/dev/null || die "probe pod not ready"
api_up() { KC get --raw /version >/dev/null 2>&1; }
poll 100 api_up || die "the child API does not answer at $vc_old"
v_old="$(KC get --raw /version | jq -r .gitVersion)"
img_old_etcd="$(K -n "$ns" get pod "$name-etcd-0" -o jsonpath='{.spec.containers[0].image}')"
dns_deploy() { KC -n kube-system get deploy coredns >/dev/null 2>&1; }
poll 100 dns_deploy || die "the child has no coredns Deployment at $vc_old"
KC -n kube-system rollout status deploy/coredns --timeout=300s >/dev/null || die "child coredns not ready at $vc_old"
img_old_dns="$(KC -n kube-system get deploy coredns -o jsonpath='{.spec.template.spec.containers[0].image}')"
echo "released child: kubernetes $v_old, etcd $img_old_etcd, coredns $img_old_dns"
[ "$img_old_dns" != "$coredns_img" ] && [ "$v_old" != "$want_k8s" ] || die "the OLD child already runs the new pins: the upgrade would prove nothing"
pass "STEP 1: a child at the released pins is up (kubernetes $v_old, coredns $img_old_dns)"

echo "STEP 2: the marker, written into the child before the upgrade"
marker="m-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
KC create namespace upgrade-marker >/dev/null
KC -n upgrade-marker create configmap marker --from-literal=value="$marker" >/dev/null
ns_uid="$(KC get namespace upgrade-marker -o jsonpath='{.metadata.uid}')"
[ -n "$ns_uid" ] || die "no UID for the marker namespace"
pass "STEP 2: namespace upgrade-marker (uid $ns_uid) and ConfigMap marker=$marker written in the child"

echo "STEP 3: the snapshot job's environment (a bare VolumeSnapshot API and a loop that marks each snapshot ready: kind has no snapshot driver)"
K apply -f - >/dev/null <<'YAML'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: volumesnapshots.snapshot.storage.k8s.io
  annotations: {api-approved.kubernetes.io: "https://github.com/kubernetes-csi/external-snapshotter/pull/419"}
spec:
  group: snapshot.storage.k8s.io
  scope: Namespaced
  names: {kind: VolumeSnapshot, listKind: VolumeSnapshotList, plural: volumesnapshots, singular: volumesnapshot}
  versions:
    - name: v1
      served: true
      storage: true
      subresources: {status: {}}
      schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}
YAML
K wait --for=condition=Established crd/volumesnapshots.snapshot.storage.k8s.io --timeout=60s >/dev/null
( while true; do
    for s in $(K -n "$ns" get volumesnapshots -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null); do
      K -n "$ns" patch volumesnapshot "$s" --subresource=status --type=merge -p '{"status":{"readyToUse":true}}' >/dev/null 2>&1 || true
    done; sleep 2
  done ) &
snap_pid=$!
# The chart's Role (templates/etcd-snapshots.yaml), names as the chart derives them.
K -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: snap}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: snap}
rules:
  - apiGroups: ["apps"]
    resources: ["statefulsets"]
    resourceNames: ["$name-etcd"]
    verbs: ["get"]
  - apiGroups: ["snapshot.storage.k8s.io"]
    resources: ["volumesnapshots"]
    verbs: ["get", "list", "watch", "create", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: snap}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: snap}
subjects: [{kind: ServiceAccount, name: snap, namespace: $ns}]
YAML
K -n "$ns" create configmap snap-script --from-file=snap.sh=chart/files/etcd-snapshot.sh >/dev/null
run_snapshot() { # run_snapshot <pod name>: the chart's script, unchanged, taking a new snapshot (MAX_AGE_HOURS=0); prints its log
  K -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1}
spec:
  serviceAccountName: snap
  restartPolicy: Never
  containers:
    - name: snapshot
      image: $tools
      command: ["/bin/bash", "/s/snap.sh"]
      env:
        - {name: NAMESPACE, value: "$ns"}
        - {name: CLUSTER, value: "$name"}
        - {name: STATEFULSET, value: "$name-etcd"}
        - {name: CLASS, value: stand-in}
        - {name: KEEP, value: "3"}
        - {name: MAX_AGE_HOURS, value: "0"}
        - {name: HOME, value: /tmp}
      volumeMounts: [{name: s, mountPath: /s}, {name: tmp, mountPath: /tmp}]
  volumes:
    - name: s
      configMap: {name: snap-script}
    - name: tmp
      emptyDir: {}
YAML
  local i p=""
  for i in $(seq 1 100); do p="$(K -n "$ns" get pod "$1" -o jsonpath='{.status.phase}')"; case "$p" in Succeeded|Failed) break;; esac; sleep 3; done
  K -n "$ns" logs "$1" > "$work/$1.log" 2>&1 || true
  sed "s/^/  $1: /" "$work/$1.log"
  [ "$p" = Succeeded ] && grep -q "^etcd-snapshot-good namespace=$ns cluster=$name$" "$work/$1.log"
}
K -n "$ns" get pvc "data-$name-etcd-0" -o jsonpath='{.status.phase}' | grep -qx Bound || die "the etcd disk data-$name-etcd-0 is not Bound"
run_snapshot snap-before || die "the snapshot job did not succeed at the released pins"
pass "STEP 3: at the released pins the snapshot job succeeds and prints its success line"

echo "STEP 4: upgrade the release to vcluster $vc_new with the new pins"
H upgrade "$name" vcluster --repo https://charts.loft.sh --version "$vc_new" -n "$ns" -f "$work/new.yaml" --wait --timeout 10m >/dev/null || die "helm upgrade to $vc_new failed"
K -n "$ns" rollout status "sts/$name-etcd" --timeout=600s >/dev/null || die "etcd did not roll out"
K -n "$ns" rollout status "deploy/$name" --timeout=600s >/dev/null || die "control plane did not roll out"
poll 200 api_up || die "the child API does not answer after the upgrade"
pass "STEP 4: vcluster $vc_new rolled out and the child API answers"

echo "STEP 5: proof"
v_new="$(KC get --raw /version | jq -r .gitVersion)"
[ "$v_new" = "$want_k8s" ] || die "the child reports Kubernetes $v_new, wanted $want_k8s"
pass "the child's API server is $v_new (was $v_old)"
[ "$(KC get namespace upgrade-marker -o jsonpath='{.metadata.uid}')" = "$ns_uid" ] || die "the marker namespace has another UID: it was recreated"
[ "$(KC -n upgrade-marker get configmap marker -o jsonpath='{.data.value}')" = "$marker" ] || die "the marker ConfigMap lost its value"
pass "the marker namespace (same uid) and ConfigMap survived: $marker"
# etcd: the pinned image, healthy, at the pinned version.
etcd_img="$(K -n "$ns" get pod "$name-etcd-0" -o jsonpath='{.spec.containers[0].image}')"
etcd_ip="$(K -n "$ns" get pod "$name-etcd-0" -o jsonpath='{.status.podIP}')"
echo "etcd image: $etcd_img (was $img_old_etcd)"
case "$etcd_img" in *"$etcd_tag") ;; *) die "etcd runs $etcd_img, wanted ...$etcd_tag";; esac
K -n "$ns" wait --for=condition=Ready "pod/$name-etcd-0" --timeout=120s >/dev/null || die "etcd pod not Ready"
etcd_ver="$(K -n "$ns" exec probe -- curl -fsS "http://$etcd_ip:2381/metrics" | sed -n 's/^etcd_server_version{server_version="\([^"]*\)"} 1$/\1/p' || true)"
[ "$etcd_ver" = "$want_etcd" ] || die "etcd reports $etcd_ver, wanted $want_etcd"
[ "$(K -n "$ns" exec probe -- curl -fsS "http://$etcd_ip:2381/readyz" || true)" = ok ] || die "etcd /readyz is not ok"
[ "$(K -n "$ns" exec probe -- curl -fsS "http://$etcd_ip:2381/health" | jq -r .health || true)" = true ] || die "etcd /health is not true"
pass "etcd $etcd_ver is healthy (was $img_old_etcd)"
# CoreDNS: the pinned image, rolled out, and a pod in the child resolves service names through it.
# vcluster applies the new CoreDNS image to the child's Deployment some seconds after the control plane is back, and `rollout status` of the
# old, finished rollout returns at once: wait (bounded) for the Deployment to name the pinned image, then for its rollout.
dns_is_pinned() { [ "$(KC -n kube-system get deploy coredns -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)" = "$coredns_img" ]; }
poll 100 dns_is_pinned || true
KC -n kube-system rollout status deploy/coredns --timeout=300s >/dev/null || die "child coredns did not roll out"
dns_img="$(KC -n kube-system get deploy coredns -o jsonpath='{.spec.template.spec.containers[0].image}')"
[ "$dns_img" = "$coredns_img" ] || die "child coredns runs $dns_img, wanted $coredns_img"
KC -n upgrade-marker delete pod dns --ignore-not-found >/dev/null
KC -n upgrade-marker run dns --image="$busybox" --restart=Never --command -- sh -c 'nslookup kubernetes.default.svc.cluster.local' >/dev/null
for _ in $(seq 1 60); do [ "$(KC -n upgrade-marker get pod dns -o jsonpath='{.status.phase}' 2>/dev/null)" = Succeeded ] && break; sleep 3; done
dns_log="$(KC -n upgrade-marker logs dns 2>&1 || true)"; echo "$dns_log" | sed 's/^/  dns: /'
grep -q "Name:.*kubernetes.default.svc.cluster.local" <<<"$dns_log" || die "the pod in the child did not resolve kubernetes.default through CoreDNS"
pass "the child's CoreDNS is $dns_img and a pod resolves kubernetes.default.svc.cluster.local"
# The hourly snapshot job, at the new pins, against the upgraded etcd StatefulSet.
run_snapshot snap-after || die "the snapshot job did not succeed after the upgrade"
n_snap="$(K -n "$ns" get volumesnapshots -l "krateo.io/etcd-snapshot=$name" -o name | wc -l)"
[ "$n_snap" -ge 2 ] || die "expected the snapshot taken before and the one taken after, found $n_snap"
pass "the snapshot job succeeds after the upgrade and prints its success line ($n_snap snapshots kept)"
echo "ALL CHECKS PASSED: vcluster $vc_old -> $vc_new, $v_old -> $v_new, $img_old_etcd -> $etcd_img, $img_old_dns -> $dns_img"
