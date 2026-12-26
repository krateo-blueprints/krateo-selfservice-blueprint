#!/usr/bin/env bash
# The runner's TCP 443 deny list, live, on a disposable local kind cluster: Kyverno chart 3.9.2, blueprint-rollout and this chart
# from the working tree in runner.mode real (the values of ci/render-values.yaml). No runner image and no ClickHouse: what is
# proven is the generating policy and the gate, not a run.
#
#   usage: SCRATCH=<empty dir for the kubeconfig> ~/krateo/heavy.sh bash hack/kind-egress.sh
#
# Proven: the trigger policy (MutatingPolicy, mutateExisting) moves every Service event onto the anchor ConfigMap and the generating policy generates NetworkPolicy sandbox-runner-egress (the static CIDRs, then every LoadBalancer ingress IP as a /32,
# sorted); a Service created, a second address, a hostname-only ingress (not listed), a type change to ClusterIP and a delete
# all move the list; a deleted NetworkPolicy is rebuilt at the next event; a change of values reaches it; krateo-sandbox-run
# refuses a request while the NetworkPolicy is missing or lacks a live address and starts it once it is right. A planted control deletes the policy and
# shows that the same assertion then fails. NOT provable here: that a packet to a listed address is dropped. kind's default CNI
# (kindnet) enforces no NetworkPolicy; the rule is checked as an object, not as traffic.
#
# ONE script holds the whole life of the cluster: kind create, the checks, kind delete (a trap, which also verifies the cluster is
# gone). Every kubectl and helm call names --kubeconfig and --context; the default kubeconfig is never read or written. No
# Secret is read, no login is made.
set -uo pipefail
: "${SCRATCH:?an empty scratch directory for the kubeconfig}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
NAME=${NAME:-bpsbx-egress}
KC="$SCRATCH/kubeconfig"; CTX="kind-$NAME"
SBX=krateo-sandbox NP=sandbox-runner-egress
k() { kubectl --kubeconfig "$KC" --context "$CTX" "$@"; }
h() { helm --kubeconfig "$KC" --kube-context "$CTX" "$@"; }
A() { k --as=admin-a --as-group=admins "$@"; }
N=0 FAILS=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
step() { echo; echo "== $* =="; }
cleanup() {
  rc=$?
  echo; echo "== delete the cluster $NAME =="
  kind delete cluster --name "$NAME" 2>&1 | tail -2
  local clusters nodes
  clusters=$(kind get clusters 2>/dev/null); nodes=$(docker ps -a --format '{{.Names}}')
  if grep -qx "$NAME" <<<"$clusters" || grep -q "^$NAME-" <<<"$nodes"; then
    echo "FAIL  cluster $NAME still exists"; rc=1
  else echo "PASS  cluster $NAME is gone"; fi
  [ "$FAILS" = 0 ] || rc=1
  echo; echo "$N checks, $FAILS failed"
  exit "$rc"
}
trap cleanup EXIT
command -v kind >/dev/null && command -v helm >/dev/null && command -v kubectl >/dev/null || { echo "need kind, helm and kubectl"; exit 2; }
S=$(mktemp -d); export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
cp -R "$HERE" "$S/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$S/chart/Chart.yaml"
cp -R "$HERE/../blueprint-rollout" "$S/rollout"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$S/rollout/Chart.yaml"
STATIC='10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16'
sbx() { h upgrade --install blueprint-sandbox "${CHART:-$S/chart}" -n kyverno --wait -f "${CHART:-$S/chart}/ci/render-values.yaml" --set ttl=3h --set teardownSchedule="0 0 1 1 *" "$@" > "$S/sbx.log" 2>&1 || { tail -5 "$S/sbx.log"; return 1; }; }

# (The values file is the chart's OWN ci/render-values.yaml: the old defect chart's schema refuses keys it does not know, such as valuesGuard, and the
# control must fail for the original reason, the emptied annotation, not for a schema error.)
# The except list of the 0.0.0.0/0 block of the generated NetworkPolicy, one CIDR per line, in order.
excepts() { k -n $SBX get networkpolicy $NP -o jsonpath='{range .spec.egress[0].to[0].ipBlock.except[*]}{@}{"\n"}{end}' 2>/dev/null; }
excepts_is() { [ "$(excepts | tr '\n' ' ' | sed 's/ $//')" = "$1" ]; }          # excepts_is "<space separated list>"
# No helper pipes a command into grep -q: grep -q stops reading at its first hit, the writer may then die of SIGPIPE, and with pipefail
# the pipeline reports "not found" for a line that is there (and a negated test then passes although the line is there).
has_line() { [[ $'\n'"$2"$'\n' == *$'\n'"$1"$'\n'* ]]; }                          # has_line LINE TEXT: TEXT holds LINE as a whole line
has_addr() { local ex; ex=$(excepts) || return 1; has_line "$1" "$ex"; }
# settled_for IP: the annotation lists IP and the deny list has IP/32. settled_all: the same for every address in $S/expect.txt.
settled_for() { local a; a=$(ann) || return 1; [[ ",$a," == *",$1,"* ]] && has_addr "$1/32"; }
settled_all() { local ip; while read -r ip; do settled_for "$ip" || return 1; done < "$S/expect.txt"; }
# no_addr is true only if the list was read and is not empty: a failed read is not an absent address.
no_addr() { local ex; ex=$(excepts) || return 1; [ -n "$ex" ] && ! has_line "$1" "$ex"; }
# setip NAME NS IP...: set status.loadBalancer.ingress through the status subresource (kind has no cloud controller to do it)
setip() {
  local n=$1 ns=$2 ing=""; shift 2
  for ip in "$@"; do ing="$ing{\"ip\":\"$ip\"},"; done
  k -n "$ns" patch svc "$n" --subresource=status --type merge -p "{\"status\":{\"loadBalancer\":{\"ingress\":[${ing%,}]}}}" >/dev/null
}
mklb() { k create ns "$2" >/dev/null 2>&1; k -n "$2" create svc loadbalancer "$1" --tcp=443:443 >/dev/null; }
ann() { k -n $SBX get cm sandbox-runner-egress-deny -o jsonpath='{.metadata.annotations.krateo\.io/lb-addresses}' 2>/dev/null; }
trigger_ready() { [ "$(k get mutatingpolicy krateo-sandbox-runner-egress-trigger -o jsonpath='{.status.conditionStatus.ready}')" = true ]; }
policy_ready() { [ "$(k get generatingpolicy krateo-sandbox-runner-egress -o jsonpath='{.status.conditionStatus.ready}')" = true ]; }
dump() {
  echo "      --- background controller, lines about generating policies (last 25) ---"
  k -n kyverno logs -l app.kubernetes.io/component=background-controller --tail=6000 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | grep -E 'gpol|runner-egress|generat' | tail -25 | cut -c1-700 | sed 's/^/      /'
  echo "      --- admission controller, lines about the egress policy (last 15) ---"
  k -n kyverno logs -l app.kubernetes.io/component=admission-controller --tail=6000 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | grep -E 'runner-egress|gpol|updaterequest' | tail -15 | cut -c1-700 | sed 's/^/      /'
  echo "      --- the policy's webhook rules ---"
  k get validatingwebhookconfiguration,mutatingwebhookconfiguration -o json 2>&1 | python3 -c "
import json,sys
for it in json.load(sys.stdin).get('items',[]):
    for w in it.get('webhooks',[]):
        r=json.dumps(w.get('rules'))
        if 'services' in r: print('     ', it['metadata']['name'], w['name'], r[:300], 'matchConditions=', json.dumps(w.get('matchConditions'))[:1500], 'failurePolicy=', w.get('failurePolicy'))
" 2>&1 | head -8
}

policy_probe() {
  local expr=true; [ "$1" = INVALID ] && expr='object.foo(('
  cat <<YAML | k apply --dry-run=server -f - 2>&1
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata: {name: readiness-probe}
spec:
  validationActions: [Audit]
  matchConstraints: {resourceRules: [{apiGroups: [""], apiVersions: [v1], operations: [CREATE], resources: [configmaps]}]}
  validations: [{expression: "$expr", message: "probe"}]
YAML
}
kyverno_ready() {
  local d t0=$SECONDS n=0
  for d in kyverno-admission-controller kyverno-background-controller kyverno-cleanup-controller kyverno-reports-controller; do
    k -n kyverno rollout status "deployment/$d" --timeout=180s >/dev/null 2>&1 && pass "$d is rolled out" || { fail "$d did not roll out within 180s"; return 1; }
  done
  until policy_probe VALID >/dev/null; do n=$((n+1)); [ $((SECONDS-t0)) -lt 240 ] || { fail "the policy-validation webhook did not answer within 240s"; return 1; }; sleep 2; done
  pass "the policy-validation webhook answers (after $n refused probes)"
}

step "0. The cluster, Kyverno 3.9.2, blueprint-rollout, this chart in real mode"
kind create cluster --name "$NAME" --kubeconfig "$KC" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 180s > "$S/kind.log" 2>&1 || { tail -5 "$S/kind.log"; exit 1; }
[ "$(k config current-context)" = "$CTX" ] && pass "context $CTX, kubeconfig $KC" || fail "context"
h upgrade --install kyverno oci://ghcr.io/kyverno/charts/kyverno --version 3.9.2 -n kyverno --create-namespace --wait --timeout 8m > "$S/kyverno.log" 2>&1 \
  && pass "Kyverno chart 3.9.2 (app $(k -n kyverno get deploy kyverno-admission-controller -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*://'))" || { tail -5 "$S/kyverno.log"; fail "Kyverno install"; exit 1; }
kyverno_ready || exit 1
k create ns krateo-system >/dev/null 2>&1
h upgrade --install blueprint-rollout "$S/rollout" -n kyverno --wait > "$S/rollout.log" 2>&1 && pass "blueprint-rollout (working tree)" || { tail -5 "$S/rollout.log"; fail "rollout install"; exit 1; }
k -n krateo-system get cm blueprint-rollout >/dev/null 2>&1 || k -n krateo-system create cm blueprint-rollout >/dev/null
sbx && pass "blueprint-sandbox (working tree) installed in real mode, denyLoadBalancerAddresses on" || { fail "sandbox install"; exit 1; }
waitFor 60 policy_ready && pass "the egress policy is ready" || { fail "the egress policy is not ready"; dump; }
waitFor 60 trigger_ready && pass "the trigger policy (MutatingPolicy, mutateExisting) is ready" || { fail "the trigger policy is not ready"; dump; }

step "1. The first copy: the static list only, built from the objects that existed when the policy became ready"
waitFor 60 k -n $SBX get networkpolicy $NP && pass "NetworkPolicy $NP was generated" || { fail "NetworkPolicy $NP was not generated"; dump; exit 1; }
waitFor 30 excepts_is "$STATIC" && pass "its except list is the static CIDRs, in order, and nothing else" || { fail "except list: $(excepts | tr '\n' ' ')"; dump; }
expect "$(k -n $SBX get networkpolicy $NP -o jsonpath='{.spec.egress[0].to[0].ipBlock.cidr} {.spec.egress[0].ports[0].port} {.spec.policyTypes[*]}')" "0.0.0.0/0 443 Egress" "it is the 0.0.0.0/0 block on TCP 443, egress only"
expect "$(k -n $SBX get networkpolicy sandbox-runner -o json | python3 -c "import json,sys;d=json.load(sys.stdin);print(sum(1 for r in d['spec']['egress'] for t in r.get('to',[]) if t.get('ipBlock',{}).get('cidr')=='0.0.0.0/0'))")" 0 "NetworkPolicy sandbox-runner holds no 0.0.0.0/0 block any more (the chart does not render the 443 rule)"
# The live object may already carry the key (the trigger policy writes it), so read what the chart renders: the release manifest.
expect "$(h -n kyverno get manifest blueprint-sandbox | grep -c 'krateo.io/lb-addresses:')" 0 "the chart does not render krateo.io/lb-addresses on the anchor ConfigMap (the trigger policy owns it)"
expect "$(k -n $SBX get cm sandbox-runner-egress-deny -o jsonpath='{.metadata.annotations.krateo\.io/trigger-for}')" krateo-sandbox-runner-egress "the anchor keeps an annotation of its own, so the trigger's JSONPatch add finds an annotations map"
UID1=$(k -n $SBX get networkpolicy $NP -o jsonpath='{.metadata.uid}')

step "2. A LoadBalancer Service: its address appears as a /32; a second Service, a second address, a hostname-only ingress"
mklb web-a tenant-a; setip web-a tenant-a 203.0.113.10
waitFor 60 has_addr 203.0.113.10/32 && pass "203.0.113.10/32 is in the except list" || { fail "203.0.113.10/32 is not in the except list: $(excepts | tr '\n' ' ')"; dump; }
mklb web-b tenant-b; setip web-b tenant-b 203.0.113.30 203.0.113.20
waitFor 60 has_addr 203.0.113.30/32 && has_addr 203.0.113.20/32 && pass "both addresses of a Service in another namespace are in it" || { fail "second Service: $(excepts | tr '\n' ' ')"; dump; }
k -n tenant-b create svc loadbalancer web-host --tcp=443:443 >/dev/null
k -n tenant-b patch svc web-host --subresource=status --type merge -p '{"status":{"loadBalancer":{"ingress":[{"hostname":"lb.example.test"}]}}}' >/dev/null
mklb web-c tenant-c; setip web-c tenant-c 203.0.113.99   # a Service created last, to give the policy a later event to settle on
waitFor 60 has_addr 203.0.113.99/32 || fail "third Service's address did not appear"
excepts_is "$STATIC 203.0.113.10/32 203.0.113.20/32 203.0.113.30/32 203.0.113.99/32" && pass "the list is the static CIDRs, then the four addresses, sorted; the hostname-only Service adds nothing" || fail "list: $(excepts | tr '\n' ' ')"
expect "$(ann)" "203.0.113.10,203.0.113.20,203.0.113.30,203.0.113.99" "the trigger policy wrote the same addresses, sorted and comma-joined, on the anchor ConfigMap (a content value, not a counter)"
expect "$(k -n $SBX get networkpolicy $NP -o jsonpath='{.metadata.uid}')" "$UID1" "the NetworkPolicy was updated in place (same UID)"
k create ns tenant-d >/dev/null 2>&1; k -n tenant-d create svc clusterip web-d --tcp=443:443 >/dev/null; sleep 6
no_addr 203.0.113.50/32 && pass "a ClusterIP Service adds nothing"

step "3. A Service stops being a LoadBalancer, and a Service is deleted: the addresses go"
k -n tenant-a patch svc web-a --type merge -p '{"spec":{"type":"ClusterIP"}}' >/dev/null 2>&1 \
  || k -n tenant-a patch svc web-a --type json -p '[{"op":"replace","path":"/spec/type","value":"ClusterIP"}]' >/dev/null 2>&1
waitFor 60 no_addr 203.0.113.10/32 && pass "web-a changed to ClusterIP: 203.0.113.10/32 is removed" || { fail "203.0.113.10/32 is still there after the type change: $(excepts | tr '\n' ' ')"; dump; }
k -n tenant-b delete svc web-b >/dev/null
waitFor 60 no_addr 203.0.113.30/32 && no_addr 203.0.113.20/32 && pass "web-b deleted: both its addresses are removed" || { fail "deleted Service's addresses remain: $(excepts | tr '\n' ' ')"; dump; }
has_addr 203.0.113.99/32 && has_addr 10.0.0.0/8 && pass "the other Service's address and the static CIDRs stay" || fail "list: $(excepts | tr '\n' ' ')"

step "4. The NetworkPolicy is deleted by hand: it is rebuilt at the next event (the NetworkPolicy itself is not a trigger)"
k -n $SBX delete networkpolicy $NP >/dev/null
sleep 10
k -n $SBX get networkpolicy $NP >/dev/null 2>&1 && echo "      (note: it was already back after 10 s)" || echo "      (as expected it is not back after 10 s: its own deletion is no trigger)"
mklb web-e tenant-e; setip web-e tenant-e 203.0.113.55
waitFor 60 has_addr 203.0.113.55/32 && excepts_is "$STATIC 203.0.113.55/32 203.0.113.99/32" && pass "the next Service event rebuilds it, with the current addresses" || { fail "not rebuilt: $(excepts | tr '\n' ' ')"; dump; }
k -n tenant-e delete svc web-e >/dev/null
waitFor 60 no_addr 203.0.113.55/32 && pass "web-e deleted: 203.0.113.55/32 is removed again" || fail "203.0.113.55/32 remains"

step "5. A change of values (an extra static CIDR) reaches the NetworkPolicy"
sbx --set 'networkPolicy.egressDenyCIDRs={10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,169.254.0.0/16,100.64.0.0/10}' && pass "helm upgrade with a fifth static CIDR" || fail "upgrade"
waitFor 60 excepts_is "$STATIC 100.64.0.0/10 203.0.113.99/32" && pass "the list is the five static CIDRs, then 203.0.113.99/32" || { fail "list: $(excepts | tr '\n' ' ')"; dump; }

step "6. The gate: krateo-sandbox-run starts no run while the NetworkPolicy is missing, and starts it when it is back"
cat <<'YAML' | k apply -f - >/dev/null
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: harness-records, namespace: krateo-blueprint-records}
rules: [{apiGroups: [""], resources: [configmaps], verbs: [create, get, list, update, patch]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: harness-records, namespace: krateo-blueprint-records}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: harness-records}
subjects: [{apiGroup: rbac.authorization.k8s.io, kind: Group, name: admins}]
YAML
record() {
  cat <<YAML | A apply -f - >/dev/null
apiVersion: v1
kind: ConfigMap
metadata: {name: blueprint-record-$1, namespace: krateo-blueprint-records}
data: {registered.by: admin-a, registered.at: "2026-12-05T08:00:00Z", chart.url: "oci://example/$1", chart.version: 1.0.0, chart.digest: sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, chart.by: admin-a, chart.at: "2026-12-05T08:00:00Z"}
YAML
  A -n krateo-blueprint-records patch cm "blueprint-record-$1" --type merge -p '{"data":{"validated.version":"1.0.0","validated.digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","validated.by":"admin-a","validated.at":"2026-12-05T08:01:00Z"}}' >/dev/null
}
runs() { k get ns -o name | grep -c '^namespace/bp-sbx-r'; }
record gated
# A request is refused by the stamp policy until the sandbox namespace guard is in force; retry the create until it is accepted.
mkreq() { for _ in $(seq 1 30); do A -n $SBX create cm "run-$1" --from-literal=blueprint="$1" >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
stop_policies() { k delete generatingpolicy krateo-sandbox-runner-egress >/dev/null && k delete mutatingpolicy krateo-sandbox-runner-egress-trigger >/dev/null; }
stop_policies && k -n $SBX delete networkpolicy $NP >/dev/null && pass "the egress policy, the trigger policy and the NetworkPolicy are deleted (the deny list is now missing)"
mkreq gated && pass "a request for gated is created"
sleep 30
expect "$(runs)" 0 "no run namespace after 30 s: the run policy refused to start without the deny list"
expect "$(k -n $SBX get jobs -o name 2>/dev/null | wc -l | tr -d ' ')" 0 "and no runner Job exists"
A -n $SBX delete cm run-gated >/dev/null 2>&1 || k -n $SBX delete cm run-gated >/dev/null

step "7. Planted control: with the policies absent, an address that is set is NOT listed, and the same assertion fails"
mklb web-ctl tenant-ctl; setip web-ctl tenant-ctl 203.0.113.77
sleep 20
if has_addr 203.0.113.77/32; then fail "control: 203.0.113.77/32 is listed although the policy is deleted (the assertion cannot tell)"
else pass "control: 203.0.113.77/32 is absent with the policy deleted, so 'has_addr' fails here and passes in steps 2 to 5 only because the policy ran"; fi

step "8. The policy comes back (helm upgrade): the first copy includes every address that appeared meanwhile, and the gate lets a run start"
sbx && pass "helm upgrade recreated the policies" || fail "upgrade"
waitFor 60 policy_ready && waitFor 60 trigger_ready && pass "both policies are ready again" || fail "the policies are not ready"
waitFor 60 has_addr 203.0.113.77/32 && has_addr 203.0.113.99/32 && pass "the new NetworkPolicy lists the addresses set while the policy was away" || { fail "list: $(excepts | tr '\n' ' ')"; dump; }
excepts_is "$STATIC 203.0.113.77/32 203.0.113.99/32" && pass "and nothing else" || fail "list: $(excepts | tr '\n' ' ')"
record started
mkreq started && pass "a request for started is created"
waitFor 60 bash -c "kubectl --kubeconfig $KC --context $CTX get ns -o name | grep -q '^namespace/bp-sbx-r'" && pass "a run namespace exists: with the deny list in place the run policy starts the run" || { fail "no run namespace with the deny list in place"; dump; }

step "9. A STALE NetworkPolicy: it exists and has the static CIDRs, but lacks a live address; the gate holds the run back until it has it"
stop_policies && pass "both policies are deleted again, the NetworkPolicy stays"
mklb web-stale tenant-stale; setip web-stale tenant-stale 203.0.113.88
sleep 15
no_addr 203.0.113.88/32 && pass "the NetworkPolicy does not list 203.0.113.88/32 (nothing updates it)" || fail "203.0.113.88/32 listed with the policies deleted"
before=$(runs)
record stale; mkreq stale && pass "a request for stale is created"
sleep 30
expect "$(runs)" "$before" "no run namespace was added: the gate refused to start a run on a NetworkPolicy that lacks a live address"
A -n $SBX delete cm run-stale >/dev/null 2>&1 || k -n $SBX delete cm run-stale >/dev/null
sbx && pass "helm upgrade recreated the policies" || fail "upgrade"
waitFor 60 has_addr 203.0.113.88/32 && pass "the rebuilt NetworkPolicy lists 203.0.113.88/32" || { fail "list: $(excepts | tr '\n' ' ')"; dump; }
record stale2; mkreq stale2 && pass "a request for stale2 is created"
waitFor 60 bash -c "[ \$(kubectl --kubeconfig $KC --context $CTX get ns -o name | grep -c '^namespace/bp-sbx-r') -gt $before ]" && pass "a run namespace was added: with the live address in place the gate lets the run start" || { fail "no run namespace after the rebuild"; dump; }

step "10. An upgrade from the previous chart: the annotation the policy fills survives an identical upgrade, and no address leaves the deny list"
# Two refs, two jobs:
#  - DEFECT_REF: the negative control. It must be a version KNOWN to contain the defect (the chart rendered krateo.io/lb-addresses as "",
#    so each Helm upgrade reset the live value through its three-way merge). It is pinned on purpose and never follows the base branch:
#    the base branch has the fix, so a control that ran against it could never show the defect. It must stay a version from before
#    commit c4293432; the guard below fails the run if it ever contains that commit.
#  - UPGRADE_FROM: the chart before this change (CI: the base branch of a pull request, else the previous commit). This is the real
#    upgrade under test: previous chart -> this branch.
DEFECT_REF=${DEFECT_REF:-0.2.145}
FIX_COMMIT=c4293432
if ! git -C "$HERE" rev-parse --verify --quiet "$DEFECT_REF^{commit}" >/dev/null; then
  fail "DEFECT_REF $DEFECT_REF does not resolve to a commit (a shallow clone or missing tags? fetch the full history and tags)"
elif git -C "$HERE" merge-base --is-ancestor "$FIX_COMMIT" "$DEFECT_REF"; then
  fail "DEFECT_REF $DEFECT_REF contains the fix $FIX_COMMIT, so it no longer has the defect and the control proves nothing: pin an older version"
else
  pass "the control ref $DEFECT_REF is a version before the fix $FIX_COMMIT (it still has the defect)"
  DEF="$S/defect"; mkdir -p "$DEF"
  git -C "$HERE" archive "$DEFECT_REF" . | tar -x -C "$DEF" && sed -i.bak 's/CHART_VERSION/0.0.0-defect/' "$DEF/Chart.yaml" && pass "the defect chart ($DEFECT_REF) is extracted"
  # Control: with the defect chart, an identical upgrade resets the annotation, so the assertion below can fail.
  CHART="$DEF" sbx && pass "helm upgrade to the defect chart ($DEFECT_REF)"
  k create ns tenant-up >/dev/null 2>&1; k -n tenant-up create svc loadbalancer web-up --tcp=443:443 >/dev/null
  setip web-up tenant-up 203.0.113.61
  waitFor 60 settled_for 203.0.113.61 && pass "the policy filled krateo.io/lb-addresses (defect chart) and the deny list has 203.0.113.61/32" || { fail "annotation or deny list not filled with 203.0.113.61"; dump; }
  CHART="$DEF" sbx
  expect "$(ann)" "" "control: an identical upgrade with the DEFECT chart ($DEFECT_REF) resets the annotation to empty (this is the defect)"
fi
if [ -z "${UPGRADE_FROM:-}" ]; then echo "      (UPGRADE_FROM not set: the upgrade check is skipped)"; else
  OLD="$S/old"; mkdir -p "$OLD"
  git -C "$HERE" archive "$UPGRADE_FROM" . | tar -x -C "$OLD" && sed -i.bak 's/CHART_VERSION/0.0.0-prev/' "$OLD/Chart.yaml" && pass "the previous chart ($UPGRADE_FROM) is extracted"
  lb_ips() { k get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{range .status.loadBalancer.ingress[*]}{.ip}{"\n"}{end}{end}' | grep -v '^$' | sort -u; }
  cm_rv() { k -n $SBX get cm sandbox-runner-egress-deny -o jsonpath='{.metadata.resourceVersion}'; }
  CHART="$OLD" sbx && pass "helm upgrade to the previous chart"
  # Now the upgrade under test: previous chart -> this branch, sampling the NetworkPolicy the whole time.
  # Test hooks (planted controls, off unless set): PLANT_NP_DELAY=<seconds> takes the background controller's right to write the NetworkPolicy away for that
  # long (the annotation is still written), so the NetworkPolicy is late behind the annotation; PLANT_LOSS=1 removes one address from the NetworkPolicy by
  # hand while the sampler runs, a real loss. The first must be absorbed by the wait below, the second must stay red.
  if [ -n "${PLANT_NP_DELAY:-}" ]; then
    NPV="$(k -n $SBX get role krateo-sandbox-runner-egress -o jsonpath='{.rules[0].verbs}')"
    k -n $SBX patch role krateo-sandbox-runner-egress --type json -p '[{"op":"replace","path":"/rules/0/verbs","value":["get","list","watch"]}]' >/dev/null
    ( sleep "$PLANT_NP_DELAY"; k -n $SBX patch role krateo-sandbox-runner-egress --type json -p "[{\"op\":\"replace\",\"path\":\"/rules/0/verbs\",\"value\":$NPV}]" >/dev/null ) &
    echo "      (planted: the NetworkPolicy cannot be written for $PLANT_NP_DELAY s)"
  fi
  setip web-up tenant-up 203.0.113.62
  echo "      annotation right after setip: '$(ann)' ; deny list has .62: $(has_addr 203.0.113.62/32 && echo yes || echo no)"
  lb_ips > "$S/expect.txt"; : > "$S/missing.txt"; rm -f "$S/stop"
  # Wait for the ANNOTATION and the NETWORKPOLICY to hold every address the Services have now, the new one included. A wait for a non-empty annotation
  # is no wait: the annotation may still hold the previous address, and the NetworkPolicy is written one hop after it, so the sampler would count the
  # policy's own latency as a missing address. What the upgrade must not lose is an address the list already had.
  waitFor 60 settled_all && pass "the annotation and the deny list hold every address ($(tr '\n' ' ' < "$S/expect.txt")) before the upgrade to this branch" || { fail "the annotation and the deny list never held every address ($(tr '\n' ' ' < "$S/expect.txt")): annotation '$(ann)', deny list '$(excepts | tr '\n' ' ')'"; dump; }
  # One line per miss: the sample number, the time, the address and what the deny list held at that moment.
  ( n=0; while [ ! -e "$S/stop" ]; do
      n=$((n+1)); ex="$(excepts)"
      while read -r ip; do has_line "$ip/32" "$ex" || echo "sample $n at $(date +%T.%N): $ip/32 missing; the deny list held: $(printf '%s' "$ex" | tr '\n' ' ')" >> "$S/missing.txt"; done < "$S/expect.txt"
      echo x >> "$S/ticks.txt"; sleep 0.3
    done ) &
  SAMPLER=$!
  if [ -n "${PLANT_LOSS:-}" ]; then
    ( sleep 3; i=$(excepts | grep -nx '203.0.113.77/32' | cut -d: -f1); k -n $SBX patch networkpolicy $NP --type json -p "[{\"op\":\"remove\",\"path\":\"/spec/egress/0/to/0/ipBlock/except/$((i-1))\"}]" >/dev/null; echo "      (planted: 203.0.113.77/32 removed from the NetworkPolicy by hand)" ) &
  fi
  sbx && pass "helm upgrade: previous chart -> this branch"
  echo "      annotation right after the upgrade (empty only if the previous chart rendered the key: Helm then removes it, once): '$(ann)'"
  sleep 20; touch "$S/stop"; wait "$SAMPLER" 2>/dev/null
  [ -s "$S/missing.txt" ] && { echo "      misses (address, sample number, time):"; sed 's/^/        /' "$S/missing.txt"; }
  expect "$(wc -l < "$S/missing.txt" | tr -d ' ')" 0 "no LoadBalancer address was missing from the deny list in any of $(wc -l < "$S/ticks.txt" | tr -d ' ') samples across the upgrade ($(tr '\n' ' ' < "$S/expect.txt"))"
  # The next Service event writes the annotation back; the NetworkPolicy never depended on it.
  setip web-up tenant-up 203.0.113.63
  waitFor 60 bash -c "kubectl --kubeconfig $KC --context $CTX -n $SBX get cm sandbox-runner-egress-deny -o jsonpath='{.metadata.annotations.krateo\.io/lb-addresses}' | grep -q 203.0.113.63" && pass "the next Service event fills the annotation again, on the upgraded chart" || { fail "annotation not filled after the upgrade"; dump; }
  waitFor 30 has_addr 203.0.113.63/32 || fail "203.0.113.63/32 not in the deny list"
  A1="$(ann)"; RV1="$(cm_rv)"
  sbx && pass "a second identical helm upgrade of this branch"
  sleep 10
  expect "$(ann)" "$A1" "the annotation is untouched by the identical upgrade"
  expect "$(cm_rv)" "$RV1" "and the ConfigMap was not written at all (same resourceVersion)"
fi
