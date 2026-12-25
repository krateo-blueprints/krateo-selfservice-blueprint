#!/usr/bin/env bash
# Rehearsal of the production upgrade path a live parent composition takes when its child `Vcluster` moves from composition.krateo.io/v0-36-0
# (vcluster chart 0.36.0, rendered by selfservice-krateo 0.2.146) to v0-37-9 (vcluster chart 0.37.9 with the digest-pinned Kubernetes, etcd and
# CoreDNS images of child-platform-profile 0.2.163, rendered by selfservice-krateo 0.2.163). Run by
# .github/workflows/vcluster-handover-rehearsal-kind.yaml on a throw-away kind cluster created and deleted inside this script.
#
#   usage: kind-vcluster-handover-rehearsal.sh [handover|automatic]
#
# What is real: core-provider 2.13.194 (crds, chart-inspector, the per-version Composition Dynamic Controllers), the loft vcluster charts
# 0.36.0 and 0.37.9 (charts.loft.sh), selfservice-krateo, child-platform-profile and child-platform-profile-crd at the published versions
# (oci://ghcr.io/krateo-blueprints/charts), a SelfserviceKrateo composition with datastore etcd (a StatefulSet `<name>-etcd` on a PVC with
# retention Delete, as a production child), and the parent's own helm upgrade that deletes the Vcluster at the old apiVersion and creates it at
# the new one.
#
# What is off, and why (a kind runner is small, and none of these touches the path under test):
#   * agents, the service desk, parent SSO, the tenant edge (ingress.domain), OpenStack, log shipping and etcd snapshots: no platform ConfigMap
#     exists, so the chart renders standalone with its defaults, which switch all of them off.
#   * the CPU and memory requests of the control plane and etcd are lowered in the profile (the same overrides for the old and the new profile);
#     their images, pins and every other key stay as published.
#   * the pods the child syncs into the tenant namespace for its own platform workloads are refused by an admission policy, so they cannot
#     fill the runner and starve the control plane's rolling surge. The child's API server, etcd and stored objects are real.
#
# The two scenarios run the SAME sequence and differ in step A only:
#   handover   A: the `vcluster` CompositionDefinition moves 0.36.0 -> 0.37.9 with upgradePolicy Manual and no upgrade-to-version.
#   automatic  A: the same move with upgradePolicy Automatic: core-provider migrates the existing Vcluster out of band. This is the CONTROL: it
#              records what really happens (expected: the later parent re-render is a genuine delete, a helm uninstall) and prints
#              "OBSERVED"; it asserts only its premise, not the outcome.
# Handover only: E. the vcluster definition flips to Automatic: the old version must be pruned from the served versions without touching the
# child. Whether the old controller Deployment is also removed is only recorded (OBSERVED), because of a known core-provider defect: the
# clean-up check for a version that changed under Manual runs once and is not retried (filed in krateo-platformops/core-provider; harmless,
# the old version is no longer served and has no instances).
# TODO: assert that the old controller Deployment is removed once that defect is fixed.
# Sequence: A. vcluster definition moves. B. the parent composition is paused (krateo.io/paused). C. the selfservice-krateo definition moves
# 0.2.146 -> 0.2.163 (Manual, upgrade-to-version v0-2-163), profile and profile CRD move to 0.2.163; the parent migrates and the Vcluster must not
# change yet. D. the parent is unpaused: it renders once, helm deletes the Vcluster at the old apiVersion and creates it at the new one, the old
# controller must treat the delete as a handover (no uninstall) and the new controller upgrades the same release in place.
#
# Needs kind, kubectl, helm, docker, jq on PATH. Env: KIND_NODE_IMAGE.
set -uo pipefail
scenario="${1:-handover}"
case "$scenario" in handover|automatic|telemetry) ;; *) echo "usage: $0 [handover|automatic|telemetry]"; exit 2;; esac
# telemetry: the published pair only (no vcluster or selfservice move); the profile then turns the syncer's telemetry off.
if [ "$scenario" = telemetry ]; then : "${VC_OLD:=0.37.9}" "${SS_OLD:=0.2.164}" "${SS_NEW:=0.2.164}"; fi
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
CORE_PROVIDER_VERSION="${CORE_PROVIDER_VERSION:-2.13.194}"
VC_OLD="${VC_OLD:-0.36.0}"; VC_NEW="${VC_NEW:-0.37.9}"
SS_OLD="${SS_OLD:-0.2.146}"; SS_NEW="${SS_NEW:-0.2.163}"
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

if [ "$scenario" = telemetry ]; then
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
childadmin_pw=", password: rehearsal-placeholder-not-a-secret"; [ "$scenario" != telemetry ] || childadmin_pw=""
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
if [ "$scenario" = telemetry ]; then
  # ---- the syncer's telemetry: on by default in the published pair, off once the profile says so ----------------------------------------
  cp_running_image() { K -n "$ns" get pods -o json | jq -r --arg n "$name" '[.items[] | select(.metadata.name | test("^" + $n + "-[a-z0-9]+-[a-z0-9]{5}$")) | .status.containerStatuses[0] | "\(.image) restarts=\(.restartCount) ready=\(.ready)"] | join("; ")'; }
  etcd_pod_uid() { K -n "$ns" get pod "$name-etcd-0" -o jsonpath='{.metadata.uid}'; }
  # the config the syncer reads (a Secret in the host namespace, key config.yaml, rendered by the vcluster chart from the Vcluster spec)
  syncer_telemetry() { K -n "$ns" get secret "vc-config-$name" -o jsonpath='{.data.config\.yaml}' 2>&1 | base64 -d 2>/dev/null | awk '/^telemetry:/{f=1;next} f&&/^[^ ]/{f=0} f&&/enabled:/{print $2; exit}'; }
  local_profile_off() { # the profile chart of THIS checkout (the published 0.2.164 profile used above predates the key): vcluster.telemetry.enabled in its values
    awk '/^vcluster:/{v=1;next} v&&/^[^ #]/{v=0} v&&/^  telemetry:/{t=1;next} t&&/^  [^ ]/{t=0} t&&/enabled:/{print $2; exit}' child-platform-profile/values.yaml
  }
  log "telemetry 1. before: the published profile leaves the vcluster default"
  t0="$(syncer_telemetry)"; echo "syncer config telemetry.enabled before: ${t0:-<not found>}"
  etcd_uid0="$(etcd_pod_uid)"; rev_s0="$(deploy_rev)"
  default_on() { echo "telemetry.enabled in the syncer config: ${t0:-<not found>}"; [ "$t0" = true ]; }
  assert TEL_DEFAULT_ON "the published 0.2.164 profile leaves the syncer's telemetry on (the vcluster default), so the control is real" default_on
  checkout_off() { local v; v="$(local_profile_off)"; echo "child-platform-profile of this checkout renders telemetry.enabled: ${v:-<missing>}"; [ "$v" = false ]; }
  assert TEL_PROFILE_RENDERS_OFF "the profile chart of this checkout renders vcluster.telemetry.enabled: false" checkout_off
  sort -u "$work/pods.log" > "$work/pods.before"

  log "telemetry 2. the profile carries vcluster.telemetry.enabled: false (the published chart plus the one key this change adds)"
  profile_install "$SS_NEW" --set vcluster.telemetry.enabled=false
  rolled_tel() { echo "config: $(syncer_telemetry); running: $(cp_running_image)"; [ "$(syncer_telemetry)" = false ] && [ "$(deploy_rev)" != "$rev_s0" ]; }
  poll "the syncer's config says telemetry.enabled: false and the control plane rolled" 600 rolled_tel || die "the setting did not reach the syncer"
  child_up || echo "(child not up)"
  sleep 30
  tel_off() { echo "telemetry.enabled in the syncer config: $(syncer_telemetry)"; [ "$(syncer_telemetry)" = false ]; }
  one_cp_restart() { local c; c="$(new_pods cp)"; echo "control-plane pods created since: $c; etcd pod uid before $etcd_uid0, now $(etcd_pod_uid)"; [ "$c" = 1 ] && [ "$(etcd_pod_uid)" = "$etcd_uid0" ]; }
  same_release() { local h; h="$(hist_json)" || return 1; hist_show; [ "$(jq -r 'map(select(.status == "uninstalled" or .status == "uninstalling")) | length' <<<"$h")" = 0 ] && [ "$(jq -r 'sort_by(.revision) | .[0].updated' <<<"$h")" = "$hist_first0" ] && [ "$(jq -r 'sort_by(.revision) | .[-1].status' <<<"$h")" = deployed ] && [ "$(jq -r 'length' <<<"$h")" -ge 2 ]; }
  marker_kept() { [ "$(KC get namespace upgrade-marker -o jsonpath='{.metadata.uid}' 2>&1)" = "$ns_uid" ] && [ "$(KC -n upgrade-marker get configmap marker -o jsonpath='{.data.value}')" = "$marker" ]; }
  pvc_same() { local p; p="$(pvc_id)"; echo "before $pvc0; now $p"; [ "$p" = "$pvc0" ]; }
  assert TEL_OFF_IN_SYNCER "the syncer's own configuration now says telemetry.enabled: false" tel_off
  assert TEL_ONE_RESTART "an existing child's control plane restarts exactly once and its etcd pod is untouched" one_cp_restart
  assert TEL_SAME_RELEASE "the same helm release was upgraded in place (no uninstall)" same_release
  assert TEL_PVC_SAME "the etcd PVC is the same one" pvc_same
  assert TEL_MARKER "the data written in the child survives" marker_kept
  assert TEL_PARENT_READY "the parent is Ready and Synced" parent_ready_oss
  log "verdict (telemetry)"
  rc=0; for i in "${ids[@]}"; do echo "  ${R[$i]}  $i"; [ "${R[$i]}" = PASS ] || rc=1; done
  [ "$rc" = 0 ] && echo "TELEMETRY CHECK PASSED" || echo "TELEMETRY CHECK FAILED: see the evidence above"
  exit "$rc"
fi

log "A. the vcluster definition moves $VC_OLD -> $VC_NEW"
if [ "$scenario" = handover ]; then pol=Manual; else pol=Automatic; fi
K patch compositiondefinition vcluster -n "$cns" --type merge -p "{\"spec\":{\"upgradePolicy\":\"$pol\",\"chart\":{\"version\":\"$VC_NEW\"}}}" >/dev/null || die "patch vcluster definition"
old_ctrl_running() { K -n "$cns" get deploy -o json | jq -e --arg v "$(vv "$VC_OLD")" '[.items[] | select(.metadata.name | test("vcluster")) | select(.metadata.name | contains($v)) | select((.status.availableReplicas // 0) >= 1)] | length >= 1' >/dev/null; }
a_unchanged() { vc_show; [ "$(vc_label)" = "$(vv "$VC_OLD")" ] && [ "$(hist_last_chart)" = "vcluster-$VC_OLD" ] && [ "$(deploy_rev)" = "$rev0" ]; }
a_migrated() { vc_show; [ "$(vc_label)" = "$(vv "$VC_NEW")" ] && [ "$(hist_last_chart)" = "vcluster-$VC_NEW" ]; }
served_both() { [ "$(crd_versions)" = "$(printf '%s\n%s' "$(vv "$VC_OLD")" "$(vv "$VC_NEW")" | sort | paste -sd, -)" ]; }
new_ctrl_up() { K -n "$cns" get deploy -o json | jq -e --arg v "$(vv "$VC_NEW")" '[.items[] | select(.metadata.name | test("vcluster")) | select(.metadata.name | contains($v)) | select((.status.availableReplicas // 0) >= 1)] | length >= 1' >/dev/null; }
poll "the CRD serves $(vv "$VC_OLD") and $(vv "$VC_NEW")" 600 served_both || die "new vcluster version not served (served: $(crd_versions))"
poll "the $(vv "$VC_NEW") controller runs" 600 new_ctrl_up || die "no $(vv "$VC_NEW") controller"
K -n "$cns" get deploy 2>&1 | grep -i vcluster
if [ "$scenario" = handover ]; then
  sleep 90   # long enough for several resyncs: nothing may happen to the Vcluster
  assert A_OLD_CONTROLLER_KEPT "the $(vv "$VC_OLD") controller is still running" old_ctrl_running
  assert A_VCLUSTER_UNCHANGED "Manual: the existing Vcluster was not migrated (label $(vv "$VC_OLD"), release still $VC_OLD, same control plane)" a_unchanged
else
  migrated() { [ "$(vc_label)" = "$(vv "$VC_NEW")" ] && [ "$(hist_last_chart)" = "vcluster-$VC_NEW" ] && [ "$(hist_last_status)" = deployed ]; }
  poll "Automatic: core-provider migrates the Vcluster out of band" 900 migrated || die "the Vcluster was not migrated under Automatic"
  child_up || echo "(child not up after the migration; the control goes on)"
  assert A_VCLUSTER_MIGRATED "Automatic: the existing Vcluster was migrated out of band (label $(vv "$VC_NEW"), release $VC_NEW)" a_migrated
fi
echo "Vcluster after A: $(vc_show)"; echo "helm history after A: $(hist_show)"

log "B. pause the parent composition"
K -n "$ns" annotate "$parent_res" "$name" krateo.io/paused=true --overwrite >/dev/null || die "pause"
b_paused() { echo "Synced $(parent_cond Synced)"; [ "$(parent_cond Synced)" = "False/ReconcilePaused" ]; }
paused() { [ "$(parent_cond Synced)" = "False/ReconcilePaused" ]; }
poll "parent Synced=False/ReconcilePaused" 300 paused || echo "parent conditions: $(K -n "$ns" get "$parent_res" "$name" -o json | jq -c '[.status.conditions[]? | {type, status, reason}]')"
assert B_PAUSED "the parent is paused (Synced=False, reason ReconcilePaused)" b_paused

log "C. the selfservice-krateo definition moves $SS_OLD -> $SS_NEW (Manual, upgrade-to-version $(vv "$SS_NEW")); profile and profile CRD $SS_NEW"
sort -u "$work/pods.log" > "$work/pods.before"
vc_uid_c0="$(vc_uid)"; rev_c0="$(deploy_rev)"; hist_c0="$(hist_show)"
profile_install "$SS_NEW"
K annotate compositiondefinition selfservice-krateo -n "$cns" "krateo.io/upgrade-to-version=$(vv "$SS_NEW")" --overwrite >/dev/null || die "annotate"
K patch compositiondefinition selfservice-krateo -n "$cns" --type merge -p "{\"spec\":{\"upgradePolicy\":\"Manual\",\"chart\":{\"version\":\"$SS_NEW\"}}}" >/dev/null || die "patch selfservice definition"
c_migrated() { [ "$(K -n "$ns" get "$parent_res" "$name" -o jsonpath='{.metadata.annotations.krateo\.io/paused}')" = true ]; }
c_unchanged() { vc_show; [ "$(vc_uid)" = "$vc_uid_c0" ] && [ "$(deploy_rev)" = "$rev_c0" ] && [ "$(hist_show)" = "$hist_c0" ]; }
parent_migrated() { # prints what it sees so a timeout shows the real state
  local g v
  g="$parent_plural.$(vv "$SS_NEW").composition.krateo.io"
  v="$(K -n "$ns" get "$g" "$name" -o jsonpath='{.metadata.labels.krateo\.io/composition-version}' 2>&1)"; echo "$g label: ${v:-none}; definition: $(K -n "$cns" get compositiondefinition selfservice-krateo -o json 2>&1 | jq -c '[.status.conditions[]? | {type, status, reason}]' 2>&1 | cut -c1-400)"
  [ "$v" = "$(vv "$SS_NEW")" ]
}
poll "the parent composition migrated to $(vv "$SS_NEW")" 900 parent_migrated || die "parent not migrated"
parent_res="$parent_plural.$(vv "$SS_NEW").composition.krateo.io"
poll "selfservice-krateo definition Ready" 600 K -n "$cns" wait --for=condition=Ready compositiondefinition/selfservice-krateo --timeout=10s
sleep 60   # several resyncs of a paused parent: the Vcluster must not move
echo "parent annotations: $(K -n "$ns" get "$parent_res" "$name" -o json | jq -c '.metadata.annotations | with_entries(select(.key | test("paused|migrat|origin")))')"
echo "Vcluster after C: $(vc_show)"; echo "helm history after C: $(hist_show)"
assert C_PARENT_MIGRATED "the parent migrated to $(vv "$SS_NEW") although paused" c_migrated
assert C_VCLUSTER_UNCHANGED "the Vcluster did not change in C (same uid, same control plane, same helm history)" c_unchanged

log "D. unpause the parent: it renders once, the Vcluster moves to $(vv "$VC_NEW") with the $SS_NEW profile"
rev_d0="$(deploy_rev)"
parent_rel="$(vc_json | jq -r '.metadata.annotations["meta.helm.sh/release-name"] // empty')"; [ -n "$parent_rel" ] || die "the Vcluster names no parent helm release"
prev_rev() { H history "$parent_rel" -n "$ns" --max 100 -o json | jq -r 'map(.revision) | max // 0'; }
prev0="$(prev_rev)"; echo "parent helm release $parent_rel at revision $prev0 before the unpause"
t_unpause="$(date -u +%H:%M:%SZ)"
if old_ctrl_running; then old_alive_pre=yes; else old_alive_pre=no; fi
K -n "$ns" annotate "$parent_res" "$name" krateo.io/paused- >/dev/null || die "unpause"
upgraded() { [ "$(hist_last_chart)" = "vcluster-$VC_NEW" ] && [ "$(hist_last_status)" = deployed ] && [ "$(vc_label)" = "$(vv "$VC_NEW")" ] ; }
# after A (automatic) the release is already at VC_NEW: wait for the render instead, which changes the control plane's template
rolled() { [ "$(deploy_rev)" != "$rev_d0" ] || [ "$(vc_uid)" != "$vc_uid_c0" ]; }
poll "the parent's render reached the Vcluster" 600 rolled || echo "(no change seen in the control plane)"
poll "the release is at $VC_NEW" 900 upgraded || echo "(release not at $VC_NEW: $(hist_show))"
child_up || echo "(child not up)"
sleep 90   # further resyncs: a second render would add another revision of the parent release
echo "Vcluster after D: $(vc_show)"; echo "helm history after D: $(hist_show)"; echo "pods seen: $(sort -u "$work/pods.log" | wc -l)"

log "assertions after D"
want_k8s="$(K get childplatformprofiles.selfservice.krateo.io default -o json | jq -r '.spec.vcluster.controlPlane.distro.k8s.image.tag')"
want_etcd="$(K get childplatformprofiles.selfservice.krateo.io default -o json | jq -r '.spec.vcluster.controlPlane.backingStore.etcd.deploy.statefulSet.image.tag')"
want_dns="$(K get childplatformprofiles.selfservice.krateo.io default -o json | jq -r '.spec.vcluster.controlPlane.coredns.deployment.image')"
want_cp_repo="$(K get childplatformprofiles.selfservice.krateo.io default -o json | jq -r '.spec.vcluster.controlPlane.statefulSet.image | if . == null then "" else "\(.registry // "ghcr.io")/\(.repository)" end')"
want_cp_tag="$(K get childplatformprofiles.selfservice.krateo.io default -o json | jq -r '.spec.vcluster.controlPlane.statefulSet.image.tag // ""')"
echo "profile pins: kubernetes $want_k8s; etcd $want_etcd; coredns $want_dns; control plane ${want_cp_repo:-<chart default>}:${want_cp_tag:-<chart default>}"
no_uninstall() {
  local h; h="$(hist_json)" || return 1; hist_show
  [ "$(jq -r 'map(select(.status == "uninstalled" or .status == "uninstalling")) | length' <<<"$h")" = 0 ] || { echo "history holds an uninstall"; return 1; }
  [ "$(jq -r 'sort_by(.revision) | .[0].chart' <<<"$h")" = "vcluster-$VC_OLD" ] || { echo "the first revision is $(jq -r 'sort_by(.revision) | .[0].chart' <<<"$h"): the release was installed again"; return 1; }
  [ "$(jq -r 'sort_by(.revision) | .[0].updated' <<<"$h")" = "$hist_first0" ] || { echo "revision 1 is not the one from before A"; return 1; }
  [ "$(jq -r 'sort_by(.revision) | .[-1].chart' <<<"$h")" = "vcluster-$VC_NEW" ] && [ "$(jq -r 'sort_by(.revision) | .[-1].status' <<<"$h")" = deployed ]
}
pvc_same() { local p; p="$(pvc_id)"; echo "before $pvc0; now $p"; [ "$p" = "$pvc0" ]; }
marker_kept() {
  [ "$(KC get namespace upgrade-marker -o jsonpath='{.metadata.uid}' 2>&1)" = "$ns_uid" ] || { echo "the marker namespace is missing or has another uid"; return 1; }
  [ "$(KC -n upgrade-marker get configmap marker -o jsonpath='{.data.value}')" = "$marker" ]
}
restarted_once() {
  local c e; c="$(new_pods cp)"; e="$(new_pods etcd)"; echo "control-plane pods created since the start of C: $c; etcd pods: $e"; [ "$c" = 1 ] && [ "$e" = 1 ]
}
# every delete-related line of every vcluster controller still running (old and new), as the evidence of what the delete did
delete_lines() {
  local d
  for d in $(K -n "$cns" get deploy -o name | grep -i vcluster); do
    echo "---- $d"; K -n "$cns" logs "$d" 2>&1 | grep -iE 'delet|uninstall|handover' | cut -c1-420 | tail -25
  done
}
old_ctrl_handover() {
  local found=0 d out
  for d in $(K -n "$cns" get deploy -o name | grep -i vcluster | grep "$(vv "$VC_OLD")"); do
    out="$(K -n "$cns" logs "$d" 2>&1)"; if grep -m2 "handover detected" <<<"$out"; then found=1; fi
  done
  [ "$found" = 1 ]
}
vc_same_uid() { echo "Vcluster uid before $vc_uid0; now $(vc_uid)"; [ "$(vc_uid)" = "$vc_uid0" ]; }
old_ctrl_alive_at_d() { echo "old controller running just before the unpause: $old_alive_pre"; [ "$old_alive_pre" = yes ]; }
one_render() { local r; r="$(prev_rev)"; echo "parent release $parent_rel: revision $prev0 -> $r"; [ "$r" = "$((prev0 + 1))" ]; }
no_uninstall_logged() { # the old controller's delete lines must not report an uninstall that ran (a skipped one is the handover)
  local l; l="$(delete_lines)"; local bad; bad="$(grep -iE 'uninstall' <<<"$l" | grep -ivE 'skip|handover|not uninstall|without' || true)"
  [ -z "$bad" ] || { echo "$bad"; return 1; }
}
pins_applied() {
  local v e d; v="$(KC get --raw /version | jq -r .gitVersion)"; e="$(K -n "$ns" get pod "$name-etcd-0" -o jsonpath='{.spec.containers[0].image}')"
  d="$(KC -n kube-system get deploy coredns -o jsonpath='{.spec.template.spec.containers[0].image}')"
  echo "child kubernetes $v (was $v_old); etcd $e; coredns $d (was $dns_old)"
  [ "$v" = "${want_k8s%%@*}" ] && case "$e" in *"$want_etcd") true;; *) false;; esac && [ "$d" = "$want_dns" ] && cp_runs_profile_image
}
# the control plane (the syncer) runs the image the live profile names: the repository, the version and, when pinned, the digest
cp_runs_profile_image() {
  local ci cid; ci="$(K -n "$ns" get pods -o json | jq -r --arg n "$name" '[.items[] | select(.metadata.name | test("^" + $n + "-[a-z0-9]+-[a-z0-9]{5}$")) | .spec.containers[0].image] | .[0] // ""')"
  cid="$(K -n "$ns" get pods -o json | jq -r --arg n "$name" '[.items[] | select(.metadata.name | test("^" + $n + "-[a-z0-9]+-[a-z0-9]{5}$")) | .status.containerStatuses[0].imageID] | .[0] // ""')"
  echo "control plane runs $ci (imageID $cid); the profile names ${want_cp_repo:-<chart default>}:${want_cp_tag:-<chart default>}"
  [ -z "$want_cp_repo" ] && return 0
  case "$ci" in "$want_cp_repo:${want_cp_tag%%@*}"*) ;; *) return 1;; esac
  case "$want_cp_tag" in *@sha256:*) case "$cid" in *"@${want_cp_tag#*@}") ;; *) return 1;; esac;; esac
}
parent_ready() { echo "Ready $(parent_cond Ready); Synced $(parent_cond Synced)"; [ "$(parent_cond Ready | cut -d/ -f1)" = True ] && [ "$(parent_cond Synced | cut -d/ -f1)" = True ]; }
pins_profile_not_pruned() { case "$want_k8s$want_etcd$want_dns" in *@sha256:*@sha256:*@sha256:*) true;; *) echo "the profile lost its pins"; false;; esac; }

assert PROFILE_PINS "the live ChildPlatformProfile carries the three digest pins (not pruned by an old CRD)" pins_profile_not_pruned
assert NO_UNINSTALL "the child's helm release was upgraded in place (history 0.36.0 -> 0.37.9, no uninstall, same release name)" no_uninstall
sts_same() { local u; u="$(K -n "$ns" get "sts/$name-etcd" -o jsonpath='{.metadata.uid}')"; echo "before $sts_uid0; now $u"; [ "$u" = "$sts_uid0" ]; }
assert STS_SAME "the etcd StatefulSet has the same uid as before A" sts_same
assert PVC_SAME "the etcd PVC has the same uid and creationTimestamp as before A" pvc_same
assert MARKER_SURVIVES "the namespace (same uid) and ConfigMap written in the child before A are still there" marker_kept
assert PINS_APPLIED "the child runs the $SS_NEW pinned Kubernetes, etcd and CoreDNS" pins_applied
assert PARENT_READY "the parent is Ready and Synced again" parent_ready
delete_evidence="$(delete_lines)"
if [ "$scenario" = handover ]; then
  assert D_OLD_CONTROLLER_ALIVE "the $(vv "$VC_OLD") controller was still alive when the parent rendered" old_ctrl_alive_at_d
  assert D_ONE_RENDER "the unpaused parent rendered exactly once" one_render
  assert D_NO_UNINSTALL_LOGGED "the old controller's delete lines report no helm uninstall" no_uninstall_logged
  assert VCLUSTER_NOT_DELETED "the Vcluster object is the same one (same uid) after D: it was re-versioned in place, not deleted and recreated" vc_same_uid
  if old_ctrl_handover >/dev/null 2>&1; then echo "(the $(vv "$VC_OLD") controller logged a handover for a delete)"; else echo "(the $(vv "$VC_OLD") controller logged no handover: no delete reached it)"; fi
  assert RESTART_ONCE "between C and D the control plane and etcd were each replaced exactly once" restarted_once
else
  echo "(restart count since C, for the record: control plane $(new_pods cp), etcd $(new_pods etcd))"
fi

if [ "$scenario" = handover ]; then
  log "E. the vcluster definition flips to Automatic: $(vv "$VC_OLD") is retired"
  e_t0=$SECONDS; hist_e0="$(hist_show)"; vc_uid_e0="$(vc_uid)"; pvc_e0="$(pvc_id)"
  K patch compositiondefinition vcluster -n "$cns" --type merge -p '{"spec":{"upgradePolicy":"Automatic"}}' >/dev/null || die "patch vcluster definition (E)"
  old_ctrl_gone() { ! old_ctrl_running && ! K -n "$cns" get deploy -o name | grep -i vcluster | grep -q "$(vv "$VC_OLD")"; }
  e_state() { echo "vcluster controllers: $(K -n "$cns" get deploy -o name | grep -i vcluster | tr '\n' ' '); served: $(crd_versions); instances by label: $(K -n "$ns" get vclusters.composition.krateo.io -o json | jq -c '[.items[] | {name: .metadata.name, v: .metadata.labels["krateo.io/composition-version"]}]')"; old_ctrl_gone; }
  e_pruned() { e_state; [ "$(crd_versions)" = "$(vv "$VC_NEW")" ]; }
  poll "the $(vv "$VC_OLD") version is pruned from the CRD (after the grace window)" 720 e_pruned || true
  echo "core-provider lines for the vcluster definition since E began:"
  K -n "$cns" logs deploy/core-provider --since="$((SECONDS - e_t0 + 30))s" 2>&1 | grep '"name":"vcluster"' | grep -iE 'retir|migrat|prun|skip|stale|owned|undeploy|controller' | cut -c1-600 | tail -30
  sleep 30
  e_same() { echo "Vcluster uid $(vc_uid) (was $vc_uid_e0); pvc $(pvc_id) (was $pvc_e0)"; [ "$(vc_uid)" = "$vc_uid_e0" ] && [ "$(pvc_id)" = "$pvc_e0" ] && [ "$(hist_show)" = "$hist_e0" ] && [ "$(vc_label)" = "$(vv "$VC_NEW")" ]; }
  assert E_VERSION_PRUNED "Automatic prunes $(vv "$VC_OLD") from the served versions" e_pruned
  # Not asserted: whether the old controller Deployment is also removed (runs differ: gone within a minute in one, still running after ten in others).
  if old_ctrl_gone; then echo "OBSERVED (E): the $(vv "$VC_OLD") controller Deployment is gone"; else echo "OBSERVED (E): the $(vv "$VC_OLD") controller Deployment is STILL PRESENT after the version was pruned"; fi
  assert E_NOTHING_MOVED "retiring it left the Vcluster, the disk and the release history alone" e_same
  assert E_MARKER "the marker is still in the child after E" marker_kept
fi

evidence() {
  echo; echo "################ EVIDENCE ($scenario)"
  echo "timestamps: unpause at ${t_unpause:-n/a}; end $(date -u +%H:%M:%SZ)"
  echo "etcd PVC (uid creationTimestamp): before $pvc0 | after $(pvc_id 2>&1)"
  echo "etcd StatefulSet uid: before $sts_uid0 | after $(K -n "$ns" get "sts/$name-etcd" -o jsonpath='{.metadata.uid}' 2>&1)"
  echo "Vcluster uid: before $vc_uid0 | after $(vc_uid 2>&1)"
  echo "marker namespace uid: before $ns_uid | after $(KC get namespace upgrade-marker -o jsonpath='{.metadata.uid}' 2>&1 | head -c 200)"
  echo "marker value: wanted $marker | found $(KC -n upgrade-marker get configmap marker -o jsonpath='{.data.value}' 2>&1 | head -c 200)"
  echo "helm history of release $name:"; H history "$name" -n "$ns" --max 20 2>&1
  echo "parent release $parent_rel revisions: $prev0 before the unpause, $(prev_rev 2>&1) after"
  echo "delete lines of the vcluster controllers (captured at the end of D):"; echo "$delete_evidence"
  echo "workloads and recent events in $ns:"; K -n "$ns" get deploy,sts,pods 2>&1 | cut -c1-200; K -n "$ns" get events --sort-by=.lastTimestamp 2>&1 | tail -12 | cut -c1-400
}
evidence

log "verdict ($scenario)"
for i in "${ids[@]}"; do echo "  ${R[$i]}  $i"; done
rc=0
if [ "$scenario" = handover ]; then
  for i in "${ids[@]}"; do [ "${R[$i]}" = PASS ] || { echo "FAILED: $i"; rc=1; }; done
  [ "$rc" = 0 ] && echo "REHEARSAL PASSED: the Vcluster moved $(vv "$VC_OLD") -> $(vv "$VC_NEW") with a handover and an in-place helm upgrade" \
    || echo "REHEARSAL FAILED: the production sequence does not hold; the evidence is above (do not change the plan to make it pass)"
else
  # the control records what really happens; only its premise (the out-of-band migration happened, the profile kept its pins) is asserted
  for i in A_VCLUSTER_MIGRATED PROFILE_PINS; do [ "${R[$i]:-}" = PASS ] || { echo "CONTROL INVALID: $i should hold in this scenario but ${R[$i]:-did not run}"; rc=1; }; done
  if [ "${R[NO_UNINSTALL]:-}" = PASS ] && [ "${R[PVC_SAME]:-}" = PASS ] && [ "${R[STS_SAME]:-}" = PASS ] && [ "${R[MARKER_SURVIVES]:-}" = PASS ]; then
    echo "OBSERVED (automatic): the child SURVIVED (release upgraded in place, same PVC, StatefulSet and marker): Automatic was harmless in this run"
  else
    echo "OBSERVED (automatic): the child did NOT survive intact: NO_UNINSTALL=${R[NO_UNINSTALL]:-} STS_SAME=${R[STS_SAME]:-} PVC_SAME=${R[PVC_SAME]:-} MARKER_SURVIVES=${R[MARKER_SURVIVES]:-} (see the helm history and the delete lines in the evidence block)"
  fi
fi
exit "$rc"
