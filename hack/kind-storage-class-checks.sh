#!/usr/bin/env bash
# The cluster checks of the storage-class key (docs/child-storage-class.md), on ONE throw-away kind cluster that this script creates and
# deletes. Real: core-provider, the loft vcluster chart 0.37.9, External Secrets, the profile chart and this checkout's selfservice-krateo
# (packaged from the directory, served over http to core-provider), the MongoDB operator pin of the installer (mongodb-operator 0.2.0).
#
#   A  two classes on one cluster: a new platform takes the class the key names (control store claim and StatefulSet template); a platform
#      that exists keeps its class when the key is changed or removed (the release stays deployed, the StatefulSet is the same one);
#      a class the cluster does not have refuses a new platform with the sentence that the cluster does not have it; a new platform after the key moved takes the other class.
#   B  the synced claim carries vcluster's managed-by label (the label the leftover-claim refusal selects on).
#   C  the operator's own volume defaults, read from a StatefulSet it created: data-volume 10G and logs-volume 2G, ReadWriteOnce; and the
#      list this chart writes (taken from the rendered child installer values) produces the same names, sizes and access modes, with the class.
#
# Needs kind, kubectl, helm, docker, jq, python3 (PyYAML) on PATH. Prints no credentials. Env: KIND_NODE_IMAGE, CORE_PROVIDER_VERSION.
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
CORE_PROVIDER_VERSION="${CORE_PROVIDER_VERSION:-2.13.181}"
VC=0.37.9
ocirepo=oci://ghcr.io/krateo-platformops/charts
cluster="sclass-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"
cns=krateo-system
tools="docker.io/alpine/k8s:1.37.4"
http_pid=""
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
log() { printf '\n== [%s] %s\n' "$(date -u +%H:%M:%SZ)" "$*"; }
die() { echo "FATAL: $*"; exit 1; }
diag() {
  echo; echo "######## diagnostics"
  K get pods -A 2>&1 | sed -n 1,80p
  K get sc 2>&1
  K -n "$cns" get compositiondefinitions.core.krateo.io 2>&1 | head
  for n in tenant-sc1 tenant-sc3 tenant-sc4; do K -n "$n" get vclusters.composition.krateo.io,pvc -o wide 2>&1 | head -12; K -n "$n" get events --sort-by=.lastTimestamp 2>&1 | tail -8 | cut -c1-400; done
  K -n "$cns" logs deploy/core-provider --tail=40 2>&1 | cut -c1-400 | tail -15
}
cleanup() {
  rc=$?
  [ "$rc" -eq 0 ] || diag
  [ -z "$http_pid" ] || kill "$http_pid" >/dev/null 2>&1 || true
  kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true
  rm -rf "${work:?}"
}
trap cleanup EXIT
poll() { local what="$1" limit="$2"; shift 2; local end=$((SECONDS + limit)) out=""
  while :; do if out="$("$@" 2>&1)"; then echo "ok   $what"; return 0; fi
    [ "$SECONDS" -lt "$end" ] || { echo "TIMEOUT $what (${limit}s); last output:"; echo "$out" | tail -20; return 1; }; sleep 3; done; }
must() { "$@" || die "step failed: $*"; }
declare -A R; ids=()
assert() { local id="$1" desc="$2" out; shift 2
  if out="$("$@" 2>&1)"; then R[$id]=PASS; echo "PASS: [$id] $desc"; else R[$id]=FAIL; echo "FAIL: [$id] $desc"; fi
  [ -z "$out" ] || echo "$out" | sed 's/^/        /'; ids+=("$id"); }
vv() { echo "v${1//./-}"; }

log "kind cluster $cluster, two StorageClasses"
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 180s || die "kind"
K create namespace "$cns" >/dev/null
# the second class: the same provisioner as kind's default, not default itself
K apply -f - >/dev/null <<'YAML'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: {name: second}
provisioner: rancher.io/local-path
volumeBindingMode: WaitForFirstConsumer
reclaimPolicy: Delete
YAML
K get sc
for n in tenant-sc1 tenant-sc3 tenant-sc4 mgns; do K create namespace "$n" >/dev/null; done
# a child's own workload pods are not run on this runner (as in kind-vcluster-oss-switch.sh): the control plane, etcd and the claims are what is read
for n in tenant-sc1 tenant-sc3 tenant-sc4; do K label namespace "$n" rehearsal.krateo.io/no-synced-pods=true >/dev/null; done
K apply -f - >/dev/null <<'YAML'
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

log "core-provider $CORE_PROVIDER_VERSION, External Secrets"
must H install core-provider-crds "$ocirepo/core-provider-crds" --version "$CORE_PROVIDER_VERSION" -n "$cns" --wait
must H install core-provider "$ocirepo/core-provider" --version "$CORE_PROVIDER_VERSION" -n "$cns" --wait --timeout 10m \
  --set chartInspector.replicaCount=1 --set chartInspector.podDisruptionBudget.enabled=false \
  --set chartInspector.resources.requests.cpu=100m --set chartInspector.resources.requests.memory=128Mi \
  --set resources.requests.cpu=100m --set resources.requests.memory=256Mi \
  --set cdc.pool.default.resources.requests.cpu=50m --set cdc.pool.default.resources.requests.memory=256Mi \
  --set cdc.resyncInterval=30s
must H repo add external-secrets https://charts.external-secrets.io >/dev/null
must H upgrade --install external-secrets external-secrets/external-secrets --version "${ESO_CHART_VERSION:-2.14.0}" -n external-secrets --create-namespace \
  --set installCRDs=true --wait --timeout 8m >/dev/null

log "this checkout, packaged and served over http"
stamped="$work/stamped"; mkdir -p "$stamped/serve"
for d in child-platform-profile-crd child-platform-profile chart; do
  cp -R "$root/$d" "$stamped/$d"
  sed -i.bak "s/CHART_VERSION/0.0.1/g" "$stamped/$d/Chart.yaml" && rm -f "${stamped:?}/${d:?}/Chart.yaml.bak"
done
rm -rf "${stamped:?}/chart/tests"
H package "$stamped/chart" -d "$stamped/serve" >/dev/null || die "package"
ssname="$(ls "$stamped/serve" | sed 's/-0.0.1.tgz//')"; echo "chart: $ssname"
( cd "$stamped/serve" && exec python3 -m http.server 8099 --bind 0.0.0.0 >"$work/http.log" 2>&1 ) & http_pid=$!
sleep 1
gw="$(docker network inspect kind -f '{{range .IPAM.Config}}{{.Gateway}} {{end}}' | tr ' ' '\n' | grep -v ':' | head -1)"
curl -sfI "http://$gw:8099/$ssname-0.0.1.tgz" | head -1 || die "chart not served"

profile_install() { # profile_install <storageClass or empty>
  must H upgrade --install child-platform-profile-crd "$stamped/child-platform-profile-crd" -n "$cns" --wait
  local args=(--set vcluster.controlPlane.statefulSet.resources.requests.cpu=200m --set vcluster.controlPlane.statefulSet.resources.requests.memory=512Mi
    --set vcluster.controlPlane.statefulSet.resources.limits.cpu=2 --set vcluster.controlPlane.statefulSet.resources.limits.memory=2Gi
    --set vcluster.controlPlane.backingStore.etcd.deploy.statefulSet.resources.requests.cpu=50m
    --set vcluster.controlPlane.backingStore.etcd.deploy.statefulSet.resources.requests.memory=128Mi)
  [ -z "$1" ] || args+=(--set "childKrateo.storageClass=$1")
  must H upgrade --install child-platform-profile "$stamped/child-platform-profile" -n "$cns" --wait "${args[@]}"
}
K apply -f - >/dev/null <<EOF
apiVersion: core.krateo.io/v1alpha1
kind: CompositionDefinition
metadata: {name: vcluster, namespace: $cns}
spec:
  chart: {url: https://charts.loft.sh, repo: vcluster, version: "$VC"}
EOF
poll "vcluster definition Ready" 600 K -n "$cns" wait --for=condition=Ready compositiondefinition/vcluster --timeout=10s || die "vcluster definition"
log "profile with storageClass=second, then selfservice-krateo from this checkout"
profile_install second
K apply -f - >/dev/null <<EOF
apiVersion: core.krateo.io/v1alpha1
kind: CompositionDefinition
metadata: {name: selfservice-krateo, namespace: $cns}
spec:
  chart: {url: "http://$gw:8099/$ssname-0.0.1.tgz", version: "0.0.1"}
EOF
poll "selfservice-krateo definition Ready" 900 K -n "$cns" wait --for=condition=Ready compositiondefinition/selfservice-krateo --timeout=10s || die "selfservice-krateo definition"
crd="$(K get crd -o json | jq -r '.items[] | select(.spec.group == "composition.krateo.io" and (.spec.names.kind | ascii_downcase) == "selfservicekrateo") | .metadata.name')"
[ -n "$crd" ] || die "no SelfserviceKrateo CRD"
parent_kind="$(K get crd "$crd" -o jsonpath='{.spec.names.kind}')"; parent_plural="$(K get crd "$crd" -o jsonpath='{.spec.names.plural}')"
parent_res="$parent_plural.$(vv 0.0.1).composition.krateo.io"
new_platform() { # new_platform <name>
  K apply -f - >/dev/null <<EOF
apiVersion: composition.krateo.io/$(vv 0.0.1)
kind: $parent_kind
metadata: {name: $1, namespace: tenant-$1}
spec:
  instanceName: $1
  datastore: etcd
  childAdmin: {username: $1}
EOF
}
sc_of_sts() { K -n "tenant-$1" get "sts/$1-etcd" -o json | jq -r '.spec.volumeClaimTemplates[] | select(.metadata.name == "data") | .spec.storageClassName // "none"'; }
sc_of_pvc() { K -n "tenant-$1" get "pvc/data-$1-etcd-0" -o jsonpath='{.spec.storageClassName}' 2>/dev/null; }
annotation() { K -n "tenant-$1" get vclusters.composition.krateo.io "$1" -o json | jq -c '.metadata.annotations["selfservice.krateo.io/storage-class"] // "{}" | try fromjson catch {}'; }
helm_status() { H history "$1" -n "tenant-$1" --max 50 -o json | jq -r 'sort_by(.revision) | .[-1] | "\(.status) rev \(.revision)"'; }

log "A1. a NEW platform takes the class the key names (second); the default class is standard"
new_platform sc1
poll "the Vcluster of sc1 exists" 600 K -n tenant-sc1 get vclusters.composition.krateo.io sc1 || die "no Vcluster for sc1"
poll "the etcd StatefulSet of sc1 exists" 600 K -n tenant-sc1 get sts/sc1-etcd || die "no etcd StatefulSet"
a1_class() { local s; s="$(sc_of_sts sc1)"; echo "etcd StatefulSet claim template class: $s"; [ "$s" = second ]; }
a1_pvc() { local p; p="$(sc_of_pvc sc1)"; echo "etcd claim class: $p"; [ "$p" = second ]; }
a1_ann() { local a; a="$(annotation sc1)"; echo "annotation: $a"; [ "$(jq -r '.applied' <<<"$a")" = second ] && [ "$(jq -r '.asked' <<<"$a")" = second ]; }
poll "the etcd claim exists" 300 K -n tenant-sc1 get pvc/data-sc1-etcd-0 || true
assert A1_STS_CLASS "the new platform's etcd StatefulSet template names the class of the key" a1_class
assert A1_PVC_CLASS "the new platform's etcd claim has the class of the key" a1_pvc
assert A1_ANNOTATION "the status annotation says asked=applied=second" a1_ann
echo "StorageClasses: $(K get sc -o jsonpath='{range .items[*]}{.metadata.name}{" default="}{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}{"; "}{end}')"

log "B. the child comes up; a claim made inside it is synced with vcluster's managed-by label"
workloads_ready() { K -n tenant-sc1 get deploy/sc1 sts/sc1-etcd -o json 2>&1 | jq -e '[.items[] | select((.status.readyReplicas // 0) >= .spec.replicas)] | length == 2' >/dev/null; }
poll "the control plane and etcd of sc1 are ready" 900 workloads_ready || die "sc1 not up"
K -n tenant-sc1 apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: probe}
spec:
  containers: [{name: tools, image: "$tools", command: [sleep, "7200"], volumeMounts: [{name: kc, mountPath: /kc, readOnly: true}]}]
  volumes: [{name: kc, secret: {secretName: vc-sc1, items: [{key: config, path: config}]}}]
EOF
K -n tenant-sc1 wait --for=condition=Ready pod/probe --timeout=240s >/dev/null || die "probe"
KC() { K -n tenant-sc1 exec -i probe -- env HOME=/tmp kubectl --kubeconfig /kc/config --server "https://sc1.tenant-sc1:443" "$@"; }
api_up() { KC get --raw /version >/dev/null 2>&1; }
poll "the child API answers" 400 api_up || die "child API"
must KC apply -f - <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: lbl-check, namespace: default}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: second
  resources: {requests: {storage: 1Gi}}
EOF
synced_claim() { K -n tenant-sc1 get pvc -o json | jq -r '.items[] | select(.metadata.name | startswith("lbl-check-x-default-x-sc1")) | .metadata.name' | head -1; }
synced_exists() { [ -n "$(synced_claim)" ]; }
poll "the claim is synced to the host namespace" 180 synced_exists || true
b_label() { local n l; n="$(synced_claim)"; echo "synced claim: ${n:-none}"; [ -n "$n" ] || return 1
  l="$(K -n tenant-sc1 get pvc "$n" -o jsonpath='{.metadata.labels.vcluster\.loft\.sh/managed-by}')"; echo "label vcluster.loft.sh/managed-by=$l"; [ "$l" = sc1 ]; }
b_selector() { local c; c="$(K -n tenant-sc1 get pvc -l vcluster.loft.sh/managed-by=sc1 -o name | wc -l | tr -d ' ')"; echo "claims selected by the label: $c"; [ "$c" -ge 1 ]; }
b_other_name() { local c; c="$(K -n tenant-sc1 get pvc -l vcluster.loft.sh/managed-by=other -o name | wc -l | tr -d ' ')"; echo "claims selected by another name: $c"; [ "$c" = 0 ]; }
assert B_LABEL "the claim made in the child is on the host with managed-by = the platform's name" b_label
assert B_SELECTOR "a selector on that label finds the platform's claims" b_selector
assert B_CONTROL "planted control: a selector on another platform name finds none" b_other_name

log "A2. the key CHANGED and then REMOVED: the platform that exists keeps its class, its release stays deployed"
st0="$(helm_status sc1)"; sts_uid0="$(K -n tenant-sc1 get sts/sc1-etcd -o jsonpath='{.metadata.uid}')"
echo "before: $st0"
# A render that ran after the change is observable: the status annotation carries `asked`, which follows the key even when the spec does not
# change (an existing platform keeps its class). Wait for that, with a limit, and only then read what the platform kept.
asked_is() { local a; a="$(annotation sc1)"; echo "annotation: $a"; [ "$(jq -r '.asked // ""' <<<"$a")" = "$1" ]; }
asked_standard() { asked_is standard; }
asked_none() { asked_is ""; }
profile_install standard
poll "the status shows the new key (a render ran after the change)" 900 asked_standard || echo "NOTE: no render observed after the change"
a2_kept() { local s a; s="$(sc_of_sts sc1)"; a="$(annotation sc1)"; echo "class $s; annotation $a; release $(helm_status sc1)"
  [ "$s" = second ] && [ "$(jq -r '.applied' <<<"$a")" = second ] && [ "$(K -n tenant-sc1 get sts/sc1-etcd -o jsonpath='{.metadata.uid}')" = "$sts_uid0" ] && [[ "$(helm_status sc1)" == deployed* ]]; }
assert A2_KEY_CHANGED "key changed to standard: the existing platform keeps second (same StatefulSet), release deployed" a2_kept
profile_install ""
poll "the status shows the key removed (a render ran after the change)" 900 asked_none || echo "NOTE: no render observed after the change"
assert A2_KEY_REMOVED "key removed: the existing platform still keeps second, release deployed" a2_kept

log "A3. a class the cluster does not have refuses a NEW platform (the sentence says the cluster has no such class)"
profile_install nosuchclass
new_platform sc3
a3_refused() { local m; m="$(K -n tenant-sc3 get "$parent_res" sc3 -o json | jq -r '[.status.conditions[]? | .message // ""] | join(" | ")')"; echo "messages: ${m:0:500}"
  [[ "$m" == *"names a StorageClass that the cluster does not have"* ]] && ! K -n tenant-sc3 get vclusters.composition.krateo.io sc3 >/dev/null 2>&1; }
poll "sc3 is refused with the sentence" 300 a3_refused || true
assert A3_UNKNOWN_CLASS "the new platform is refused with the sentence, and no Vcluster exists" a3_refused

log "A4. the key moved to standard: a new platform takes standard, the first one still second (two classes, one cluster)"
profile_install standard
new_platform sc4
poll "the etcd StatefulSet of sc4 exists" 600 K -n tenant-sc4 get sts/sc4-etcd || true
a4_new() { local s; s="$(sc_of_sts sc4)"; echo "sc4 class $s; sc1 class $(sc_of_sts sc1)"; [ "$s" = standard ] && [ "$(sc_of_sts sc1)" = second ]; }
assert A4_TWO_CLASSES "sc4 has standard and sc1 has second" a4_new

log "C. MongoDB: the operator's own volume defaults and the list this chart writes (operator mongodb-operator 0.2.0)"
must H install mongodb-operator "$ocirepo/mongodb-operator" --version 0.2.0 -n mgns --wait --timeout 8m
K -n mgns get deploy -o wide | cut -c1-300
K -n mgns create secret generic mg-pw --from-literal=password=not-a-credential-test-only >/dev/null
# the list this chart writes, taken from the rendered child installer values of sc1 (class second)
K -n tenant-sc1 get vclusters.composition.krateo.io sc1 -o json | jq -r '.spec.experimental.deploy.vcluster.helm[0].values' | python3 -I -c '
import sys, json, yaml
v = yaml.safe_load(sys.stdin.read())
def find(o):
    if isinstance(o, dict):
        for k, x in o.items():
            if k == "volumeClaimTemplates": return x
            r = find(x)
            if r is not None: return r
    elif isinstance(o, list):
        for x in o:
            r = find(x)
            if r is not None: return r
print(json.dumps(find(v)))' >"$work/chart-vct.json"
echo "list the chart writes: $(cat "$work/chart-vct.json")"
mk_mg() { # mk_mg <name> <volumeClaimTemplates json or null>
  python3 -I -c '
import sys, json
name, vct = sys.argv[1], json.loads(sys.argv[2])
spec = {"members": 1, "type": "ReplicaSet", "version": "8.0.0", "security": {"authentication": {"modes": ["SCRAM"]}},
        "users": [{"name": "u", "db": "admin", "passwordSecretRef": {"name": "mg-pw"}, "scramCredentialsSecretName": name + "-scram",
                   "roles": [{"name": "root", "db": "admin"}]}]}
if vct: spec["statefulSet"] = {"spec": {"volumeClaimTemplates": vct}}
print(json.dumps({"apiVersion": "mongodbcommunity.mongodb.com/v1", "kind": "MongoDBCommunity", "metadata": {"name": name, "namespace": "mgns"}, "spec": spec}))' "$1" "$2" | K apply -f - >/dev/null
}
mk_mg mg-plain null
mk_mg mg-chart "$(cat "$work/chart-vct.json")"
both_sts() { K -n mgns get sts/mg-plain sts/mg-chart >/dev/null; }
poll "the operator created both StatefulSets" 600 both_sts || true
vct_of() { K -n mgns get "sts/$1" -o json | jq -c '[.spec.volumeClaimTemplates[] | {name: .metadata.name, size: .spec.resources.requests.storage, modes: .spec.accessModes, class: (.spec.storageClassName // null)}] | sort_by(.name)'; }
c_defaults() { local v; v="$(vct_of mg-plain)"; echo "operator defaults: $v"
  [ "$(jq -c 'map(select(.name == "data-volume") | {size, modes}) | .[0]' <<<"$v")" = '{"size":"10G","modes":["ReadWriteOnce"]}' ] && [ "$(jq -c 'map(select(.name == "logs-volume") | {size, modes}) | .[0]' <<<"$v")" = '{"size":"2G","modes":["ReadWriteOnce"]}' ] && [ "$(jq 'length' <<<"$v")" = 2 ]; }
c_chart() { local a b; a="$(vct_of mg-plain | jq -c 'map({name, size, modes})')"; b="$(vct_of mg-chart)"; echo "plain: $a"; echo "chart: $b"
  [ "$(jq -c 'map({name, size, modes})' <<<"$b")" = "$a" ] && [ "$(jq -r 'map(.class) | unique | join(",")' <<<"$b")" = second ]; }
c_control() { [ "$(vct_of mg-plain | jq -r 'map(.class) | unique | join(",")')" != second ]; }
assert C_DEFAULTS "the operator's StatefulSet without a list has data-volume 10G and logs-volume 2G, ReadWriteOnce" c_defaults
assert C_CHART_LIST "the list this chart writes gives the same names, sizes and access modes, with the class second" c_chart
assert C_CONTROL "planted control: the operator's own default list names no class" c_control

log "verdict"
rc=0; for i in "${ids[@]}"; do echo "  ${R[$i]}  $i"; [ "${R[$i]}" = PASS ] || rc=1; done
[ "$rc" = 0 ] && echo "STORAGE CLASS CHECKS PASSED" || echo "STORAGE CLASS CHECKS FAILED: see the evidence above"
exit "$rc"
