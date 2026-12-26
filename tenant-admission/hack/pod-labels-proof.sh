#!/usr/bin/env bash
# Proves templates/pods.yaml against a real kube-apiserver (>= 1.30). helm-unittest cannot run CEL.
# Needs: kubectl with an admin kubeconfig (KUBECONFIG), helm. Installs the policy and binding rendered from this checkout, creates throwaway namespaces
# and a ServiceAccount named like a syncer's (vc-<name>), and impersonates it. Everything it creates is deleted on exit.
#   refused at CREATE and at UPDATE: the three label sets (edge gateway of this platform; app=vcluster and app=vcluster-etcd with release = this platform, also at
#              the longest release name Helm takes)
#   admitted: an ordinary pod, the child's agent gateway (another gateway-name), app=vcluster without release or with another release, the platform's own pod (admin, no marker)
#   control: the same labels in an unlabelled namespace are admitted
#   subresources: pods/status, pods/ephemeralcontainers and pods/resize: a write on a pod that carries reserved labels is refused; a label change to reserved labels
#              through pods/status is refused; an ordinary label change through pods/status is admitted
#   workloads: the pods of a Deployment, StatefulSet, DaemonSet, Job and CronJob of a tenant (labels as the template plus those each controller adds), as the syncer
#              writes them on the host (the host never sees the workload itself): the three service label sets are refused for every kind, ordinary labels pass
# NEGATIVE_CONTROL=1 weakens the rule on the edge gateway; the run must then FAIL (exit 1), which shows the checks can fail.
# NEGATIVE_CONTROL=off removes the rule's binding: every refusal line of the run must then FAIL.
# Usage: tenant-admission/hack/pod-labels-proof.sh
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
T=pl-proof-tenant; U=pl-proof-plain; VC=demo; SA="vc-$VC"; MSG="this label set is reserved for the platform"
K=(kubectl --request-timeout=60s); fail=0
ok(){ echo "PASS $*"; }; bad(){ echo "FAIL $*"; fail=1; }
cleanup(){ "${K[@]}" delete -f /tmp/pl-policy.yaml --ignore-not-found >/dev/null 2>&1; "${K[@]}" delete ns "$T" "$U" --ignore-not-found --wait=true >/dev/null 2>&1 || true; }
trap cleanup EXIT
stamped="$(mktemp -d)"; cp -R "$here" "$stamped/ta"; sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" "$stamped/ta/Chart.yaml"; rm -f "$stamped/ta/Chart.yaml.bak"   # the chart in the checkout carries the placeholder
helm template ta "$stamped/ta" --show-only templates/pods.yaml > /tmp/pl-policy.yaml || { echo "FAIL: render"; exit 1; }
if [ "${NEGATIVE_CONTROL:-}" = 1 ]; then sed -i.b "s/variables.platform + '-edge'/variables.platform + '-edgeX'/" /tmp/pl-policy.yaml; echo "negative control: the edge rule compares with the wrong name"; fi
"${K[@]}" create ns "$T" >/dev/null; "${K[@]}" label ns "$T" krateo.io/tenant=true >/dev/null; "${K[@]}" create ns "$U" >/dev/null
for n in "$T" "$U"; do
  "${K[@]}" -n "$n" create sa "$SA" >/dev/null
  "${K[@]}" -n "$n" create rolebinding "$SA" --clusterrole=edit --serviceaccount="$n:$SA" >/dev/null
done
"${K[@]}" -n "$T" create role "$SA-sub" --verb=get,patch,update --resource=pods/status,pods/ephemeralcontainers,pods/resize >/dev/null
"${K[@]}" -n "$T" create rolebinding "$SA-sub" --role="$SA-sub" --serviceaccount="$T:$SA" >/dev/null
AS() { echo "--as=system:serviceaccount:$1:$SA"; }
pod(){ # name labels-json-object
cat <<Y
apiVersion: v1
kind: Pod
metadata: {name: $1, labels: $2}
spec:
  containers: [{name: c, image: registry.k8s.io/pause:3.10.2, resources: {requests: {cpu: 50m, memory: 16Mi}}}]
Y
}
# pods the syncer made BEFORE the rule existed: an ordinary one, and one that already carries reserved labels
pod early '{"app":"early"}' | "${K[@]}" -n "$T" apply "$(AS "$T")" -f - >/dev/null 2>&1 || bad "could not create the early pod"
pod early-bad '{"app":"vcluster","release":"demo"}' | "${K[@]}" -n "$T" apply "$(AS "$T")" -f - >/dev/null 2>&1 || bad "could not create the early reserved pod"
"${K[@]}" apply -f /tmp/pl-policy.yaml >/dev/null || { echo "FAIL: apply"; exit 1; }
sleep 8   # the policy is compiled and bound
if [ "${NEGATIVE_CONTROL:-}" = off ]; then "${K[@]}" delete validatingadmissionpolicybinding krateo-tenant-reserved-pod-labels >/dev/null; sleep 5; echo "negative control: the binding is removed, the rule is off"; fi
EDGE='{"gateway.networking.k8s.io/gateway-name":"demo-edge","app.kubernetes.io/name":"agentgateway"}'
API='{"app":"vcluster","release":"demo"}'
ETCD='{"app":"vcluster-etcd","release":"demo"}'
refused(){ # what ns as-flag name labels
  out=$(pod "$4" "$5" | "${K[@]}" -n "$2" apply --dry-run=server $3 -f - 2>&1 || true)
  if grep -qF "$MSG" <<<"$out"; then ok "$1 refused at create"; else bad "$1 was not refused: $out"; fi
}
admitted(){
  out=$(pod "$4" "$5" | "${K[@]}" -n "$2" apply --dry-run=server $3 -f - 2>&1 || true)
  if grep -q "created" <<<"$out" && ! grep -qF "$MSG" <<<"$out"; then ok "$1 admitted"; else bad "$1 was refused or failed: $out"; fi
}
S=$(AS "$T")
refused "edge gateway labels (synced)" "$T" "$S" p1 "$EDGE"
refused "app=vcluster + release (synced)" "$T" "$S" p2 "$API"
refused "app=vcluster-etcd + release (synced)" "$T" "$S" p3 "$ETCD"
refused "edge gateway labels, marker label, any requester" "$T" "" p4 '{"vcluster.loft.sh/managed-by":"demo","gateway.networking.k8s.io/gateway-name":"demo-edge"}'
admitted "an ordinary pod (synced)" "$T" "$S" ok1 '{"app":"web"}'
admitted "the child's agent gateway (another gateway-name)" "$T" "$S" ok2 '{"gateway.networking.k8s.io/gateway-name":"krateo-agent-gateway"}'
admitted "app=vcluster without release" "$T" "$S" ok3 '{"app":"vcluster"}'
admitted "other release allowed: app=vcluster of a virtual cluster installed inside the platform" "$T" "$S" ok6 '{"app":"vcluster","release":"inner","vcluster.loft.sh/managed-by":"demo"}'
admitted "other release allowed: app=vcluster-etcd" "$T" "$S" ok7 '{"app":"vcluster-etcd","release":"inner","vcluster.loft.sh/managed-by":"demo"}'
refused "own release refused, marker and release label as the syncer writes them" "$T" "$S" p5 '{"app":"vcluster","release":"demo","vcluster.loft.sh/managed-by":"demo"}'
LONG=abcdefghij-abcdefghij-abcdefghij-abcdefghij-abcdefghi   # 53 characters, the longest release name Helm takes
[ ${#LONG} = 53 ] || bad "the long name has ${#LONG} characters"
refused "long name: app=vcluster" "$T" "" p6 "{\"vcluster.loft.sh/managed-by\":\"$LONG\",\"app\":\"vcluster\",\"release\":\"$LONG\"}"
refused "long name: app=vcluster-etcd" "$T" "" p7 "{\"vcluster.loft.sh/managed-by\":\"$LONG\",\"app\":\"vcluster-etcd\",\"release\":\"$LONG\"}"
admitted "the platform's own pod with the edge labels (admin, no marker)" "$T" "" ok4 "$EDGE"
admitted "control: the edge labels in an unlabelled namespace" "$U" "$(AS "$U")" ok5 "$EDGE"
# the syncer's own writes on a pod that existed before the rule (annotation, label, status of its own) pass
out=$("${K[@]}" -n "$T" annotate pod early synced-at=now --overwrite "$(AS "$T")" 2>&1 || true); if grep -q "annotated" <<<"$out"; then ok "the syncer annotates a pod created before the rule"; else bad "annotation on the early pod: $out"; fi
out=$("${K[@]}" -n "$T" label pod early other=1 --overwrite "$(AS "$T")" 2>&1 || true); if grep -q "labeled" <<<"$out"; then ok "the syncer labels a pod created before the rule (other label)"; else bad "label on the early pod: $out"; fi
# a pod that already carries reserved labels cannot be written again, but can be deleted
out=$("${K[@]}" -n "$T" annotate pod early-bad synced-at=now --overwrite "$(AS "$T")" 2>&1 || true); if grep -qF "$MSG" <<<"$out"; then ok "a write on a pod that already carries reserved labels is refused"; else bad "early reserved pod write: $out"; fi
out=$("${K[@]}" -n "$T" delete pod early-bad --wait=false "$(AS "$T")" 2>&1 || true); if grep -q "deleted" <<<"$out"; then ok "that pod can still be deleted"; else bad "delete of the early reserved pod: $out"; fi
# update: an admitted pod cannot take the labels afterwards
pod up '{"app":"web"}' | "${K[@]}" -n "$T" apply $S -f - >/dev/null 2>&1 || bad "could not create the pod to update"
for pair in 'gateway.networking.k8s.io/gateway-name=demo-edge' 'app=vcluster release=demo' 'app=vcluster-etcd release=demo'; do
  out=$("${K[@]}" -n "$T" label pod up $pair --overwrite $S 2>&1 || true)
  if grep -qF "$MSG" <<<"$out"; then ok "update to {$pair} refused"; else bad "update to {$pair} was not refused: $out"; fi
done

# the subresources: a change of labels through pods/status, then a write through each subresource on a pod that already carries reserved labels (made
# while the rule is out, as early-bad was: exactly the pod the rule says cannot be written again)
pod nb '{"app":"web"}' | "${K[@]}" -n "$T" apply $S -f - >/dev/null 2>&1 || bad "could not create the pod for the subresource cases"
sub(){ # what subresource patch -> refused
  out=$("${K[@]}" -n "$T" patch pod nb --subresource="$2" --type=merge -p "$3" $S 2>&1 || true)
  if grep -qF "$MSG" <<<"$out"; then ok "$1 refused"; elif grep -q "could not find the requested resource\|unknown subresource" <<<"$out"; then echo "SKIP $1: this apiserver does not serve $2"; else bad "$1 was not refused: $out"; fi
}
sub "pods/status: label change to the entrance labels" status '{"metadata":{"labels":{"gateway.networking.k8s.io/gateway-name":"demo-edge"}}}'
sub "pods/status: label change to app=vcluster + release" status '{"metadata":{"labels":{"app":"vcluster","release":"demo"}}}'
out=$("${K[@]}" -n "$T" patch pod nb --subresource=status --type=merge -p '{"metadata":{"labels":{"other":"1"}}}' $S 2>&1 || true)
if grep -q "patched" <<<"$out"; then ok "pods/status: an ordinary label change is admitted"; else bad "pods/status ordinary label change: $out"; fi
# a pod that carries the labels (made before the rule) written through each subresource
"${K[@]}" delete -f /tmp/pl-policy.yaml --ignore-not-found >/dev/null 2>&1; sleep 4
pod early-sub '{"app":"vcluster","release":"demo"}' | "${K[@]}" -n "$T" apply $S -f - >/dev/null 2>&1 || bad "could not create the pod with reserved labels"
"${K[@]}" apply -f /tmp/pl-policy.yaml >/dev/null; sleep 8
if [ "${NEGATIVE_CONTROL:-}" = off ]; then "${K[@]}" delete validatingadmissionpolicybinding krateo-tenant-reserved-pod-labels >/dev/null; sleep 5; fi
for pair in 'status|{"metadata":{"annotations":{"a":"1"}}}' 'ephemeralcontainers|{"spec":{"ephemeralContainers":[{"name":"dbg","image":"registry.k8s.io/pause:3.10.2"}]}}' 'resize|{"spec":{"containers":[{"name":"c","resources":{"requests":{"cpu":"100m"}}}]}}'; do
  sr=${pair%%|*}; body=${pair#*|}
  out=$("${K[@]}" -n "$T" patch pod early-sub --subresource="$sr" --type=strategic -p "$body" $S 2>&1 || true)
  if grep -qF "$MSG" <<<"$out"; then ok "pods/$sr: a write on a pod that carries reserved labels is refused"; elif grep -q "could not find the requested resource\|unknown subresource" <<<"$out"; then echo "SKIP pods/$sr: this apiserver does not serve it"; else bad "pods/$sr write on the pod with reserved labels was not refused: $out"; fi
done

# the pods a tenant's workloads make, as the syncer writes them: template labels plus the labels each controller adds (names and values made up)
extras(){ case "$1" in
  Deployment) echo '"pod-template-hash":"5d8f7c9b6"';;
  StatefulSet) echo '"statefulset.kubernetes.io/pod-name":"w-0","controller-revision-hash":"w-6b7c8d","apps.kubernetes.io/pod-index":"0"';;
  DaemonSet) echo '"controller-revision-hash":"w-7c9d8b","pod-template-generation":"1"';;
  Job|CronJob) echo '"job-name":"w-28800000","controller-uid":"0b0d7a52-3f1e-4c1c-9c55-6f7a8b9c0d1e","batch.kubernetes.io/job-name":"w-28800000","batch.kubernetes.io/controller-uid":"0b0d7a52-3f1e-4c1c-9c55-6f7a8b9c0d1e"';;
esac; }
n=0
for kind in Deployment StatefulSet DaemonSet Job CronJob; do
  n=$((n+1)); x=$(extras "$kind")
  refused "$kind pod, entrance labels (service 1)" "$T" "$S" "w${n}a" "{\"gateway.networking.k8s.io/gateway-name\":\"demo-edge\",$x}"
  refused "$kind pod, API of the customer platform labels (service 2)" "$T" "$S" "w${n}b" "{\"app\":\"vcluster\",\"release\":\"demo\",$x}"
  refused "$kind pod, etcd labels (service 3)" "$T" "$S" "w${n}c" "{\"app\":\"vcluster-etcd\",\"release\":\"demo\",$x}"
  admitted "$kind pod, ordinary app.kubernetes.io labels" "$T" "$S" "w${n}d" "{\"app.kubernetes.io/name\":\"web\",\"app.kubernetes.io/instance\":\"shop\",\"app.kubernetes.io/managed-by\":\"Helm\",$x}"
done
# a workload pod that was admitted cannot take a service's labels afterwards (update), for each service
pod upw "{\"app.kubernetes.io/name\":\"web\",$(extras Deployment)}" | "${K[@]}" -n "$T" apply $S -f - >/dev/null 2>&1 || bad "could not create the workload pod to update"
for pair in 'gateway.networking.k8s.io/gateway-name=demo-edge' 'app=vcluster release=demo' 'app=vcluster-etcd release=demo'; do
  out=$("${K[@]}" -n "$T" label pod upw $pair --overwrite $S 2>&1 || true)
  if grep -qF "$MSG" <<<"$out"; then ok "workload pod update to {$pair} refused"; else bad "workload pod update to {$pair} was not refused: $out"; fi
done
exit "$fail"
