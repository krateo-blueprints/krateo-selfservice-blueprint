#!/usr/bin/env bash
# Live proof of the trusted-tenant node path of the child vcluster (chart/templates/vcluster.yaml, "Trusted tenants see their OWN pool's
# real nodes"), on a throw-away multi-node kind cluster (1 control plane + 2 workers) with a REAL vcluster 0.36.0. Run by
# .github/workflows/trusted-tenant-nodes-kind.yaml. The cluster's life is inside this script (create, test, delete by exact name, trap).
#
# What is real: the Vcluster CR spec of BOTH children is rendered by THIS chart with `helm template --dry-run=server`, so the chart's own
# lookups (tenant-trust designation, labelled pool node, the tenant-placement policies) decide privileged vs baseline; nothing is
# hand-written. The admission policies are the tenant-placement chart installed as-is. Same trimming as hack/kind-credit-fromhost.sh
# (nested installer, control-plane requests, etcd sidecar, step-up volume dropped; `sync` untouched).
# Not real: the OpenStack labels are put on the worker by hand (an admin does that at pool creation); the "non-root lister" is a
# namespaced ServiceAccount in the child, because the SA the child's core-provider/chart-inspector uses is not identifiable from this repo.
#
# The children are read through probe pods in their host namespaces that mount the vcluster's own kubeconfig Secret as a volume; this
# script never reads that Secret and never writes a kubeconfig of a child to disk. Every assertion prints PASS or FAIL; the script fails
# on the first FAIL and, at the end, if fewer than the expected number of assertions ran (no pass-on-absence).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-kindest/node:v1.36.4}"
# THE label set worker A (the trusted pool) carries besides the pool label; EVERY one must reach the trusted child. One line to extend.
WORKER_A_LABELS="${WORKER_A_LABELS:-openstack-network-node=enabled openvswitch=enabled openstack-control-plane=enabled}"
EXPECTED_MIN_ASSERTIONS=24
cluster="trusted-nodes-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
tns=tenant-trusted; tname=tc      # trusted tenant: host namespace, vcluster name
nns=tenant-normal;  nname=nc      # normal tenant
decoy=other-ns
npass=0
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
pass() { npass=$((npass+1)); echo "PASS: $1"; }
die() { echo "FAIL: $1"
  for n in "$tns" "$nns"; do echo "--- host $n"; K -n "$n" get pods -o wide 2>&1 | head -20; K -n "$n" get events 2>&1 | tail -12; done
  K get nodes --show-labels 2>&1 | head; exit 1; }
# the children, through their probe pods (host-side exec; the kubeconfig stays in the pod's volume)
CT() { K -n "$tns" exec -i probe -- kubectl --kubeconfig /kc/config --server "https://$tname.$tns:443" "$@"; }
CN() { K -n "$nns" exec -i probe -- kubectl --kubeconfig /kc/config --server "https://$nname.$nns:443" "$@"; }
# value of one label on one node, as the child reports it
lbl() { python3 -I -c 'import json,sys; print(json.load(sys.stdin)["metadata"]["labels"].get(sys.argv[1],"<absent>"))' "$1"; }

docker pull -q "$node_image" >/dev/null
cat > "$work/kind.yaml" <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
  - role: worker
  - role: worker
YAML
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --config "$work/kind.yaml" --wait 180s
for f in "$root"/chart/ci/crds/*.yaml; do K apply -f "$f" >/dev/null; done
K wait --for=condition=Established crd --all --timeout=120s >/dev/null
K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null
K create namespace "$tns" >/dev/null; K create namespace "$nns" >/dev/null

echo "STEP 1: label the workers"
mapfile -t workers < <(K get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort)
[ "${#workers[@]}" = 2 ] || die "expected 2 workers, got ${#workers[@]}"
A="${workers[0]}"; B="${workers[1]}"
# shellcheck disable=SC2086
K label node "$A" "krateo.io/trusted-tenant=$tns" $WORKER_A_LABELS >/dev/null
K taint node "$A" "krateo.io/trusted-tenant=$tns:NoSchedule" >/dev/null
K label node "$B" "krateo.io/trusted-tenant=$decoy" >/dev/null   # same-shaped decoy: only the VALUE differs from the trusted pool's
echo "worker A (trusted pool): $A  labels: krateo.io/trusted-tenant=$tns $WORKER_A_LABELS"
echo "worker B (decoy):        $B  labels: krateo.io/trusted-tenant=$decoy"

echo "STEP 2: designate the tenant and install the tenant-placement policies"
K create namespace krateo-system >/dev/null 2>&1 || true
K -n krateo-system create configmap tenant-trust --from-literal="$tns=" >/dev/null
cp -R "$root/tenant-placement" "$work/tenant-placement"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/tenant-placement/Chart.yaml"
H install tenant-placement "$work/tenant-placement" -n krateo-system >/dev/null || die "tenant-placement did not install (MutatingAdmissionPolicy not served?)"
ok=""
for i in $(seq 1 60); do
  sel="$(K -n "$tns" run polltest --image=registry.k8s.io/pause:3.10 --dry-run=server -o jsonpath='{.spec.nodeSelector}' 2>/dev/null || true)"
  case "$sel" in *"$tns"*) ok=1; break;; esac; sleep 2
done
[ -n "$ok" ] || die "the pin MutatingAdmissionPolicy never mutated a pod in $tns (nodeSelector='$sel')"
pass "tenant-placement is live: a pod created in $tns is pinned (nodeSelector=$sel)"

render() { # <ns> <name> <out-values>
  local ns=$1 name=$2 out=$3
  cp -R "$root/chart" "$work/chart-$name"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart-$name/Chart.yaml"
  H template "$name" "$work/chart-$name" --dry-run=server -n "$ns" -f "$root/chart/ci/render-values.yaml" --set instanceName="$name" -s templates/vcluster.yaml > "$work/$name-cr.yaml"
  python3 -I - "$work/$name-cr.yaml" "$out" <<'PY'
import sys, yaml, json
d = [x for x in yaml.safe_load_all(open(sys.argv[1])) if x and x.get("kind") == "Vcluster"][0]
spec = d["spec"]
print("RENDERED podSecurityStandard=%s fromHost.nodes=%s" % (spec["policies"]["podSecurityStandard"], json.dumps(spec["sync"]["fromHost"]["nodes"], sort_keys=True)))
spec.get("experimental", {}).pop("deploy", None)
cp = spec.setdefault("controlPlane", {})
cp.get("statefulSet", {}).pop("resources", None)
cp.setdefault("backingStore", {}).setdefault("etcd", {}).setdefault("deploy", {})["enabled"] = False
api = cp.get("distro", {}).get("k8s", {}).get("apiServer", {})
api["extraArgs"] = [a for a in api.get("extraArgs", []) if "authentication-config" not in a]
per = cp.get("statefulSet", {}).get("persistence", {})
per.pop("addVolumes", None); per.pop("addVolumeMounts", None)
spec.pop("sleep", None)
yaml.safe_dump(spec, open(sys.argv[2], "w"))
PY
}

echo "STEP 3: render both children from this chart"
render "$tns" "$tname" "$work/tvalues.yaml" | tee "$work/t.render"
grep -q "RENDERED podSecurityStandard=privileged " "$work/t.render" || die "trusted tenant did not render privileged"
grep -q "\"all\": false" "$work/t.render" && grep -q "\"krateo.io/trusted-tenant\": \"$tns\"" "$work/t.render" && grep -q '"enabled": true' "$work/t.render" || die "trusted tenant's fromHost.nodes block is not the pool selector"
pass "trusted tenant renders podSecurityStandard=privileged with fromHost.nodes {enabled, all:false, labels krateo.io/trusted-tenant=$tns}"
render "$nns" "$nname" "$work/nvalues.yaml" | tee "$work/n.render"
grep -q "RENDERED podSecurityStandard=baseline " "$work/n.render" || die "normal tenant did not render baseline"
grep -q 'fromHost.nodes={"enabled": false}' "$work/n.render" || die "normal tenant's nodes block is not fake (enabled:false)"
pass "normal tenant renders podSecurityStandard=baseline with fromHost.nodes {enabled:false} (fake nodes)"

echo "STEP 3b: fail closed, and the host boundary itself"
# (2) negative control: with the tenant-trust key removed the SAME chart must render baseline + fake nodes for the SAME namespace
K -n krateo-system patch configmap tenant-trust --type json -p "[{\"op\":\"remove\",\"path\":\"/data/$tns\"}]" >/dev/null 2>&1 || K -n krateo-system create configmap tenant-trust --from-literal="x=" --dry-run=client -o yaml | K replace -f - >/dev/null
render "$tns" tcneg "$work/negvalues.yaml" | tee "$work/neg.render"
K -n krateo-system create configmap tenant-trust --from-literal="$tns=" --dry-run=client -o yaml | K replace -f - >/dev/null   # restore the designation
grep -q "RENDERED podSecurityStandard=baseline " "$work/neg.render" || die "negative control: without the tenant-trust key the render is not baseline"
grep -q 'fromHost.nodes={"enabled": false}' "$work/neg.render" || die "negative control: without the tenant-trust key the nodes are not fake"
pass "negative control: pool node and policies present but $tns NOT in tenant-trust -> baseline + fake nodes (fail closed)"
# (3) a normal tenant's pod tolerating the pool taint is refused by the guard
out="$(K -n "$nns" run tolerator --image=registry.k8s.io/pause:3.10 --dry-run=server --overrides='{"spec":{"tolerations":[{"key":"krateo.io/trusted-tenant","operator":"Equal","value":"'"$tns"'","effect":"NoSchedule"}]}}' 2>&1 || true)"
echo "guard answer: $out"
echo "$out" | grep -q "may tolerate only their own node pool" || die "a pod in $nns tolerating $tns's pool taint was NOT refused by the guard: [$out]"
pass "a normal tenant's pod tolerating the trusted pool's taint is REFUSED by the guard: $(echo "$out" | head -1 | cut -c1-300)"
# (4) a trusted tenant's pod asking for another node gets its nodeSelector overwritten to the pool
sel="$(K -n "$tns" run mover --image=registry.k8s.io/pause:3.10 --dry-run=server -o jsonpath='{.spec.nodeSelector}' --overrides='{"spec":{"nodeSelector":{"kubernetes.io/hostname":"'"$B"'"}}}')"
echo "nodeSelector after admission (asked for $B): $sel"
[ "$sel" = "{\"krateo.io/trusted-tenant\":\"$tns\"}" ] || die "the pod's nodeSelector was not overwritten to the pool: [$sel]"
pass "a trusted tenant's pod asking for node $B gets nodeSelector overwritten to exactly {krateo.io/trusted-tenant: $tns}"

echo "STEP 4: install both vclusters (vcluster 0.36.0)"
# the render gate's stand-in default StorageClass (no provisioner) is only needed by the renders above; kind's own `standard` provisions volumes
K delete storageclass zzz-ci-default --ignore-not-found >/dev/null
for t in "$tns:$tname:tvalues" "$nns:$nname:nvalues"; do IFS=: read -r ns name vf <<<"$t"
  H install "$name" vcluster --repo https://charts.loft.sh --version 0.36.0 -n "$ns" -f "$work/$vf.yaml" --wait --timeout 6m || die "vcluster $name did not install"
  K -n "$ns" wait --for=condition=Ready "pod/$name-0" --timeout=300s >/dev/null || die "vcluster pod $name-0 not ready"
  K -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: probe}
spec:
  containers:
    - name: kubectl
      image: alpine/k8s:1.36.5
      command: [sleep, "3600"]
      volumeMounts: [{name: kc, mountPath: /kc, readOnly: true}]
  volumes:
    - name: kc
      secret: {secretName: "vc-$name", items: [{key: config, path: config}]}
YAML
  K -n "$ns" wait --for=condition=Ready pod/probe --timeout=240s >/dev/null || die "probe pod in $ns not ready"
done
for i in $(seq 1 60); do CT get ns >/dev/null 2>&1 && CN get ns >/dev/null 2>&1 && break; sleep 3; done
CT get ns >/dev/null 2>&1 || die "trusted child API did not answer"
CN get ns >/dev/null 2>&1 || die "normal child API did not answer"
pass "both children are up and answer"
[ "$(K -n "$tns" get pod "$tname-0" -o jsonpath='{.spec.nodeName}')" = "$A" ] || die "trusted control plane is not on worker A"
pass "the trusted child's control-plane pod runs on worker A ($A), pinned by the host policy"

echo "STEP 5: nodes seen inside the TRUSTED child"
got=""
for i in $(seq 1 60); do got="$(CT get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | sort | tr '\n' ' ')"; [ "$got" = "$A " ] && break; sleep 3; done
echo "trusted child nodes: [$got]"
[ "$got" = "$A " ] || die "trusted child must list EXACTLY worker A ($A), got [$got]"
pass "trusted child lists exactly worker A: [$got]"
for n in $got; do [ "$n" != "$B" ] || die "decoy node $B visible in trusted child"; done
pass "decoy worker B ($B, label krateo.io/trusted-tenant=$decoy) is absent from the trusted child"
if CT get nodes -l "krateo.io/trusted-tenant=$decoy" -o name | grep -q .; then die "a node labelled $decoy is visible in the trusted child"; fi
pass "no node labelled krateo.io/trusted-tenant=$decoy is visible in the trusted child"
echo "trusted child node labels: $(CT get node "$A" -o jsonpath='{.metadata.labels}')"
for kv in "krateo.io/trusted-tenant=$tns" $WORKER_A_LABELS; do
  k="${kv%%=*}"; v="${kv#*=}"
  got_v="$(CT get node "$A" -o json | lbl "$k")"
  [ "$got_v" = "$v" ] || die "label $k on $A in the trusted child is '$got_v', want '$v'"
  pass "label $kv reached the trusted child on $A"
done

echo "STEP 6: nodes seen inside the NORMAL child"
# a fake node exists only once a pod is scheduled; run a baseline pod first
CN apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: plain, namespace: default}
spec:
  containers: [{name: c, image: "registry.k8s.io/pause:3.10"}]
YAML
CN -n default wait --for=condition=Ready pod/plain --timeout=240s >/dev/null || die "baseline pod in the normal child did not run"
pass "a baseline pod runs in the normal child"
nn="$(CN get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort | tr '\n' ' ')"
echo "normal child nodes: [$nn]"
[ -n "$nn" ] || die "normal child lists no nodes at all"
pass "normal child lists node(s): [$nn]"
nlabels="$(CN get nodes -o jsonpath='{.items[*].metadata.labels}')"
echo "normal child node labels: $nlabels"
for kv in "krateo.io/trusted-tenant" $WORKER_A_LABELS; do
  k="${kv%%=*}"
  case "$nlabels" in *"\"$k\""*) die "label key $k is visible on a node in the normal child";; esac
  pass "label key $k is NOT visible on any node in the normal child"
done
for n in $nn; do [ "$n" != "$A" ] || die "worker A ($A, the trusted pool) is visible in the normal child"; done   # exact match: "$A" is a prefix of "$B"
pass "the trusted pool's worker A ($A) is not among the normal child's nodes"

echo "STEP 7: privileged pod, TRUSTED child"
priv() { cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: privpod, namespace: default}
spec:
  containers:
    - name: c
      image: registry.k8s.io/pause:3.10
      securityContext: {privileged: true}
YAML
}
priv | CT apply -f - >/dev/null
CT -n default wait --for=condition=Ready pod/privpod --timeout=240s >/dev/null || die "the privileged pod did not run in the trusted child"
pass "privileged pod is admitted and Ready in the trusted child"
hp="$(K -n "$tns" get pods -l "vcluster.loft.sh/managed-by=$tname" -o json | python3 -I -c 'import json,sys
for p in json.load(sys.stdin)["items"]:
    if p["metadata"]["name"].startswith("privpod-x-default"): print(p["spec"].get("nodeName"), p["spec"]["containers"][0]["securityContext"].get("privileged"))')"
echo "host pod (node privileged): $hp"
[ "$hp" = "$A True" ] || die "the privileged host pod is not privileged on worker A: [$hp]"
pass "the privileged pod runs on worker A on the host (node=$A privileged=True)"

echo "STEP 8: privileged pod, NORMAL child"
priv | CN apply -f - >/dev/null || die "could not create the pod object in the normal child"
sleep 45
if K -n "$nns" get pods -l "vcluster.loft.sh/managed-by=$nname" -o name | grep -q privpod-x-default; then die "the privileged pod was synced to the host in the normal tenant"; fi
pass "the privileged pod never reached the host namespace $nns"
ev="$(CN -n default get events -o json | python3 -I -c 'import json,sys
for e in json.load(sys.stdin)["items"]:
    if e.get("involvedObject",{}).get("name")=="privpod": print(e.get("reason"),"|",e.get("message"))')"
echo "normal child events for privpod: $ev"
echo "$ev" | grep -qi -E "privileged|violat|forbidden|security" || die "no refusal event for the privileged pod in the normal child: [$ev]"
pass "the privileged pod is REFUSED in the normal child: $(echo "$ev" | head -1)"
[ "$(CN -n default get pod privpod -o jsonpath='{.status.phase}')" = "Pending" ] || die "the refused pod is not Pending"
pass "the refused pod stays Pending in the normal child"

echo "STEP 9: a non-root lister in the trusted child can list nodes"
CT apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Namespace
metadata: {name: lister-ns}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: lister, namespace: lister-ns}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: node-lister}
rules: [{apiGroups: [""], resources: [nodes], verbs: [get, list, watch]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: node-lister}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: node-lister}
subjects: [{kind: ServiceAccount, name: lister, namespace: lister-ns}]
YAML
as="system:serviceaccount:lister-ns:lister"
ln="$(CT --as "$as" get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort | tr '\n' ' ')"
echo "lister sees: [$ln]"
[ "$ln" = "$A " ] || die "the namespaced lister ServiceAccount (not cluster-admin) must list exactly worker A, got [$ln]"
pass "a non-root namespaced ServiceAccount ($as) lists exactly worker A"
[ "$(CT --as "$as" auth can-i create pods -A)" = "no" ] || die "the lister is not unprivileged"
pass "the lister is non-root (cannot create pods)"

echo "assertions run: $npass"
[ "$npass" -ge "$EXPECTED_MIN_ASSERTIONS" ] || { echo "FAIL: only $npass assertions ran, expected at least $EXPECTED_MIN_ASSERTIONS"; exit 1; }
echo "ALL $npass ASSERTIONS PASSED"
