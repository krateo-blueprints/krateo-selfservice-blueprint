#!/usr/bin/env bash
# Proof, before a release, that the child control-plane image we ship is the one that runs: a live child installed with the RELEASED
# profile (the vcluster-pro default) is switched to THIS checkout's child-platform-profile, which names ghcr.io/loft-sh/vcluster-oss pinned by
# version and digest. Run by .github/workflows/vcluster-oss-switch-kind.yaml on a throw-away kind cluster created and deleted inside this script.
#
#   usage: kind-vcluster-oss-switch.sh
#
# What is real: core-provider (crds, chart-inspector, the per-version Composition Dynamic Controllers), the loft vcluster chart 0.37.9, External
# Secrets (the released selfservice-krateo generates the child admin password with it), selfservice-krateo and the profile CRD / profile at the
# released version for the start, then the profile chart and its CRD chart of this checkout (stamped with a version, installed from the directory).
#
# What is off, and why (a kind runner is small and none of these touches the path under test): agents, the service desk, parent SSO, the tenant
# edge, OpenStack, log shipping and etcd snapshots (no platform ConfigMap, so the chart renders standalone with its defaults); the control plane's
# and etcd's CPU and memory requests are lowered (same overrides before and after); the pods a child syncs into the tenant namespace for its own
# workloads are refused by an admission policy so they cannot starve the control plane's rolling surge.
#
# Checks: the child starts on the pro image; the switch is ONE in-place helm upgrade (same release, Vcluster, StatefulSet, volume, etcd pod), the
# control plane restarts once; the data and a Service written in the child before are still there; a host Secret mapped into the child is synced
# (and a deleted child copy comes back); the running pod uses exactly the repository, version and digest the live profile names; a NEW child comes
# up on that image. Planted controls: the image check must refuse a wrong digest and the pro image.
#
# Needs kind, kubectl, helm, docker, jq on PATH. Env: KIND_NODE_IMAGE, SS_VERSION (released selfservice-krateo and profile for the start).
set -uo pipefail
scenario=oss
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
CORE_PROVIDER_VERSION="${CORE_PROVIDER_VERSION:-2.13.181}"
VC_OLD=0.37.9
SS_OLD="${SS_VERSION:-0.2.166}"; SS_NEW="$SS_OLD"
vv() { echo "v${1//./-}"; }
ocirepo=oci://ghcr.io/krateo-platformops/charts
bpcharts=oci://ghcr.io/krateo-blueprints/charts
cluster="vhand-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"
cns=krateo-system; ns=tenant-rehearse; name=rehearse
tools="mirror.gcr.io/alpine/k8s:1.37.4@sha256:cab28545efcaa712d0493994d01040683f625ee4db65aa43c37d8e666a65a887"
watch_pid=""

K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
# kubectl against the CHILD from a probe pod on the host (it survives control-plane restarts), through the child's Service.
KC() { K -n "$ns" exec probe -- env HOME=/tmp kubectl --kubeconfig /kc/config --server "https://$name.$ns:443" "$@"; }
log() { printf '\n== [%s] %s\n' "$(date -u +%H:%M:%SZ)" "$*"; }
die() { echo "FATAL: $*"; exit 1; }

diag() {
  echo; echo "######## diagnostics"
  K get pods -A -o wide 2>&1 | sed -n 1,90p
  K -n "$cns" get compositiondefinitions.core.krateo.io -o json 2>&1 | jq -c '.items[] | {name: .metadata.name, spec: .spec, ann: .metadata.annotations, versions: .status.managed.versionInfo, conds: [.status.conditions[]? | {type, status, reason}]}' 2>&1 | cut -c1-1500
  K get crd vclusters.composition.krateo.io -o jsonpath='{range .spec.versions[*]}{.name} served={.served} storage={.storage}{"\n"}{end}' 2>&1
  K -n "$ns" get vclusters.composition.krateo.io -o yaml 2>&1 | sed -n 1,120p
  K -n "$ns" get events --sort-by=.lastTimestamp 2>&1 | tail -25 | cut -c1-600
  for d in $(K -n "$cns" get deploy -o name 2>/dev/null | grep -E 'core-provider|vcluster|selfservice' || true); do echo "---- logs $d"; K -n "$cns" logs "$d" --tail=40 2>&1 | cut -c1-700 | tail -12; done
  K -n "$ns" get selfservicekrateoes.composition.krateo.io "$name" -o json 2>&1 | jq -c '{conds: [.status.conditions[]? | {type, status, reason, message: (.message // "" | .[0:300])}], ann: .metadata.annotations, labels: .metadata.labels}' 2>&1 | head -5
  echo "---- control plane log (errors)"; K -n "$ns" logs "deploy/$name" --tail=300 2>&1 | grep -E "ERROR|WARN" | tail -15
  echo "---- helm history"; H history "$name" -n "$ns" --max 20 2>&1
}
cleanup() {
  rc=$?
  [ "$rc" -eq 0 ] || diag
  [ -z "$watch_pid" ] || kill "$watch_pid" >/dev/null 2>&1 || true
  kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"
}
trap cleanup EXIT

# poll <description> <seconds> <command...>
poll() {
  local what="$1" limit="$2"; shift 2
  local end=$((SECONDS + limit)) out=""
  while :; do
    if out="$("$@" 2>&1)"; then echo "ok   $what"; return 0; fi
    [ "$SECONDS" -lt "$end" ] || { echo "TIMEOUT $what (${limit}s); last output:"; echo "$out" | tail -20; return 1; }
    sleep 3
  done
}
must() { "$@" || die "step failed: $*"; }

# ---- assertions: each prints PASS/FAIL with its evidence and is recorded; the verdict is computed at the end -----------------------
declare -A R; ids=()
assert() {
  local id="$1" desc="$2" out; shift 2
  if out="$("$@" 2>&1)"; then R[$id]=PASS; echo "PASS: [$id] $desc"; else R[$id]=FAIL; echo "FAIL: [$id] $desc"; fi
  [ -z "$out" ] || echo "$out" | sed 's/^/        /'
  ids+=("$id")
}

crd_versions() { K get crd vclusters.composition.krateo.io -o json | jq -r '[.spec.versions[] | select(.served) | .name] | sort | join(",")'; }
# The Vcluster is ONE stored object served at both versions (no conversion), so it is read unqualified; its identity is the uid and the
# krateo.io/composition-version label the version policy re-stamps on every write.
vc_json() { K -n "$ns" get vclusters.composition.krateo.io "$name" -o json; }
# label krateo.io/composition-version and the origin stamp of the (single) Vcluster object, whatever version it is read at
vc_label() { vc_json | jq -r '.metadata.labels["krateo.io/composition-version"] // ""'; }
vc_uid() { vc_json | jq -r .metadata.uid; }
vc_show() {
  vc_json | jq -c '{apiVersion, uid: .metadata.uid, labels: (.metadata.labels // {} | with_entries(select(.key | test("composition|release")))),
    stamps: (.metadata.annotations // {} | with_entries(select(.key | test("origin|composition-version|helm")))), helmChartVersion: .status.helmChartVersion}'
}
hist_json() { H history "$name" -n "$ns" --max 100 -o json; }
hist_show() { hist_json | jq -c 'sort_by(.revision) | map({revision, status, chart, updated})'; }
hist_last_chart() { hist_json | jq -r 'sort_by(.revision) | .[-1].chart'; }
hist_last_status() { hist_json | jq -r 'sort_by(.revision) | .[-1].status'; }
pvc_id() { K -n "$ns" get pvc "data-$name-etcd-0" -o jsonpath='{.metadata.uid} {.metadata.creationTimestamp}'; }
deploy_rev() { K -n "$ns" get "deploy/$name" -o jsonpath='{.metadata.annotations.deployment\.kubernetes\.io/revision}'; }
test_crd_old() { [ "$(crd_versions)" = "$(vv "$VC_OLD")" ]; }
parent_is_ready() { [ "$(parent_cond Ready | cut -d/ -f1)" = True ]; }
api_up() { KC get --raw /version 2>&1 | head -c 300; [ "${PIPESTATUS[0]}" = 0 ]; }
make_probe() {
  K -n "$ns" delete pod probe --ignore-not-found --wait=true >/dev/null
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
  K -n "$ns" wait --for=condition=Ready pod/probe --timeout=240s >/dev/null
}
# The control plane is a Deployment `<name>` and etcd a StatefulSet `<name>-etcd`; each wait prints what it saw if it times out.
workloads_ready() {
  K -n "$ns" get "deploy/$name" "sts/$name-etcd" -o json 2>&1 | jq -r '.items[]? | "\(.kind) \(.metadata.name) ready=\(.status.readyReplicas // 0)/\(.spec.replicas) updated=\(.status.updatedReplicas // 0)"' 2>&1
  K -n "$ns" get "deploy/$name" "sts/$name-etcd" -o json 2>/dev/null | jq -e '[.items[] | select((.status.readyReplicas // 0) >= .spec.replicas and (.status.updatedReplicas // 0) >= .spec.replicas)] | length == 2' >/dev/null
}
child_up() { # workloads first, then the probe pod (its kubeconfig Secret exists once the control plane has run), then the child API through it
  poll "the control plane (deploy/$name) and etcd (sts/$name-etcd) are ready" 900 workloads_ready || return 1
  make_probe || return 1
  poll "the child API answers" 400 api_up
}
parent_cond() { K -n "$ns" get "$parent_res" "$name" -o json | jq -r --arg t "$1" '.status.conditions[]? | select(.type == $t) | "\(.status)/\(.reason)"'; }
# every pod of the control plane and of etcd ever seen, as "<role> <uid>" (sampled every 2 s)
pod_watch() {
  while :; do
    K -n "$ns" get pods -o json 2>/dev/null | jq -r --arg n "$name" '.items[]
      | (if .metadata.name == ($n + "-etcd-0") then "etcd"
         elif ((.metadata.ownerReferences // []) | map(.kind) | index("ReplicaSet")) and (.metadata.name | test("^" + $n + "-[a-z0-9]+-[a-z0-9]{5}$")) then "cp" else empty end) as $r
      | "\($r) \(.metadata.uid)"' >> "$work/pods.log" 2>/dev/null
    sleep 2
  done
}
new_pods() { # new_pods <role>: distinct pods of the role first seen after the snapshot taken at the start of C
  sort -u "$work/pods.log" | grep "^$1 " | comm -13 <(grep "^$1 " "$work/pods.before") - | wc -l | tr -d ' '
}

log "kind cluster $cluster, scenario $scenario"
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 180s || die "kind"
K create namespace "$cns" >/dev/null; K create namespace "$ns" >/dev/null
K label namespace "$ns" rehearsal.krateo.io/no-synced-pods=true >/dev/null
# The child's own platform workloads are synced into this namespace as pods named `<name>-x-<namespace>-x-<child>`; on a small runner they
# would starve the control plane's rolling surge and etcd, and they play no part in the path under test, so their creation is refused. The
# child's API server, its etcd and the objects stored in it (the marker) are untouched.
K apply -f - >/dev/null <<YAML
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: {name: no-synced-child-workloads}
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules: [{apiGroups: [""], apiVersions: ["v1"], operations: ["CREATE"], resources: ["pods"]}]
  validations:
    - expression: "!object.metadata.name.contains('-x-')"
      message: "rehearsal: synced child workload pods are not run on this runner"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata: {name: no-synced-child-workloads}
spec:
  policyName: no-synced-child-workloads
  validationActions: [Deny]
  matchResources:
    namespaceSelector: {matchLabels: {rehearsal.krateo.io/no-synced-pods: "true"}}
YAML

log "core-provider $CORE_PROVIDER_VERSION"
must H install core-provider-crds "$ocirepo/core-provider-crds" --version "$CORE_PROVIDER_VERSION" -n "$cns" --wait
must H install core-provider "$ocirepo/core-provider" --version "$CORE_PROVIDER_VERSION" -n "$cns" --wait --timeout 10m \
  --set chartInspector.replicaCount=1 --set chartInspector.podDisruptionBudget.enabled=false \
  --set chartInspector.resources.requests.cpu=100m --set chartInspector.resources.requests.memory=128Mi \
  --set resources.requests.cpu=100m --set resources.requests.memory=256Mi \
  --set cdc.pool.default.resources.requests.cpu=50m --set cdc.pool.default.resources.requests.memory=256Mi \
  --set cdc.resyncInterval=30s

if [ "$scenario" = oss ]; then
  # selfservice-krateo 0.2.164 generates the child admin password with an External Secrets generator and ExternalSecret, so the real CRDs and
  # controller are installed (the same pinned chart the child-admin-password test uses).
  must H repo add external-secrets https://charts.external-secrets.io >/dev/null
  must H upgrade --install external-secrets external-secrets/external-secrets --version "${ESO_CHART_VERSION:-2.14.0}" -n external-secrets --create-namespace \
    --set installCRDs=true --wait --timeout 8m >/dev/null
fi
profile_install() { # profile_install <version> [extra helm args]: the CRD first, then the profile, with the same small-runner overrides for every version
  must H upgrade --install child-platform-profile-crd "$bpcharts/child-platform-profile-crd" --version "$1" -n "$cns" --wait
  must H upgrade --install child-platform-profile "$bpcharts/child-platform-profile" --version "$1" -n "$cns" --wait \
    --set vcluster.controlPlane.statefulSet.resources.requests.cpu=200m --set vcluster.controlPlane.statefulSet.resources.requests.memory=512Mi \
    --set vcluster.controlPlane.statefulSet.resources.limits.cpu=2 --set vcluster.controlPlane.statefulSet.resources.limits.memory=2Gi \
    --set vcluster.controlPlane.backingStore.etcd.deploy.statefulSet.resources.requests.cpu=50m \
    --set vcluster.controlPlane.backingStore.etcd.deploy.statefulSet.resources.requests.memory=128Mi "${@:2}"
}

profile_install_local() { # the CRD chart and the profile chart of THIS checkout, version-stamped in a copy, installed from the directories
  local d
  stamped="$work/stamped"; mkdir -p "$stamped"
  for d in child-platform-profile-crd child-platform-profile; do
    rm -rf "${stamped:?}/$d"; cp -R "$root/$d" "$stamped/$d"; sed -i.bak "s/CHART_VERSION/0.0.1-checkout/" "$stamped/$d/Chart.yaml" && rm "$stamped/$d/Chart.yaml.bak"
  done
  must H upgrade --install child-platform-profile-crd "$stamped/child-platform-profile-crd" -n "$cns" --wait
  must H upgrade --install child-platform-profile "$stamped/child-platform-profile" -n "$cns" --wait \
    --set vcluster.controlPlane.statefulSet.resources.requests.cpu=200m --set vcluster.controlPlane.statefulSet.resources.requests.memory=512Mi \
    --set vcluster.controlPlane.statefulSet.resources.limits.cpu=2 --set vcluster.controlPlane.statefulSet.resources.limits.memory=2Gi \
    --set vcluster.controlPlane.backingStore.etcd.deploy.statefulSet.resources.requests.cpu=50m \
    --set vcluster.controlPlane.backingStore.etcd.deploy.statefulSet.resources.requests.memory=128Mi
}

log "the released state: vcluster $VC_OLD, profile and selfservice-krateo $SS_OLD"
K apply -f - >/dev/null <<EOF
apiVersion: core.krateo.io/v1alpha1
kind: CompositionDefinition
metadata: {name: vcluster, namespace: $cns}
spec:
  chart: {url: https://charts.loft.sh, repo: vcluster, version: "$VC_OLD"}
EOF
poll "vcluster definition Ready" 600 K -n "$cns" wait --for=condition=Ready compositiondefinition/vcluster --timeout=10s || die "vcluster definition"
poll "CRD serves $(vv "$VC_OLD")" 120 test_crd_old || die "vcluster CRD"
profile_install "$SS_OLD"
K apply -f - >/dev/null <<EOF
apiVersion: core.krateo.io/v1alpha1
kind: CompositionDefinition
metadata: {name: selfservice-krateo, namespace: $cns}
spec:
  chart: {url: $bpcharts/selfservice-krateo, version: "$SS_OLD"}
EOF
poll "selfservice-krateo definition Ready" 900 K -n "$cns" wait --for=condition=Ready compositiondefinition/selfservice-krateo --timeout=10s || die "selfservice-krateo definition"
crd="$(K get crd -o json | jq -r '.items[] | select(.spec.group == "composition.krateo.io" and (.spec.names.kind | ascii_downcase) == "selfservicekrateo") | .metadata.name')"
[ -n "$crd" ] || die "no SelfserviceKrateo CRD"
parent_kind="$(K get crd "$crd" -o jsonpath='{.spec.names.kind}')"; parent_plural="$(K get crd "$crd" -o jsonpath='{.spec.names.plural}')"
parent_res="$parent_plural.$(vv "$SS_OLD").composition.krateo.io"
echo "parent kind $parent_kind ($crd), versions: $(K get crd "$crd" -o jsonpath='{.spec.versions[*].name}')"

log "the live child at the released versions"
# 0.2.146 still takes the legacy password in the spec; 0.2.164 refuses it on a new composition (the platform generates it)
childadmin_pw=", password: rehearsal-placeholder-not-a-secret"; [ "$scenario" != oss ] || childadmin_pw=""
K apply -f - >/dev/null <<EOF
apiVersion: composition.krateo.io/$(vv "$SS_OLD")
kind: $parent_kind
metadata: {name: $name, namespace: $ns}
spec:
  instanceName: $name
  datastore: etcd
  childAdmin: {username: $name$childadmin_pw}
EOF
poll "the Vcluster exists" 600 K -n "$ns" get vclusters.composition.krateo.io "$name" || die "no Vcluster rendered"
child_up || die "child at $VC_OLD not up"
poll "parent Ready" 600 parent_is_ready || die "parent not Ready"
echo "Vcluster: $(vc_show)"; echo "helm history: $(hist_show)"
[ "$(hist_last_chart)" = "vcluster-$VC_OLD" ] || die "the child's release is $(hist_last_chart), wanted vcluster-$VC_OLD"

log "before the roll: marker, disk identity, restart baseline"
marker="m-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
must KC create namespace upgrade-marker >/dev/null
must KC -n upgrade-marker create configmap marker --from-literal=value="$marker" >/dev/null
ns_uid="$(KC get namespace upgrade-marker -o jsonpath='{.metadata.uid}')"; [ -n "$ns_uid" ] || die "no marker uid"
pvc0="$(pvc_id)"; [ -n "${pvc0// /}" ] || die "no etcd PVC"
hist_first0="$(hist_json | jq -r 'sort_by(.revision) | .[0].updated')"
rev0="$(deploy_rev)"; vc_uid0="$(vc_uid)"; sts_uid0="$(K -n "$ns" get "sts/$name-etcd" -o jsonpath='{.metadata.uid}')"
v_old="$(KC get --raw /version | jq -r .gitVersion)"
dns_old="$(KC -n kube-system get deploy coredns -o jsonpath='{.spec.template.spec.containers[0].image}')"
echo "marker $marker in namespace uid $ns_uid; etcd PVC $pvc0; control-plane revision $rev0; Vcluster uid $vc_uid0; etcd StatefulSet uid $sts_uid0; child kubernetes $v_old, coredns $dns_old"
pod_watch & watch_pid=$!

vc_same_uid() { echo "Vcluster uid before $vc_uid0; now $(vc_uid)"; [ "$(vc_uid)" = "$vc_uid0" ]; }
parent_ready_oss() { echo "Ready $(parent_cond Ready); Synced $(parent_cond Synced)"; [ "$(parent_cond Ready | cut -d/ -f1)" = True ] && [ "$(parent_cond Synced | cut -d/ -f1)" = True ]; }
if [ "$scenario" = oss ]; then
  # ---- the control-plane image moves from vcluster-pro to vcluster-oss -------------------------------------------------------------------
  cp_image() { K -n "$ns" get "deploy/$name" -o jsonpath='{.spec.template.spec.containers[0].image}'; }
  cp_running_image() { K -n "$ns" get pods -o json | jq -r --arg n "$name" '[.items[] | select(.metadata.name | test("^" + $n + "-[a-z0-9]+-[a-z0-9]{5}$")) | .status.containerStatuses[0] | "\(.image) restarts=\(.restartCount) ready=\(.ready)"] | join("; ")'; }
  etcd_pod_uid() { K -n "$ns" get pod "$name-etcd-0" -o jsonpath='{.metadata.uid}'; }
  licence_lines() { K -n "$ns" logs "deploy/$name" --tail=2000 2>&1 | grep -iE 'licen|pro feature|platform' | cut -c1-300 | head -12; }
  mapping_json() { vc_json | jq -c '.spec.sync.fromHost.secrets.mappings.byName // {}'; }
  fh_check() { # fh_check <label>: the host Secret named by the first fromHost mapping is in the child with the same data, and a deleted child copy comes back
    local m hn cn cns_ hd cd end
    m="$(mapping_json)"; echo "[$1] fromHost secret mappings: $m"
    hn="$(jq -r 'keys[0] // empty' <<<"$m")"; [ -n "$hn" ] || { echo "no fromHost secret mapping in the Vcluster spec"; return 1; }
    cn="$(jq -r '.[]' <<<"$m" | head -1)"; hn="${hn#/}"; cns_="${cn%%/*}"; cn="${cn#*/}"
    hd="$(K -n "$ns" get secret "$hn" -o jsonpath='{.data}' 2>&1 | sha256sum | cut -c1-12)"
    cd="$(KC -n "$cns_" get secret "$cn" -o jsonpath='{.data}' 2>&1 | sha256sum | cut -c1-12)"
    echo "[$1] host $ns/$hn data hash $hd; child $cns_/$cn data hash $cd"; [ "$hd" = "$cd" ] || { echo "the child's copy differs from the host Secret"; return 1; }
    KC -n "$cns_" delete secret "$cn" >/dev/null 2>&1 || { echo "cannot delete the child's copy"; return 1; }
    end=$((SECONDS + 150))
    while [ "$SECONDS" -lt "$end" ]; do
      cd="$(KC -n "$cns_" get secret "$cn" -o jsonpath='{.data}' 2>/dev/null | sha256sum | cut -c1-12)"
      if [ "$cd" = "$hd" ]; then echo "[$1] the deleted child copy was synced back from the host"; return 0; fi
      sleep 3
    done
    echo "[$1] the child's copy did not come back from the host within 150 s"; return 1
  }
  no_licence_error() { local l; l="$(licence_lines)"; echo "licence-related control-plane log lines:"; echo "${l:-(none)}"; ! grep -qiE 'pro feature|crash|fatal' <<<"$l"; }

  # image_matches <spec image> <running imageID> <profile image>: repository, version and digest all equal what the profile names
  image_matches() { [ "$1" = "$3" ] && case "$2" in *"@${3#*@}") true;; *) false;; esac; }
  pod_field() { K -n "$ns" get pods -o json | jq -r --arg n "$name" --arg f "$1" '[.items[] | select(.metadata.name | test("^" + $n + "-[a-z0-9]+-[a-z0-9]{5}$")) | if $f == "image" then .spec.containers[0].image else .status.containerStatuses[0].imageID end] | .[0] // ""'; }
  log "oss 1. before: the child runs the pro image"
  img0="$(cp_image)"; echo "control-plane image before: $img0; running: $(cp_running_image)"
  etcd_uid0="$(etcd_pod_uid)"
  has_pro() { case "$img0" in *vcluster-pro*) true;; *) echo "the published profile does not run vcluster-pro: $img0"; false;; esac; }
  assert OSS_START_IS_PRO "the child starts on the pro image (the published default)" has_pro
  assert OSS_FROMHOST_BEFORE "host-to-child Secret sync works on the pro image" fh_check pro
  must KC -n upgrade-marker create service clusterip keep-svc --tcp=8080:8080 >/dev/null
  svc_uid0="$(KC -n upgrade-marker get svc keep-svc -o jsonpath='{.metadata.uid}')"; svc_ip0="$(KC -n upgrade-marker get svc keep-svc -o jsonpath='{.spec.clusterIP}')"
  echo "Service keep-svc in the child: uid $svc_uid0, clusterIP $svc_ip0"
  echo "pro image licence lines:"; licence_lines
  sort -u "$work/pods.log" > "$work/pods.before"; rev_s0="$(deploy_rev)"; t_switch="$(date -u +%H:%M:%SZ)"

  log "oss 2. the profile of this checkout moves the control plane to vcluster-oss: one in-place helm upgrade of the same release"
  profile_install_local
  prof() { K get childplatformprofiles.selfservice.krateo.io default -o json | jq -r '.spec.vcluster.controlPlane.statefulSet.image | "\(.registry // "ghcr.io")/\(.repository):\(.tag)"'; }
  want_image="$(prof)"; echo "the live profile names the control plane image: $want_image"
  case "$want_image" in *vcluster-oss:*@sha256:*) ;; *) die "the checkout's profile does not name vcluster-oss by digest: $want_image";; esac
  oss_running() { local i; i="$(cp_image)"; echo "image $i; running: $(cp_running_image)"; case "$i" in *vcluster-oss*) ;; *) return 1;; esac; [ "$(deploy_rev)" != "$rev_s0" ]; }
  poll "the control plane deployment names vcluster-oss" 600 oss_running || die "the parent did not roll the child to vcluster-oss"
  child_up || echo "(child not up after the switch)"
  sleep 30

  log "oss 3. assertions after the switch"
  oss_img() { cp_running_image; cp_running_image | grep -q 'ready=true'; } # the image itself is proved by OSS_EXACT_IMAGE (a digest-pinned container reports no repository name)
  one_cp_restart() { local c; c="$(new_pods cp)"; echo "control-plane pods created since the switch: $c; etcd pod uid before $etcd_uid0, now $(etcd_pod_uid)"; [ "$c" = 1 ] && [ "$(etcd_pod_uid)" = "$etcd_uid0" ]; }
  same_release() { local h; h="$(hist_json)" || return 1; hist_show; [ "$(jq -r 'map(select(.status == "uninstalled" or .status == "uninstalling")) | length' <<<"$h")" = 0 ] && [ "$(jq -r 'sort_by(.revision) | .[0].updated' <<<"$h")" = "$hist_first0" ] && [ "$(jq -r 'sort_by(.revision) | .[-1].status' <<<"$h")" = deployed ] && [ "$(jq -r 'length' <<<"$h")" -ge 2 ]; }
  sts_same() { local u; u="$(K -n "$ns" get "sts/$name-etcd" -o jsonpath='{.metadata.uid}')"; echo "before $sts_uid0; now $u"; [ "$u" = "$sts_uid0" ]; }
  pvc_same() { local p; p="$(pvc_id)"; echo "before $pvc0; now $p"; [ "$p" = "$pvc0" ]; }
  marker_kept() { [ "$(KC get namespace upgrade-marker -o jsonpath='{.metadata.uid}' 2>&1)" = "$ns_uid" ] && [ "$(KC -n upgrade-marker get configmap marker -o jsonpath='{.data.value}')" = "$marker" ]; }
  assert OSS_READY "the control plane is ready after the switch" oss_img
  assert OSS_ONE_RESTART "exactly one new control-plane pod, and the etcd pod is the same one" one_cp_restart
  assert OSS_SAME_RELEASE "the same helm release was upgraded in place (no uninstall, revision 1 kept)" same_release
  assert OSS_VCLUSTER_SAME "the Vcluster object is the same (uid)" vc_same_uid
  assert OSS_STS_SAME "the etcd StatefulSet is the same one" sts_same
  assert OSS_PVC_SAME "the etcd PVC is the same one" pvc_same
  svc_kept() { local u ip h; u="$(KC -n upgrade-marker get svc keep-svc -o jsonpath='{.metadata.uid}' 2>&1)"; ip="$(KC -n upgrade-marker get svc keep-svc -o jsonpath='{.spec.clusterIP}' 2>&1)"
    h="$(K -n "$ns" get svc -o name 2>&1 | grep -c 'keep-svc')"; echo "Service uid $svc_uid0 -> $u; clusterIP $svc_ip0 -> $ip; synced to the host: $h"; [ "$u" = "$svc_uid0" ] && [ "$ip" = "$svc_ip0" ] && [ "$h" -ge 1 ]; }
  exact_image() { local si id; si="$(pod_field image)"; id="$(pod_field imageID)"; echo "profile: $want_image"; echo "pod spec image: $si"; echo "pod imageID: $id"; image_matches "$si" "$id" "$want_image"; }
  control_wrong_digest() { local si id; si="$(pod_field image)"; id="$(pod_field imageID)"; ! image_matches "$si" "$id" "${want_image%@*}@sha256:$(printf '0%.0s' $(seq 64))"; }
  control_pro_image() { local si id; si="$(pod_field image)"; id="$(pod_field imageID)"; ! image_matches "$si" "$id" "ghcr.io/loft-sh/vcluster-pro:0.37.9@${want_image#*@}"; }
  assert OSS_EXACT_IMAGE "the running pod uses exactly the repository, version and digest the live profile names" exact_image
  assert CONTROL_WRONG_DIGEST "planted control: the same check refuses a profile naming another digest" control_wrong_digest
  assert CONTROL_PRO_IMAGE "planted control: the same check refuses the pro repository with the same digest" control_pro_image
  assert OSS_SERVICE_KEPT "a Service written in the child before the switch is still there (same uid and cluster IP) and still synced to the host" svc_kept
  assert OSS_MARKER "the namespace and ConfigMap written in the child before the switch are still there" marker_kept
  assert OSS_FROMHOST_AFTER "host-to-child Secret sync works on the oss image" fh_check oss
  assert OSS_NO_LICENCE_ERROR "the oss control plane log has no licence or pro-feature error" no_licence_error
  assert OSS_PARENT_READY "the parent is Ready and Synced" parent_ready_oss
  echo "control-plane pod now: $(cp_running_image)"; echo "switch started $t_switch"

  log "oss 4. a NEW child comes up on the oss image with the profile of this checkout"
  ns1="$ns"; name1="$name"; ns2=tenant-rehearse2; name2=rehearse2
  K create namespace "$ns2" >/dev/null; K label namespace "$ns2" rehearsal.krateo.io/no-synced-pods=true >/dev/null
  K apply -f - >/dev/null <<YAML
apiVersion: composition.krateo.io/$(vv "$SS_NEW")
kind: $parent_kind
metadata: {name: $name2, namespace: $ns2}
spec:
  instanceName: $name2
  datastore: etcd
  childAdmin: {username: $name2}
YAML
  ns="$ns2"; name="$name2"
  poll "the second Vcluster exists" 600 K -n "$ns" get vclusters.composition.krateo.io "$name" || die "no second Vcluster rendered"
  child_up || echo "(second child not up)"
  new_oss() { echo "$(cp_image); running: $(cp_running_image)"; image_matches "$(pod_field image)" "$(pod_field imageID)" "$want_image" && cp_running_image | grep -q 'ready=true'; }
  new_api() { api_up >/dev/null && KC create namespace new-child-check >/dev/null && KC get namespace new-child-check >/dev/null; }
  new_hist() { hist_show; [ "$(hist_last_chart)" = "vcluster-$VC_OLD" ] && [ "$(hist_last_status)" = deployed ]; }
  assert OSS_NEW_CHILD "a new child came up with the profile of this checkout on vcluster-oss, ready" new_oss
  assert OSS_NEW_CHILD_API "the new child's API server serves requests (create and read a namespace)" new_api
  assert OSS_NEW_CHILD_FROMHOST "host-to-child Secret sync works in the new child" fh_check new
  assert OSS_NEW_CHILD_RELEASE "the new child's release is the vcluster chart, deployed" new_hist
  ns="$ns1"; name="$name1"
  echo "control-plane image: before $img0 | after $(cp_image)"
  log "verdict (oss)"
  rc=0; for i in "${ids[@]}"; do echo "  ${R[$i]}  $i"; [ "${R[$i]}" = PASS ] || rc=1; done
  [ "$rc" = 0 ] && echo "OSS SWITCH PASSED" || echo "OSS SWITCH FAILED: see the evidence above"
  exit "$rc"
fi
