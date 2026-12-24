#!/usr/bin/env bash
# Live proof of the clean-up-check chart on a disposable kind cluster that the script creates and deletes: real Kyverno 1.19.2
# (chart 3.9.2), the chart switched on with its two Alerts (validated by the Alert CRD in hack/crds), and two policies of ours:
#   healthy   a NamespacedDeletingPolicy whose clean-up controller may list and delete: it sweeps, Kyverno writes lastExecutionTime.
#   refused   one whose controller may list but NOT delete (planted): its first sweep fails, and Kyverno stops running it.
#   nolist    one that matches a kind the controller may not LIST (planted): Kyverno skips the kind, counts the run as successful and
#             keeps writing lastExecutionTime, so the policy looks healthy and deletes nothing. The script measures that second half.
# After more than three runs of their schedule the check must name `refused` and `nolist` (not_permitted: the controller's rights are
# asked with SubjectAccessReviews) and leave `healthy` and the young one ok, with exit status 0.
# Then the planted refused read: the check's own ClusterRoleBinding is removed, and the run must say unknown, print no policy line, and
# fail its Job; with the binding back it must work again. Made-up objects only, no secrets.
#   usage: bash clean-up-check/hack/kind-live.sh        (needs docker, kind, kubectl, helm, jq; SCRATCH = a directory it may write to)
set -u
HERE=$(cd "$(dirname "$0")" && pwd); CHART=$HERE/..
SCRATCH=${SCRATCH:-$(mktemp -d)}; CL=cuc-live; export KUBECONFIG=$SCRATCH/kubeconfig
BAD=0
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*"; BAD=1; }
cleanup() { kind delete cluster --name "$CL" >/dev/null 2>&1; }
trap cleanup EXIT
kind create cluster --name "$CL" --wait 180s >/dev/null || { echo "FAIL: kind"; exit 1; }
helm repo add kyverno https://kyverno.github.io/kyverno >/dev/null 2>&1; helm repo update >/dev/null 2>&1
helm install kyverno kyverno/kyverno --version 3.9.2 -n kyverno --create-namespace --wait --timeout 10m >/dev/null 2>&1 || { echo "FAIL: kyverno install"; exit 1; }
imgs=$(kubectl -n kyverno get deploy -o jsonpath='{range .items[*]}{.spec.template.spec.containers[*].image}{"\n"}{end}')
printf '%s\n' "$imgs" | grep -q 'cleanup-controller:v1.19.2' && pass "Kyverno cleanup controller is v1.19.2" || fail "cleanup controller image is not v1.19.2: $imgs"
SA=$(kubectl -n kyverno get sa -o name | grep cleanup | head -1 | cut -d/ -f2)

# the chart, with its Alerts, validated by the Alert CRD
kubectl apply -f "$CHART/hack/crds/alerts.observability.krateo.io.yaml" >/dev/null
cp -R "$CHART" "$SCRATCH/chart"; sed -i 's/CHART_VERSION/0.0.0/' "$SCRATCH/chart/Chart.yaml"
kubectl create ns krateo-system >/dev/null
helm install cuc "$SCRATCH/chart" -n krateo-system -f "$CHART/ci/render-values.yaml" >/dev/null || { echo "FAIL: chart install"; exit 1; }
[ "$(kubectl -n krateo-system get alerts.observability.krateo.io -o name | wc -l | tr -d ' ')" = 2 ] && pass "both Alerts accepted by the Alert CRD" || fail "the Alerts were not both created"

# the two policies
for n in ok bad; do
  kubectl create ns cuc-$n >/dev/null
  verbs='[list]'; [ $n = ok ] && verbs='[list, delete]'
  kubectl apply -f - >/dev/null <<Y
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: cuc-sweep, namespace: cuc-$n}
rules: [{apiGroups: [""], resources: [configmaps], verbs: $verbs}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: cuc-sweep, namespace: cuc-$n}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: cuc-sweep}
subjects: [{kind: ServiceAccount, name: $SA, namespace: kyverno}]
---
apiVersion: v1
kind: ConfigMap
metadata: {name: old, namespace: cuc-$n}
data: {k: v}
---
apiVersion: policies.kyverno.io/v1beta1
kind: NamespacedDeletingPolicy
metadata: {name: $( [ $n = ok ] && echo healthy || echo refused ), namespace: cuc-$n}
spec:
  schedule: "* * * * *"
  deletionPropagationPolicy: Background
  matchConstraints:
    resourceRules: [{apiGroups: [""], apiVersions: [v1], resources: [configmaps]}]
  conditions:
    - {name: the-old-one, expression: "object.metadata.name == 'old'"}
Y
done
# a young policy that has never run (a weekly schedule: not due yet), and, if this Kyverno knows spec.suspend, a suspended one
kubectl apply -f - >/dev/null <<Y
apiVersion: policies.kyverno.io/v1beta1
kind: NamespacedDeletingPolicy
metadata: {name: young, namespace: cuc-ok}
spec:
  schedule: "0 0 * * 0"
  matchConstraints:
    resourceRules: [{apiGroups: [""], apiVersions: [v1], resources: [configmaps]}]
  conditions:
    - {name: none, expression: "object.metadata.name == 'never-matches'"}
Y
# a policy whose kind the controller may not list (serviceaccounts; the Role of the namespace grants configmaps only)
kubectl apply -f - >/dev/null <<Y
apiVersion: policies.kyverno.io/v1beta1
kind: NamespacedDeletingPolicy
metadata: {name: nolist, namespace: cuc-ok}
spec:
  schedule: "* * * * *"
  matchConstraints:
    resourceRules: [{apiGroups: [""], apiVersions: [v1], resources: [serviceaccounts]}]
  conditions:
    - {name: the-default-one, expression: "object.metadata.name == 'default'"}
Y
[ "$(kubectl auth can-i list serviceaccounts -n cuc-ok --as=system:serviceaccount:kyverno:$SA)" = no ] && pass "the controller may not list serviceaccounts in cuc-ok (the planted fault holds)" || fail "the controller may list serviceaccounts in cuc-ok: the planted fault does not hold"
SUSPENDABLE=no
if kubectl explain namespaceddeletingpolicy.spec 2>/dev/null | grep -q '^ *suspend'; then
  SUSPENDABLE=yes
  kubectl apply -f - >/dev/null <<Y
apiVersion: policies.kyverno.io/v1beta1
kind: NamespacedDeletingPolicy
metadata: {name: paused, namespace: cuc-ok}
spec:
  suspend: true
  schedule: "* * * * *"
  matchConstraints:
    resourceRules: [{apiGroups: [""], apiVersions: [v1], resources: [configmaps]}]
  conditions:
    - {name: none, expression: "object.metadata.name == 'never-matches'"}
Y
fi
echo "this Kyverno has spec.suspend: $SUSPENDABLE"
START=$(date +%s)
echo "waiting for the policies to sweep (more than three runs of a one-minute schedule: 5 minutes)"
sleep 300
kubectl -n cuc-ok get configmap old >/dev/null 2>&1 && fail "the healthy policy did not sweep its object" || pass "healthy: its object was deleted (the control)"
kubectl -n cuc-bad get configmap old >/dev/null 2>&1 && pass "refused: its object is still there (its sweep cannot delete)" || fail "refused: its object was deleted: the planted fault does not hold"
# the second half, measured: the policy that may not list keeps running (its lastExecutionTime moves on) and still deletes nothing
last1=$(kubectl -n cuc-ok get namespaceddeletingpolicy nolist -o jsonpath='{.status.lastExecutionTime}'); sleep 75
last2=$(kubectl -n cuc-ok get namespaceddeletingpolicy nolist -o jsonpath='{.status.lastExecutionTime}')
echo "nolist lastExecutionTime: $last1 then $last2"
[ -n "$last1" ] && [ -n "$last2" ] && [ "$last1" != "$last2" ] && pass "nolist looks healthy: its lastExecutionTime moved on ($last1 -> $last2) although it can delete nothing" || fail "nolist lastExecutionTime did not move on ($last1 -> $last2)"
kubectl -n cuc-ok get serviceaccount default >/dev/null 2>&1 && pass "nolist deleted nothing (the default ServiceAccount is still there)" || fail "the default ServiceAccount is gone"
echo "policies: $(kubectl get namespaceddeletingpolicies -A -o custom-columns=NS:.metadata.namespace,N:.metadata.name,LAST:.status.lastExecutionTime --no-headers | tr -s ' ' | tr '\n' ';')"

run_job() { # name -> waits for the Job to finish (complete or failed); echoes its state
  kubectl -n krateo-system create job --from=cronjob/clean-up-check "$1" >/dev/null || { echo error; return; }
  for _ in $(seq 1 60); do
    s=$(kubectl -n krateo-system get job "$1" -o jsonpath='{.status.succeeded}/{.status.failed}')
    case "$s" in 1/*) echo complete; return;; */1) echo failed; return;; esac; sleep 5; done; echo timeout
}
# only the JSON lines: kubectl's own error text also reaches the pod log
joblog() { kubectl -n krateo-system logs "job/$1" 2>/dev/null | grep '^{'; }

state=$(run_job check-1); out=$(joblog check-1); kubectl -n krateo-system logs job/check-1 2>&1 | grep -v "^{" | head -5 | cut -c1-400; echo "$out" | head -8 | cut -c1-300
[ "$state" = complete ] && pass "check-1: the Job succeeded although a policy is overdue (exit 0: the check worked)" || fail "check-1 state $state"
echo "$out" | jq -e 'select(.event=="krateo.cleanup.policy" and .namespace=="cuc-bad" and .name=="refused" and .result=="not_permitted" and (.detail|test("delete configmaps in cuc-bad")) and (.overdue_seconds|type=="number"))' >/dev/null && pass "the refused policy is named: not_permitted, delete denied" || fail "the refused policy is not reported not_permitted"
echo "$out" | jq -e 'select(.event=="krateo.cleanup.policy" and .namespace=="cuc-ok" and .name=="nolist" and .result=="not_permitted" and (.detail|test("list serviceaccounts in cuc-ok")))' >/dev/null && pass "nolist is named: not_permitted although its lastExecutionTime moves on" || fail "nolist is not reported not_permitted"
echo "$out" | jq -e 'select(.event=="krateo.cleanup.policy" and .namespace=="cuc-ok" and .name=="healthy" and .result=="ok")' >/dev/null && pass "the healthy policy is ok" || fail "the healthy policy is not ok"
echo "$out" | jq -e 'select(.event=="krateo.cleanup.policy" and .name=="young" and .result=="ok" and .last_run=="" and .overdue_seconds==0)' >/dev/null && pass "a young policy that never ran is ok, not overdue (last_run empty)" || fail "the young policy is not ok"
if [ "$SUSPENDABLE" = yes ]; then
  echo "$out" | jq -e 'select(.event=="krateo.cleanup.policy" and .name=="paused" and .result=="suspended")' >/dev/null && pass "a suspended policy is suspended, not overdue" || fail "the suspended policy is not reported suspended"
  want_read=5; want_bad=2
else want_read=4; want_bad=2; fi
echo "$out" | jq -e --argjson r "$want_read" --argjson b "$want_bad" 'select(.event=="krateo.cleanup.run" and .result=="success" and .read==$r and .bad==$b)' >/dev/null && pass "the run line: success, read $want_read, bad $want_bad" || fail "the run line is not success/read $want_read/bad $want_bad"

# the planted refused read
kubectl delete clusterrolebinding clean-up-check >/dev/null
state=$(run_job check-2); out=$(joblog check-2); echo "$out" | tail -2 | cut -c1-300
[ "$state" = failed ] && pass "check-2: with the read refused the Job fails" || fail "check-2 state $state, wanted failed"
[ "$(echo "$out" | jq -c 'select(.event=="krateo.cleanup.policy")' | wc -l | tr -d ' ')" = 0 ] && pass "no policy line is printed when the read is refused (never an empty list)" || fail "policy lines printed with a refused read"
echo "$out" | jq -e 'select(.event=="krateo.cleanup.run" and .result=="unknown" and .read==0)' >/dev/null && pass "the run line says unknown" || fail "the run line does not say unknown"
# the right back: helm does not recreate an object someone deleted, so the rendered binding is applied again
helm template cuc "$SCRATCH/chart" -n krateo-system -f "$CHART/ci/render-values.yaml" --show-only templates/rbac.yaml | kubectl apply -f - >/dev/null
state=$(run_job check-3); [ "$state" = complete ] && pass "check-3: with the right back the check works again" || fail "check-3 state $state"
echo "elapsed $(( $(date +%s) - START )) s"
exit $BAD
