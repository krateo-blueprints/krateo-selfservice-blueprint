#!/usr/bin/env bash
# Live proof of krateo-instance-name-unique on a DISPOSABLE kind cluster (run by CI:
# .github/workflows/instance-name-unique.yaml).
#
#   tenant-capacity/hack/instance-name-proof.sh --kubeconfig <path>
#
# Refuses to run unless the current context is kind-*. Installs Kyverno (pinned), a minimal
# SelfserviceKrateo CRD (two served versions, no CEL rules, so the refusals below are Kyverno's) and
# the tenant-capacity chart, then checks, against the real API server and admission webhook:
#   green: a unique name; the same name is not in the way of an UPDATE that leaves it alone;
#          a name freed by a finished deletion can be reused;
#   red:   the same name in another namespace, in the same namespace, at another served version,
#          while the first holder is still being deleted; a rename; removing the name.
# and that every red path's message names the instanceName and never the other namespace.
# A mutant (the check inverted) must let the duplicate through.
set -euo pipefail
KYVERNO_CHART_VERSION=3.9.2
KYVERNO_REPO=https://kyverno.github.io/kyverno/
POLICY=krateo-instance-name-unique
HOLD=instance-proof.krateo.io/hold
NS_A=tenant-uniq-a; NS_B=tenant-uniq-b; NS_C=tenant-uniq-c
KUBECONFIG_PATH=""
while [ $# -gt 0 ]; do
  case "$1" in
    --kubeconfig) KUBECONFIG_PATH="${2:-}"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$KUBECONFIG_PATH" ] && [ -r "$KUBECONFIG_PATH" ] || { echo "--kubeconfig <readable path> is required" >&2; exit 2; }
unset KUBECONFIG
die() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok   $*"; }
step() { echo; echo "== $*"; }
CTX=$(kubectl --kubeconfig "$KUBECONFIG_PATH" config current-context)
case "$CTX" in kind-*) ;; *) die "current context is '$CTX', not kind-*" ;; esac
k() { kubectl --kubeconfig "$KUBECONFIG_PATH" --context "$CTX" "$@"; }
h() { helm --kubeconfig "$KUBECONFIG_PATH" --kube-context "$CTX" "$@"; }
HERE=$(cd "$(dirname "$0")" && pwd); CHART_SRC=$(cd "$HERE/.." && pwd); WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
eventually() { local t=$1; shift; local d=$((SECONDS + t)); until "$@"; do [ "$SECONDS" -lt "$d" ] || return 1; sleep 2; done; }
SK=selfservicekrateoes.composition.krateo.io

step "install Kyverno ${KYVERNO_CHART_VERSION}, the test CRD and the chart"
h upgrade --install kyverno kyverno --repo "$KYVERNO_REPO" --version "$KYVERNO_CHART_VERSION" --namespace kyverno --create-namespace --wait --timeout 10m >/dev/null
# A rolled-out Deployment is not a serving webhook: wait until the policy-validation webhook answers a server-side dry run
# of a minimal valid ValidatingPolicy, the path the policy install takes next.
kyverno_policy_webhook() {
  k apply --dry-run=server -f - >/dev/null 2>&1 <<'YAML'
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata: {name: readiness-probe}
spec:
  validationActions: [Audit]
  matchConstraints: {resourceRules: [{apiGroups: [""], apiVersions: [v1], operations: [CREATE], resources: [configmaps]}]}
  validations: [{expression: "true", message: "probe"}]
YAML
}
eventually 180 kyverno_policy_webhook || die "the Kyverno policy-validation webhook did not answer within 180s"
ok "Kyverno policy webhook answers"
k apply -f - >/dev/null <<'YAML'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: selfservicekrateoes.composition.krateo.io}
spec:
  group: composition.krateo.io
  scope: Namespaced
  names: {kind: SelfserviceKrateo, listKind: SelfserviceKrateoList, plural: selfservicekrateoes, singular: selfservicekrateo}
  versions:
    - {name: v0-2-47, served: true, storage: false, schema: {openAPIV3Schema: {type: object, properties: {spec: {type: object, x-kubernetes-preserve-unknown-fields: true}}}}}
    - {name: v0-2-48, served: true, storage: true, schema: {openAPIV3Schema: {type: object, properties: {spec: {type: object, x-kubernetes-preserve-unknown-fields: true}}}}}
YAML
k wait --for=condition=Established crd/$SK --timeout=60s >/dev/null
cp -R "$CHART_SRC" "$WORK/chart"; sed "s/CHART_VERSION/0.0.0-proof/" "$CHART_SRC/Chart.yaml" > "$WORK/chart/Chart.yaml"
h upgrade --install tenant-capacity "$WORK/chart" --namespace krateo-system --create-namespace --wait >/dev/null
h template tenant-capacity "$WORK/chart" --show-only templates/instance-name-policy.yaml > "$WORK/policy.yaml"
policy_ready() { [ "$(k get validatingpolicies.policies.kyverno.io $POLICY -o jsonpath='{.status.conditionStatus.ready}' 2>/dev/null)" = "true" ]; }
webhook() { k get validatingwebhookconfigurations -o json | grep -q '"selfservicekrateoes"'; }
can_list() { [ "$(k auth can-i list $SK --all-namespaces --as=system:serviceaccount:kyverno:kyverno-admission-controller)" = "yes" ]; }
eventually 120 policy_ready || die "policy never ready: $(k get validatingpolicies.policies.kyverno.io $POLICY -o jsonpath='{.status}')"
eventually 120 webhook || die "no webhook for selfservicekrateoes"
eventually 60 can_list || die "admission controller cannot list selfservicekrateoes"
for ns in $NS_A $NS_B $NS_C; do k create namespace $ns >/dev/null; done
ok "installed; policy ready"

create() { # ns name version instanceName [finalizer]
  local fin=""; [ -n "${5:-}" ] && fin="  finalizers: [\"$5\"]"
  k create -f - 2>&1 <<YAML
apiVersion: composition.krateo.io/$3
kind: SelfserviceKrateo
metadata:
  name: "$2"
  namespace: "$1"
$fin
spec:
  instanceName: "$4"
YAML
}
allowed() { local d=$1; shift; local o; o=$(create "$@") || die "$d: refused: $o"; ok "$d"; }
DUP_MSG() { echo "this instanceName is already used by another Krateo instance on this platform. Choose a different instanceName."; }
RENAME_MSG="instanceName can't be changed after creation"
denied() { # desc msg ns name version instanceName
  local d=$1 msg=$2; shift 2; local o
  if o=$(create "$@"); then die "$d: ALLOWED: $o"; fi
  grep -qF -- "$msg" <<<"$o" || die "$d: refused without the expected message: $o"
  ok "$d"
}

step "green: a unique name, then updates that leave it alone"
allowed "create a (acme) in $NS_A, v0-2-47, held by a finalizer" "$NS_A" a v0-2-47 acme "$HOLD"
allowed "create b (globex) in $NS_B" "$NS_B" b v0-2-48 globex
k -n $NS_A label $SK a proof=1 --overwrite >/dev/null || die "label of a refused"
k -n $NS_A patch $SK a --type=merge -p '{"spec":{"other":"x"}}' >/dev/null || die "spec patch of a refused"
k -n $NS_A patch $SK a --type=merge -p '{"spec":{"instanceName":"acme"}}' >/dev/null || die "same-value instanceName update refused"
ok "label, other-field patch and same-value update allowed"

step "red: duplicates"
denied "same name in another namespace" "$(DUP_MSG acme)" "$NS_C" c v0-2-48 acme
out=$(create "$NS_C" c v0-2-48 acme || true)
grep -q "tenant-uniq-a" <<<"$out" && die "the refusal reveals the other instance's namespace: $out"
ok "the refusal does not reveal the other namespace"
denied "same name in the same namespace" "$(DUP_MSG acme)" "$NS_A" a2 v0-2-48 acme
denied "same name at the other served version" "$(DUP_MSG globex)" "$NS_C" c v0-2-47 globex

step "red: rename and removal"
if o=$(k -n $NS_B patch $SK b --type=merge -p '{"spec":{"instanceName":"renamed"}}' 2>&1); then die "rename allowed: $o"; fi
grep -qF -- "$RENAME_MSG" <<<"$o" || die "rename refused without the message: $o"
ok "rename refused"
if o=$(k -n $NS_B patch $SK b --type=json -p '[{"op":"remove","path":"/spec/instanceName"}]' 2>&1); then die "removal allowed: $o"; fi
grep -qF -- "$RENAME_MSG" <<<"$o" || die "removal refused without the message: $o"
ok "removing the name refused"
[ "$(k -n $NS_B get $SK b -o jsonpath='{.spec.instanceName}')" = globex ] || die "b's name changed"

step "a holder still being deleted keeps its name; a finished deletion frees it"
k -n $NS_A delete $SK a --wait=false >/dev/null
[ -n "$(k -n $NS_A get $SK a -o jsonpath='{.metadata.deletionTimestamp}')" ] || die "a is not being deleted"
denied "name of an object being deleted is still taken" "$(DUP_MSG acme)" "$NS_C" c v0-2-48 acme
k -n $NS_A patch $SK a --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null
k -n $NS_A wait --for=delete $SK/a --timeout=60s >/dev/null
allowed "after the deletion finished, the name can be reused" "$NS_C" c v0-2-48 acme

step "mutation: with the check inverted the duplicate gets through"
sed 's/variables\.taken == 0/variables.taken >= 0/' "$WORK/policy.yaml" > "$WORK/mutant.yaml"
cmp -s "$WORK/policy.yaml" "$WORK/mutant.yaml" && die "the mutant is identical: the sed did not apply"
k apply -f "$WORK/mutant.yaml" >/dev/null
dup_through() { if create "$NS_B" m v0-2-48 acme >/dev/null; then k -n $NS_B delete $SK m --wait=true >/dev/null; return 0; fi; return 1; }
eventually 90 dup_through || die "mutant survived: the duplicate is still refused with the check broken"
ok "mutant killed"
k apply -f "$WORK/policy.yaml" >/dev/null
refused_again() { ! create "$NS_B" m v0-2-48 acme >/dev/null 2>&1 || { k -n $NS_B delete $SK m --wait=true >/dev/null; return 1; }; }
eventually 90 refused_again || die "after restoring the policy, the duplicate is not refused again"
ok "policy restored"
echo; echo "ALL CHECKS PASSED on $CTX"
