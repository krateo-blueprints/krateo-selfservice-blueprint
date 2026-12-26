#!/usr/bin/env bash
# Proof for "several tenants inside one customer platform": the NETWORK between two tenants of the same child.
#
# A child is a vcluster; ALL its pods, platform and tenants, run in ONE host namespace. The host's tenant-isolation NetworkPolicy
# (templates/networkpolicy.yaml) selects them. This script measures, on a REAL vcluster (loft chart 0.37.9) with an enforcing CNI
# (Cilium), whether alice's pod (virtual namespace tenant-alice) reaches bob's pod (tenant-bob), under THREE host configurations:
#   none     no NetworkPolicy at all (the control: the path and the pods work)
#   legacy   the chart rendered with the CI stand-in profile: ingress-only form (tenantIsolation.podCIDRs empty)
#   full     the chart rendered with a platform key tenant-isolation that sets podCIDRs etc., the form a customer platform on OVH gets (key shape read there: enabled, podCIDRs, serviceCIDRs, nodeCIDRs, empty apiServerCIDRs/dnsCIDRs, internetEgressTCPPorts [443], nodeResolverCIDRs, apiServerEgress port, apiServerPorts [6443]) (ingress AND egress, plus the API-server rule). The CIDRs here are THIS kind cluster's, not a customer's.
# The result is a table: form, alice -> bob (by pod IP, by service name), alice -> own pod, outside -> alice, each with the number of attempts.
#
#   usage: kind-child-tenancy-network.sh before  measure the chart as it is; fails only if a CONTROL fails (the alice -> bob cells are results)
#
# On a throw-away kind cluster created and deleted inside this script. Made-up people only (alice, bob); no sign-ins, no credentials leave
# the machine. Needs kind, kubectl, helm, docker, jq. Env: KIND_NODE_IMAGE (default mirror.gcr.io/kindest/node pinned by digest).
set -uo pipefail
mode="${1:-before}"
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
VC=0.37.9
work="$(mktemp -d)"; kc="$work/host.kubeconfig"; vkc="$work/child.kubeconfig"
fails=0; T0=$(date +%s); TABLE=""
pass() { echo "PASS  [$(( $(date +%s) - T0 ))s] $*"; }
fail() { echo "FAIL  [$(( $(date +%s) - T0 ))s] $*"; fails=$((fails+1)); }
result() { echo "RESULT  [$(( $(date +%s) - T0 ))s] $*"; }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
step() { echo; echo "== $* =="; }
cleanup() { pkill -P "${pfpid:-0}" >/dev/null 2>&1; kill "${pfpid:-0}" >/dev/null 2>&1 || true; pkill -f "port-forward svc/up 18443" >/dev/null 2>&1 || true; kind delete cluster --name tenancy-net --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" "$@"; }
H() { helm --kubeconfig "$kc" "$@"; }
# V: kubectl into the child. The port-forward to the child's API can drop; a call is retried only while the child's API does not answer.
V() { local i rc; for i in 1 2 3 4 5 6 7 8 9 10; do kubectl --kubeconfig "$vkc" "$@" && return 0; rc=$?; kubectl --kubeconfig "$vkc" get --raw /readyz >/dev/null 2>&1 && return $rc; sleep 2; done; return 1; }
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }

step "0. kind without a CNI"
cat > "$work/kind.yaml" <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
networking:
  disableDefaultCNI: true
  podSubnet: 10.244.0.0/16
  serviceSubnet: 10.96.0.0/16
nodes:
  - role: control-plane
  - role: worker
EOF
kind create cluster --name tenancy-net --kubeconfig "$kc" --image "$node_image" --config "$work/kind.yaml" >/dev/null 2>&1 || { fail "kind create"; exit 1; }

step "0b. FIRST, before Cilium and vcluster: the chart's own host policy must render, in both forms"
# the chart reads the platform profile and ConfigMap with `lookup`: give the cluster the CI stand-ins, as kind-child-tenancy.sh does
for f in "$root"/chart/ci/crds/*.yaml; do K apply --server-side --force-conflicts -f "$f" >/dev/null 2>&1; done
K wait --for=condition=Established crd --all --timeout=120s >/dev/null 2>&1
K create namespace tenant-up >/dev/null 2>&1; K create namespace krateo-system >/dev/null 2>&1; K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null 2>&1
# the CI stand-in default StorageClass exists only so the render can read it: it would take the child's volume, so it goes at once
K delete storageclass zzz-ci-default --ignore-not-found >/dev/null 2>&1
cp -R "$root/chart" "$work/chart"; find "$work/chart" -name Chart.yaml -exec sed -i.bak "s/CHART_VERSION/0.0.0-ci/" {} +; find "$work/chart" -name "*.bak" -delete
render() { # render <out>: the chart's networkpolicy.yaml against this cluster's stand-ins (a real lookup)
  K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null 2>&1
  helm --kubeconfig "$kc" template up "$work/chart" --dry-run=server -n tenant-up -f "$work/chart/ci/render-values.yaml" --set instanceName=up --set datastore=sqlite \
    -s templates/networkpolicy.yaml > "$1" 2> "$1.err"; local rc=$?
  K delete storageclass zzz-ci-default --ignore-not-found >/dev/null 2>&1
  [ "$rc" = 0 ] && [ -s "$1" ] && grep -q '^kind: NetworkPolicy' "$1"
}
render "$work/np-legacy.yaml" && pass "legacy form renders: $(grep -c '^kind: NetworkPolicy' "$work/np-legacy.yaml") policy object(s)" || { head -20 "$work/np-legacy.yaml.err"; fail "legacy form does not render: nothing is measured"; exit 1; }
# the platform key that carries a customer platform's isolation addresses (selfservice-krateo.applyPlatform: tenant-isolation, a JSON object)
TI='{"enabled":true,"podCIDRs":["10.244.0.0/16"],"serviceCIDRs":["10.96.0.0/16"],"nodeCIDRs":["172.18.0.0/16"],"apiServerCIDRs":[],"dnsCIDRs":[],"internetEgressTCPPorts":[443],"nodeResolverCIDRs":["127.0.0.11/32"],"apiServerEgress":"port","apiServerPorts":[6443]}'
K -n krateo-system patch configmap selfservice-platform --type merge -p "$(jq -nc --arg ti "$TI" '{data:{"tenant-isolation":$ti}}')" >/dev/null 2>&1
render "$work/np-full.yaml" && pass "full form renders: $(grep -c '^kind: NetworkPolicy' "$work/np-full.yaml") policy object(s): $(grep -A3 '^kind: NetworkPolicy' "$work/np-full.yaml" | grep -o 'name: .*' | tr '\n' ' ')" || { head -20 "$work/np-full.yaml.err"; fail "full form does not render: nothing is measured"; exit 1; }
grep -q "Egress" "$work/np-full.yaml" && pass "control: the full form has an egress half, the legacy form does not ($(grep -c 'Egress' "$work/np-legacy.yaml") mentions)" || { fail "the second render is not the full form: the platform key did not take"; exit 1; }

step "0c. Cilium (it enforces NetworkPolicy)"
H upgrade --install cilium cilium --repo https://helm.cilium.io --version 1.16.5 -n kube-system \
  --set ipam.mode=kubernetes --set operator.replicas=1 --set image.pullPolicy=IfNotPresent --wait --timeout 8m > "$work/cilium.log" 2>&1 \
  && pass "cilium installed" || { fail "cilium install"; tail -15 "$work/cilium.log"; exit 1; }
waitFor 300 K wait --for=condition=Ready node --all --timeout=5s || { fail "nodes not Ready"; exit 1; }

step "1. a real vcluster $VC in the host namespace tenant-up (the customer's platform)"
K create namespace other-customer >/dev/null 2>&1
cat > "$work/vc.yaml" <<EOF
controlPlane:
  backingStore:
    database:
      embedded:
        enabled: true
  statefulSet:
    resources:
      requests: {cpu: 100m, memory: 256Mi}
sync:
  toHost:
    networkPolicies:
      enabled: ${SYNC_NP:-false}
policies:
  networkPolicy:
    enabled: false
EOF
H upgrade --install up vcluster --repo https://charts.loft.sh --version "$VC" -n tenant-up -f "$work/vc.yaml" --wait --timeout 8m > "$work/vc.log" 2>&1 \
  && pass "vcluster $VC installed" || { fail "vcluster install"; tail -15 "$work/vc.log"; exit 1; }
waitFor 300 sh -c "kubectl --kubeconfig '$kc' -n tenant-up get secret vc-up >/dev/null" || { fail "no vcluster kubeconfig"; exit 1; }
# a port-forward ends when its connection drops: keep it alive, one try a second
( while true; do kubectl --kubeconfig "$kc" -n tenant-up port-forward svc/up 18443:443 >/dev/null 2>&1; sleep 1; done ) & pfpid=$!
sleep 3
K -n tenant-up get secret vc-up -o jsonpath='{.data.config}' | base64 -d | sed -e '/certificate-authority-data/d' -e 's#server: .*#server: https://127.0.0.1:18443\n    insecure-skip-tls-verify: true#' > "$vkc"
waitFor 180 V get ns || { fail "the child's API does not answer"; exit 1; }
pass "the child answers"
# the dry check the script asks of itself: kill the port-forward on purpose, the next call must still come through
pkill -f "port-forward svc/up 18443" >/dev/null 2>&1; sleep 1
V get ns >/dev/null 2>&1 && pass "control: a call after the port-forward was killed on purpose still comes through" || fail "control: the call after a killed port-forward failed"

step "2. two tenants of the same child, one pod each, plus a pod of ANOTHER customer"
for t in alice bob; do V create namespace "tenant-$t" >/dev/null; done
web() { V -n "$1" run web --image=docker.io/library/busybox:1.36 --restart=Never --port=8080 -- sh -c 'echo hello-from-$HOSTNAME > /tmp/index.html && httpd -f -p 8080 -h /tmp' >/dev/null; }
web tenant-alice; web tenant-bob
K -n other-customer run web --image=docker.io/library/busybox:1.36 --restart=Never --port=8080 -- sh -c 'echo other > /tmp/index.html && httpd -f -p 8080 -h /tmp' >/dev/null
for t in alice bob; do waitFor 240 sh -c "[ \"\$(kubectl --kubeconfig '$vkc' -n tenant-$t get pod web -o jsonpath='{.status.phase}')\" = Running ]" && pass "tenant-$t pod Running" || fail "tenant-$t pod not Running"; done
waitFor 120 sh -c "[ \"\$(kubectl --kubeconfig '$kc' -n other-customer get pod web -o jsonpath='{.status.phase}')\" = Running ]" || fail "other customer's pod not Running"
V -n tenant-bob expose pod web --port=8080 >/dev/null 2>&1
sleep 15
AIP=$(V -n tenant-alice get pod web -o jsonpath='{.status.podIP}'); BIP=$(V -n tenant-bob get pod web -o jsonpath='{.status.podIP}'); OIP=$(K -n other-customer get pod web -o jsonpath='{.status.podIP}')
SVC="http://web.tenant-bob.svc.cluster.local:8080/"
echo "   alice $AIP, bob $BIP, other customer $OIP, bob's service web.tenant-bob (virtual IP $(V -n tenant-bob get svc web -o jsonpath='{.spec.clusterIP}'))"

# ---- probes: the tool's own words, classified: reached | timeout | connection-refused | name-not-found | other:<words>
cls() { case "$1" in
    *hello-from-*|*other*) echo reached;;
    *"bad address"*|*"Name does not resolve"*|*"Temporary failure"*) echo name-not-found;;
    *"timed out"*) echo timeout;;
    *"Connection refused"*) echo connection-refused;;
    *) echo "other:$(echo "$1" | cut -c1-100)";; esac; }
pv() { cls "$(V -n "tenant-$1" exec web -- sh -c "wget -O- -T 4 $2 2>&1" 2>&1 | tr '\n' ' ')"; }          # pv <caller virtual ns> <url>
ph() { cls "$(K -n other-customer exec web -- sh -c "wget -O- -T 4 $1 2>&1" 2>&1 | tr '\n' ' ')"; }      # ph <url>, caller = another customer
# up to 6 tries 3 s apart; prints "<result>@<attempts>"
try() { local r i; for i in 1 2 3 4 5 6; do r=$("$@"); [ "$r" = reached ] && break; sleep 3; done; echo "$r@$i"; }
res() { echo "${1%@*}"; }

# what Cilium drops, with its reason, during every measurement below
CILPOD=$(K -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName="$(K -n tenant-up get pod -o jsonpath='{.items[0].spec.nodeName}')" -o name | head -1)
K -n kube-system exec "$CILPOD" -- timeout 900 cilium-dbg monitor --type drop > "$work/drops.txt" 2>&1 &
dpid=$!

measure() { # measure <form>
  local f=$1 a b c d e
  a=$(try pv alice "http://$BIP:8080/"); b=$(try pv alice "$SVC"); c=$(try pv alice "http://$AIP:8080/"); d=$(try ph "http://$AIP:8080/"); e=$(try pv bob "http://$AIP:8080/")
  TABLE="$TABLE
$(printf '%-8s | %-26s | %-26s | %-18s | %-22s | %-22s' "$f" "$a" "$b" "$c" "$d" "$e")"
  echo "   $f: alice->bob IP $a; alice->bob svc $b; alice->own $c; outside->alice $d; bob->alice IP $e"
  M_AB=$(res "$a"); M_ABS=$(res "$b"); M_OWN=$(res "$c"); M_OUT=$(res "$d")
}
setpol() { # setpol <file|none>
  K -n tenant-up delete networkpolicy --all >/dev/null 2>&1
  [ "$1" = none ] || K apply -f "$1" >/dev/null 2>&1
  sleep 10
  echo "   host policies now: $(K -n tenant-up get networkpolicy -o name 2>/dev/null | tr '\n' ' ')"
}

step "3. none: no host policy (control: the path, the pods and the child's DNS work)"
setpol none; measure none
expect "$M_OWN" reached "none: alice's pod answers itself by pod IP (the pod listens)"
expect "$M_AB" reached "none: alice reaches bob by pod IP when nothing is in the way"
expect "$M_ABS" reached "none: alice reaches bob by service name (DNS and service work)"
expect "$M_OUT" reached "none: a pod of another customer reaches alice when nothing is in the way"

step "4. legacy: the chart's ingress-only form"
setpol "$work/np-legacy.yaml"; measure legacy
expect "$M_OWN" reached "legacy: alice's pod still answers itself"
expect "$M_OUT" refused "legacy: a pod of ANOTHER customer is refused (Cilium enforces the chart's policy)" || true
[ "$M_AB" = reached ] && result "legacy: alice reaches bob by pod IP" || result "legacy: alice does not reach bob by pod IP ($M_AB)"
[ "$M_ABS" = reached ] && result "legacy: alice reaches bob by service name" || result "legacy: alice does not reach bob by service name ($M_ABS)"

step "5. full: the chart's form with a platform key tenant-isolation (ingress, egress, API-server rule)"
setpol "$work/np-full.yaml"; measure full
expect "$M_OWN" reached "full: alice's pod still answers itself"
[ "$M_OUT" != reached ] && pass "full: a pod of ANOTHER customer is refused ($M_OUT)" || fail "full: a pod of another customer reaches alice"
[ "$M_AB" = reached ] && result "full: alice reaches bob by pod IP" || result "full: alice does not reach bob by pod IP ($M_AB)"
[ "$M_ABS" = reached ] && result "full: alice reaches bob by service name" || result "full: alice does not reach bob by service name ($M_ABS)"
K -n tenant-up get pods >/dev/null 2>&1; V get pods -A >/dev/null 2>&1 && pass "full: the child's API still answers under the full form" || fail "full: the child's API does not answer under the full form"

kill $dpid >/dev/null 2>&1
step "6. evidence"
echo "TABLE  form     | alice->bob by pod IP       | alice->bob by service name | alice->own pod     | outside->alice         | bob->alice by pod IP"
echo "$TABLE" | sed 's/^/TABLE  /' | sed '/^TABLE  $/d'
echo "   what Cilium dropped (monitor --type drop), most frequent first:"; grep -E "drop|Policy|denied" "$work/drops.txt" | grep -v "RouterSolicitation" | cut -c1-230 | sort | uniq -c | sort -rn | head -15 | sed 's/^/     /'
echo "   host policy objects (legacy):"; grep -c . "$work/np-legacy.yaml" >/dev/null; jq -c . <(python3 -I -c 'import sys,yaml,json;[print(json.dumps({"name":d["metadata"]["name"],"podSelector":d["spec"].get("podSelector"),"types":d["spec"].get("policyTypes"),"ingress":d["spec"].get("ingress"),"egressRules":len(d["spec"].get("egress") or [])})) for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind")=="NetworkPolicy"]' "$work/np-legacy.yaml") 2>&1 | cut -c1-600 | sed 's/^/     /'
echo "   host policy objects (full):"; python3 -I -c 'import sys,yaml,json;[print(json.dumps({"name":d["metadata"]["name"],"podSelector":d["spec"].get("podSelector"),"types":d["spec"].get("policyTypes"),"ingress":d["spec"].get("ingress"),"egressRules":len(d["spec"].get("egress") or [])})) for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind")=="NetworkPolicy"]' "$work/np-full.yaml" 2>&1 | cut -c1-600 | sed 's/^/     /'
echo "   pods and their host labels:"; K -n tenant-up get pods -L vcluster.loft.sh/namespace,vcluster.loft.sh/managed-by -o wide 2>&1 | sed 's/^/     /'
echo "   Cilium's view (policy enforcement per endpoint):"; K -n kube-system exec "$CILPOD" -- cilium-dbg endpoint list 2>&1 | cut -c1-170 | head -14 | sed 's/^/     /'

echo; [ "$fails" = 0 ] && echo "ALL CONTROLS PASSED (the alice -> bob cells are results, see the table)" || echo "$fails FAILED"
exit $([ "$fails" = 0 ] && echo 0 || echo 1)
