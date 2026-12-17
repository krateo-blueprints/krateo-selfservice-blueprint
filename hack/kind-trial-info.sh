#!/usr/bin/env bash
# Live proof that a change of a tenant's trial length or plan does not restart the child's control plane: REAL vcluster 0.36.0 on a throw-away kind
# cluster (created and deleted inside this script). Run by .github/workflows/trial-info-kind.yaml.
#
# What is real: both charts' renders (helm template --dry-run=server against chart/ci, so every lookup answers: the tenant namespace, the admin's
# tenant-trial-durations and tenant-plans), the loft vcluster chart and image, vcluster's init-manifest deploy and its host-to-virtual sync, kube-apiserver,
# kubelet, and a real `helm install` / `helm uninstall` of THIS chart for the teardown step. What is a stand-in: the nested Krateo installer
# (experimental.deploy.vcluster.helm is dropped to fit a CI node), and the host side of the composition controller, whose `helm upgrade` of the
# release is replayed here as `kubectl apply` of the host objects of the render plus `helm upgrade` of the vcluster chart with the Vcluster spec of the render.
#
# Two tenants, one cluster: "up" is installed from the PREVIOUS chart (OLD_REF, a fixed commit, below), upgraded once to THIS chart (the
# one expected roll: the spec changes once), and then has its trial length and its plan changed. "ctl" stays on the previous chart through the same
# changes and is the negative control: it MUST restart. Output lines: STEP/PASS, GAP (measured seconds), STATE (the numbers compared).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.36.4@sha256:099e049362a1526b2db71494e1947aae99bd16290d7c895f2b7ea312e3cbfaed}"
# The PREVIOUS chart is a FIXED commit, never the base of the pull request: once the trial facts moved out of the vcluster config (#166), main IS
# the new chart, so a base-relative "previous chart" can no longer write the init-manifest tenant-trial ConfigMap and STEP 1's control could never hold.
# b1db46bf is the parent of the commit that moved them (e20fff56), the last chart that still wrote tenant-trial into the init manifests. Pinned by
# full SHA so this stays a permanent proof of the upgrade path from the old chart. OLD_REF overrides it for a local experiment only; CI does not set it.
old_ref="${OLD_REF:-b1db46bfce8e743adf746a4d0b491401dac6e818}"
cluster="trialinfo-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
cns=krateo-system
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; git -C "$root" worktree remove --force "$work/old" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
die() { echo "FAIL: $1"; for t in up ctl; do K -n "tenant-$t" get pods -o wide 2>&1 | head -8; K -n "tenant-$t" logs "$t-0" --tail=25 2>&1 | tail -25; done; exit 1; }
pass() { echo "PASS: $1"; }
now() { date +%s.%N; }
since() { python3 -c "print('%.1f' % ($(now) - $1))"; }
# the child of tenant $1, through that tenant's probe pod
C() { local n=$1; shift; K -n "tenant-$n" exec probe -- kubectl --kubeconfig /kc/config --server "https://$n.tenant-$n:443" "$@"; }
info() { C "$1" -n "$cns" get cm tenant-trial-info -o jsonpath='{.data.expiresAt}|{.data.plan}' 2>/dev/null || true; }
oldcm() { C "$1" -n "$cns" get cm tenant-trial -o jsonpath='{.data.expiresAt}|{.data.plan}' 2>/dev/null || true; }
# state of the control plane: StatefulSet generation, pod UID, restart count, the config hash on the pod template, helm revision
snap() {
  local n=$1 ns="tenant-$1"
  echo "gen=$(K -n "$ns" get sts "$n" -o jsonpath='{.metadata.generation}') uid=$(K -n "$ns" get pod "$n-0" -o jsonpath='{.metadata.uid}') restarts=$(K -n "$ns" get pod "$n-0" -o jsonpath='{.status.containerStatuses[*].restartCount}' | tr ' ' '+') hash=$(K -n "$ns" get sts "$n" -o jsonpath='{.spec.template.metadata.annotations}' | sha256sum | cut -c1-12) rev=$(H -n "$ns" history "$n" -o json | python3 -I -c 'import sys,json; print(json.load(sys.stdin)[-1]["revision"])')"
}
field() { tr ' ' '\n' <<<"$1" | sed -n "s/^$2=//p"; }
waitfor() { # waitfor <seconds> <command...>: polls once a second; prints nothing, returns 0 when the command succeeds
  local t=$1; shift; local i; for i in $(seq 1 "$t"); do "$@" && return 0; sleep 1; done; return 1
}
is() { [ "$($1 "$2")" = "$3" ]; }
childns() { C "$1" get ns "$cns" >/dev/null 2>&1; }
childans() { C "$1" get ns >/dev/null 2>&1; }
hasold() { [ -n "$(oldcm "$1" | cut -d'|' -f1)" ]; }
noold() { [ -z "$(C "$1" -n "$cns" get cm tenant-trial -o name 2>/dev/null || true)" ]; }

render() { # render <chart dir> <tenant> <out> [--is-upgrade]
  local chart=$1 n=$2 out=$3; shift 3
  K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null   # the render gate's stand-in default StorageClass and the platform objects
  H template "$n" "$chart" --dry-run=server -n "tenant-$n" -f "$chart/ci/render-values.yaml" --set instanceName="$n" --set datastore=sqlite -s templates/vcluster.yaml "$@" > "$out"
  K delete storageclass zzz-ci-default --ignore-not-found >/dev/null   # kind's own `standard` provisions the volumes
}
extract() { # extract <render> <values out> <host objects out>: the Vcluster spec as vcluster chart values (init manifests KEPT, installer helm[] dropped), and the host objects the release owns
python3 -I - "$1" "$2" "$3" <<'PY'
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
yaml.safe_dump(spec, open(sys.argv[2], "w"), sort_keys=True)
host = [d for d in docs if (d.get("kind") == "Secret" and d["metadata"]["name"].endswith("-llm-client"))
        or (d.get("kind") == "ConfigMap" and d["metadata"]["name"].endswith("-trial-info"))]
yaml.safe_dump_all(host, open(sys.argv[3], "w"))
PY
}

[ -f "$root/chart/ci/render-values.yaml" ] || die "chart/ci missing"
git -C "$root" cat-file -e "${old_ref}^{commit}" 2>/dev/null || die "the pinned previous chart $old_ref is not in this clone (the checkout needs fetch-depth: 0, or run: git fetch origin $old_ref); this test proves the upgrade from that chart and cannot run without it"
git -C "$root" worktree add --detach "$work/old" "$old_ref" >/dev/null 2>&1 || die "cannot check out $old_ref"
echo "previous chart: $(git -C "$root" rev-parse --short "$old_ref")  this chart: $(git -C "$root" rev-parse --short HEAD)"
cp -R "$work/old/chart" "$work/oldchart"; cp -R "$root/chart" "$work/newchart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/oldchart/Chart.yaml" "$work/newchart/Chart.yaml"

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
for f in "$root"/chart/ci/crds/*.yaml; do K apply -f "$f" >/dev/null; done
K wait --for=condition=Established crd --all --timeout=120s >/dev/null
for t in up ctl td; do K create namespace "tenant-$t" >/dev/null; done
K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null
# the admin's per-tenant trial length (the object whose edit rolled the control plane)
K -n "$cns" create configmap tenant-trial-durations --from-literal=tenant-up=48 --from-literal=tenant-ctl=48 --from-literal=tenant-td=48 >/dev/null

echo "STEP 1: render the PREVIOUS chart and THIS chart for the same tenant, trial 48h"
for t in up ctl; do
  render "$work/oldchart" "$t" "$work/old-$t-0.yaml"; extract "$work/old-$t-0.yaml" "$work/old-$t-0.values" "$work/old-$t-0.host"
done
render "$work/newchart" up "$work/new-up-0.yaml"; extract "$work/new-up-0.yaml" "$work/new-up-0.values" "$work/new-up-0.host"
manifests() { python3 -I -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1]))["experimental"]["deploy"]["vcluster"]["manifests"])' "$1"; }
manifests "$work/old-up-0.values" | grep -q '^  name: tenant-trial$' || { manifests "$work/old-up-0.values" | grep -n -i 'trial\|expires' | head; K -n krateo-system get cm 2>&1 | head; K get ns tenant-up -o jsonpath='{.metadata.creationTimestamp}' ; die "control: the previous chart's manifests do not carry the tenant-trial ConfigMap (the checks below would prove nothing)"; }
if manifests "$work/new-up-0.values" | grep -q 'tenant-trial$\|expiresAt'; then die "this chart's init manifests still carry a trial ConfigMap or an expiresAt"; fi
grep -q 'up-trial-info' "$work/new-up-0.values" || die "this chart's spec has no mapping for the host ConfigMap up-trial-info"
grep -q 'name: up-trial-info' "$work/new-up-0.host" || { head -50 "$work/new-up-0.host"; die "this chart's render has no host ConfigMap up-trial-info"; }
pass "STEP 1: the previous chart writes the trial into the vcluster config (init manifest tenant-trial); this chart writes a host ConfigMap up-trial-info and a static mapping"

echo "STEP 2: install vcluster 0.36.0 for both tenants from the PREVIOUS chart's spec"
for t in up ctl; do
  K apply -f "$work/old-$t-0.host" >/dev/null
  H install "$t" vcluster --repo https://charts.loft.sh --version 0.36.0 -n "tenant-$t" -f "$work/old-$t-0.values" --wait --timeout 5m || die "vcluster $t did not install"
done
for t in up ctl; do
  K -n "tenant-$t" wait --for=condition=Ready "pod/$t-0" --timeout=300s >/dev/null || die "vcluster $t pod not ready"
  K -n "tenant-$t" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: probe}
spec:
  containers:
    - name: kubectl
      image: mirror.gcr.io/alpine/k8s:1.36.5@sha256:094adf64cdc4827377cdbe7ea5747472ce115f9fbc64a4e35970ec66777f9a00
      command: [sleep, "7200"]
      volumeMounts: [{name: kc, mountPath: /kc, readOnly: true}]
  volumes:
    - name: kc
      secret: {secretName: "vc-$t", items: [{key: config, path: config}]}
YAML
done
for t in up ctl; do
  K -n "tenant-$t" wait --for=condition=Ready pod/probe --timeout=180s >/dev/null || die "probe pod $t not ready"
  waitfor 180 childans "$t" || die "the child of $t did not answer"
  waitfor 120 childns "$t" || C "$t" create namespace "$cns" >/dev/null
  waitfor 180 hasold "$t" || die "the previous chart's tenant-trial did not appear in the child of $t"
done
E48="$(oldcm up | cut -d'|' -f1)"; [ -n "$E48" ] || die "no deadline in the child"
pass "STEP 2: both children run on the previous chart's spec and show tenant-trial expiresAt=$E48"
B_up="$(snap up)"; B_ctl="$(snap ctl)"
echo "STATE up   (previous chart, installed): $B_up"
echo "STATE ctl  (previous chart, installed): $B_ctl"

echo "STEP 3: the one-time upgrade of 'up' from the previous chart to this chart (the spec changes once, so the control plane rolls once)"
render "$work/newchart" up "$work/new-up-1.yaml" --is-upgrade; extract "$work/new-up-1.yaml" "$work/new-up-1.values" "$work/new-up-1.host"
cmp -s "$work/new-up-0.values" "$work/new-up-1.values" || die "this chart's spec differs between the first render and the upgrade render at the same trial length"
t0="$(now)"
K apply -f "$work/new-up-1.host" >/dev/null
H upgrade up vcluster --repo https://charts.loft.sh --version 0.36.0 -n tenant-up -f "$work/new-up-1.values" --wait --timeout 6m || die "vcluster up did not upgrade"
K -n tenant-up wait --for=condition=Ready pod/up-0 --timeout=300s >/dev/null || die "up-0 not ready after the upgrade"
waitfor 240 childns up || die "the child of up did not answer after the upgrade"
waitfor 240 is info up "$E48|trial" || die "the synced tenant-trial-info did not appear in the child of up with the same deadline: '$(info up)'"
echo "GAP the child shows tenant-trial-info $(since "$t0")s after the upgrade began (includes the control plane restart)"
waitfor 120 noold up || die "the old init-manifest tenant-trial is still in the child of up"
S1="$(snap up)"; echo "STATE up   (after the one-time upgrade): $S1"
[ "$(field "$B_up" hash)" != "$(field "$S1" hash)" ] || die "the one-time upgrade did not change the config hash: nothing to compare against"
pass "STEP 3: after the upgrade the child has tenant-trial-info=$(info up) and no tenant-trial; the control plane rolled once (hash $(field "$B_up" hash) -> $(field "$S1" hash))"

echo "STEP 4: the admin changes the trial length 48h -> 72h (tenant-trial-durations)"
K -n "$cns" patch configmap tenant-trial-durations --type merge -p '{"data":{"tenant-up":"72","tenant-ctl":"72"}}' >/dev/null
render "$work/newchart" up "$work/new-up-2.yaml" --is-upgrade; extract "$work/new-up-2.yaml" "$work/new-up-2.values" "$work/new-up-2.host"
cmp -s "$work/new-up-1.values" "$work/new-up-2.values" || { diff "$work/new-up-1.values" "$work/new-up-2.values" | head -20; die "this chart's Vcluster spec changed with the trial length"; }
E72="$(python3 -I -c "import yaml;print([d for d in yaml.safe_load_all(open('$work/new-up-2.host')) if d and d['kind']=='ConfigMap'][0]['data']['expiresAt'])")"
[ "$E72" != "$E48" ] || die "the 72h render did not move the deadline ($E72)"
pass "STEP 4a: this chart's Vcluster spec is byte-identical for 48h and 72h; the host ConfigMap moves $E48 -> $E72"
t0="$(now)"
K apply -f "$work/new-up-2.host" >/dev/null
H upgrade up vcluster --repo https://charts.loft.sh --version 0.36.0 -n tenant-up -f "$work/new-up-2.values" --wait --timeout 6m || die "vcluster up did not upgrade (no-op)"
waitfor 180 is info up "$E72|trial" || die "the child of up did not get the new deadline: '$(info up)'"
echo "GAP the child shows the new deadline $(since "$t0")s after the host ConfigMap changed (and a no-op helm upgrade of the vcluster release ran)"
S2="$(snap up)"; echo "STATE up   (after 72h): $S2"
[ "$(field "$S1" gen)" = "$(field "$S2" gen)" ] || die "the StatefulSet generation changed"
[ "$(field "$S1" uid)" = "$(field "$S2" uid)" ] || die "the control plane pod was replaced"
[ "$(field "$S1" restarts)" = "$(field "$S2" restarts)" ] || die "the control plane restarted"
[ "$(field "$S1" hash)" = "$(field "$S2" hash)" ] || die "the pod template (vClusterConfigHash) changed"
[ "$(field "$S2" rev)" -gt "$(field "$S1" rev)" ] || die "the vcluster release got no new revision, so the no-op upgrade proves less than the live case"
pass "STEP 4b: new deadline in the child; StatefulSet generation, pod UID, restart count and config hash unchanged ($(field "$S2" gen), $(field "$S2" uid), restarts $(field "$S2" restarts)); the release did get a new revision ($(field "$S1" rev) -> $(field "$S2" rev))"

echo "STEP 5: negative control, the PREVIOUS chart for 'ctl' with the same change (48h -> 72h)"
render "$work/oldchart" ctl "$work/old-ctl-1.yaml" --is-upgrade; extract "$work/old-ctl-1.yaml" "$work/old-ctl-1.values" "$work/old-ctl-1.host"
cmp -s "$work/old-ctl-0.values" "$work/old-ctl-1.values" && die "control: the previous chart's spec did not change with the trial length, so the control proves nothing"
H upgrade ctl vcluster --repo https://charts.loft.sh --version 0.36.0 -n tenant-ctl -f "$work/old-ctl-1.values" --wait --timeout 6m || die "vcluster ctl did not upgrade"
K -n tenant-ctl wait --for=condition=Ready pod/ctl-0 --timeout=300s >/dev/null || die "ctl-0 not ready after the control upgrade"
Sc="$(snap ctl)"; echo "STATE ctl  (previous chart, after 72h): $Sc"
[ "$(field "$B_ctl" hash)" != "$(field "$Sc" hash)" ] || die "control: the previous chart did not change the config hash"
[ "$(field "$B_ctl" gen)" != "$(field "$Sc" gen)" ] || die "control: the StatefulSet generation did not change under the previous chart"
[ "$(field "$B_ctl" uid)" != "$(field "$Sc" uid)" ] || die "control: the control plane pod was not replaced under the previous chart"
pass "STEP 5: the previous chart DOES restart the control plane on the same change (generation $(field "$B_ctl" gen) -> $(field "$Sc" gen), pod UID replaced, hash $(field "$B_ctl" hash) -> $(field "$Sc" hash)); this is the defect"

echo "STEP 6: the admin moves the tenant from the trial to the standard plan (tenant-plans)"
K -n "$cns" create configmap tenant-plans --from-literal=tenant-up=standard >/dev/null
render "$work/newchart" up "$work/new-up-3.yaml" --is-upgrade; extract "$work/new-up-3.yaml" "$work/new-up-3.values" "$work/new-up-3.host"
cmp -s "$work/new-up-2.values" "$work/new-up-3.values" || { diff "$work/new-up-2.values" "$work/new-up-3.values" | head -20; die "this chart's Vcluster spec changed with the plan"; }
grep -q 'name: up-trial-info' "$work/new-up-3.host" && die "the standard plan still renders the trial ConfigMap"
pass "STEP 6a: this chart's Vcluster spec is byte-identical for the trial and the standard plan; the standard plan renders no trial ConfigMap"
t0="$(now)"
K -n tenant-up delete configmap up-trial-info >/dev/null   # what helm does for an object that left the release
H upgrade up vcluster --repo https://charts.loft.sh --version 0.36.0 -n tenant-up -f "$work/new-up-3.values" --wait --timeout 6m || die "vcluster up did not upgrade (no-op, plan)"
waitfor 180 is info up "" || die "the child of up still shows a trial after the host ConfigMap was removed: '$(info up)'"
echo "GAP the child lost tenant-trial-info $(since "$t0")s after the host ConfigMap was removed"
S3="$(snap up)"; echo "STATE up   (after the plan change): $S3"
for f in gen uid restarts hash; do [ "$(field "$S2" $f)" = "$(field "$S3" $f)" ] || die "the plan change moved $f"; done
pass "STEP 6b: the child's trial object is gone; generation, UID, restarts and config hash unchanged"

echo "STEP 7: teardown: a real helm install of THIS chart, then uninstall, removes the host ConfigMap"
H install td "$work/newchart" -n tenant-td -f "$work/newchart/ci/render-values.yaml" --set instanceName=td --set datastore=sqlite --wait=false >"$work/td-install.log" 2>&1 || { cat "$work/td-install.log"; die "helm install of the chart failed"; }
K -n tenant-td get configmap td-trial-info -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' | grep -q Helm || die "the host ConfigMap td-trial-info is not owned by the helm release"
K -n tenant-td get configmap td-trial-info >/dev/null || die "no host ConfigMap after the install"
H uninstall td -n tenant-td >/dev/null || die "helm uninstall failed"
K -n tenant-td get configmap td-trial-info >/dev/null 2>&1 && die "the host ConfigMap survived helm uninstall"
pass "STEP 7: the host ConfigMap is part of the release and is removed with it; the child's copy lives only in the vcluster's own store (gone with the vcluster) and follows the host object (step 6)"
echo "DONE"
