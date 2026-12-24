#!/usr/bin/env bash
# Live proof of the tenant-capacity chart on a DISPOSABLE kind cluster.
#
#   tenant-capacity/hack/capacity-proof.sh --kubeconfig <path> [--keep]
#
# Refuses to run unless the kubeconfig's current context is kind-*. Every kubectl/helm call
# is pinned to that kubeconfig and context; the ambient KUBECONFIG is never read.
#
# It installs Kyverno (chart 3.9.2, pinned), a minimal SelfserviceKrateo CRD
# (composition.krateo.io, served versions v0-2-47 and v0-2-48) and this chart, then checks:
#   (a) no ConfigMap, or ConfigMap without the key: creates are allowed;
#   (b) max-children "2" with 2 objects in two tenant namespaces: the 3rd create is denied
#       with the counts in the message (one of the 2 was created at v0-2-47, so the count
#       spans versions);
#   (e) UPDATE of an existing object at capacity is allowed;
#   (f) mutation: the policy with its comparison inverted, and with Deny replaced by Audit,
#       each lets (b)'s create through; the real policy then denies it again;
#   (c) deleting one (held by a finalizer, so it is still listed with a deletionTimestamp)
#       frees a slot, and a further create is denied again;
#   (d) invalid values "abc", "0" and "" are denied with the invalid-config message, and an
#       UPDATE is still allowed;
#   finally, removing the key lifts the cap.
# Exits non-zero on the first failed check. --keep leaves the test namespaces and the
# ConfigMap in place; by default they are removed (Kyverno, the CRD and the chart stay).
set -euo pipefail

KYVERNO_CHART_VERSION=3.9.2
KYVERNO_REPO=https://kyverno.github.io/kyverno/
CM_NS=krateo-system
CM_NAME=selfservice-platform
CM_KEY=max-children
POLICY=krateo-tenant-capacity
HOLD=capacity-proof.krateo.io/hold
NS_A=tenant-cap-a
NS_B=tenant-cap-b
NS_C=tenant-cap-c
CAPACITY_MSG="the platform has reached the number of Krateo instances it allows, so no new one can be created now. Ask a platform admin to raise the limit (key max-children of krateo-system/selfservice-platform, see docs/tenant-capacity.md), or delete one of yours."
INVALID_MSG="the platform configuration is invalid: ${CM_NS}/${CM_NAME} key ${CM_KEY} is not a positive integer"

KUBECONFIG_PATH=""
KEEP=false
while [ $# -gt 0 ]; do
  case "$1" in
    --kubeconfig) KUBECONFIG_PATH="${2:-}"; shift 2 ;;
    --kubeconfig=*) KUBECONFIG_PATH="${1#*=}"; shift ;;
    --keep) KEEP=true; shift ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$KUBECONFIG_PATH" ] || { echo "--kubeconfig <path> is required" >&2; exit 2; }
[ -r "$KUBECONFIG_PATH" ] || { echo "cannot read kubeconfig: $KUBECONFIG_PATH" >&2; exit 2; }
unset KUBECONFIG

die() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok   $*"; }
step() { echo; echo "== $*"; }

# --- the context guard: before ANY write -------------------------------------------------
CTX=$(kubectl --kubeconfig "$KUBECONFIG_PATH" config current-context)
case "$CTX" in
  kind-*) ;;
  *) die "current context is '$CTX', not kind-*; this script only runs against a disposable kind cluster" ;;
esac
k() { kubectl --kubeconfig "$KUBECONFIG_PATH" --context "$CTX" "$@"; }
h() { helm --kubeconfig "$KUBECONFIG_PATH" --kube-context "$CTX" "$@"; }
echo "context: $CTX"

HERE=$(cd "$(dirname "$0")" && pwd)
CHART_SRC=$(cd "$HERE/.." && pwd)
WORK=$(mktemp -d)

cleanup() {
  local rc=$?
  if [ "$KEEP" != true ]; then
    for ns in "$NS_A" "$NS_B" "$NS_C"; do
      for o in $(k -n "$ns" get selfservicekrateoes.composition.krateo.io -o name 2>/dev/null); do
        k -n "$ns" patch "$o" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
      done
      k delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    done
    k -n "$CM_NS" delete configmap "$CM_NAME" --ignore-not-found >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK"
  exit "$rc"
}
trap cleanup EXIT

# eventually <seconds> <command...>: retry until the command succeeds.
eventually() {
  local timeout=$1; shift
  local deadline=$((SECONDS + timeout))
  until "$@"; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 2
  done
}

# --- preflight: refuse to clobber anything that is not ours -------------------------------
step "preflight"
k get namespace kube-system --request-timeout=15s >/dev/null || die "cluster unreachable through context $CTX"
# --ignore-not-found: absent prints nothing, any other error stops the script (set -e).
if [ -n "$(k -n "$CM_NS" get configmap "$CM_NAME" --ignore-not-found -o name)" ]; then
  die "$CM_NS/$CM_NAME already exists; expected a disposable cluster without it"
fi
if [ -n "$(k get crd selfservicekrateoes.composition.krateo.io --ignore-not-found -o name)" ]; then
  [ "$(k get crd selfservicekrateoes.composition.krateo.io -o jsonpath='{.metadata.labels.capacity-proof\.krateo\.io/test}')" = "true" ] \
    || die "a real selfservicekrateoes CRD exists on this cluster; refusing to replace it"
fi
existing=$(h list -n kyverno --filter '^kyverno$' --output json)
if [ "$existing" != "[]" ] && ! grep -q "\"chart\":\"kyverno-${KYVERNO_CHART_VERSION}\"" <<<"$existing"; then
  die "a different kyverno release is installed in namespace kyverno: $existing"
fi
ok "cluster is disposable-shaped"

# --- install --------------------------------------------------------------------------------
step "install Kyverno ${KYVERNO_CHART_VERSION}"
h upgrade --install kyverno kyverno --repo "$KYVERNO_REPO" --version "$KYVERNO_CHART_VERSION" \
  --namespace kyverno --create-namespace --wait --timeout 10m >/dev/null
ok "kyverno installed"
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

step "install the test SelfserviceKrateo CRD"
k apply -f - >/dev/null <<'EOF'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: selfservicekrateoes.composition.krateo.io
  labels:
    capacity-proof.krateo.io/test: "true"
spec:
  group: composition.krateo.io
  scope: Namespaced
  names:
    kind: SelfserviceKrateo
    listKind: SelfserviceKrateoList
    plural: selfservicekrateoes
    singular: selfservicekrateo
  versions:
    - name: v0-2-47
      served: true
      storage: false
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              x-kubernetes-preserve-unknown-fields: true
    - name: v0-2-48
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              x-kubernetes-preserve-unknown-fields: true
EOF
k wait --for=condition=Established crd/selfservicekrateoes.composition.krateo.io --timeout=60s >/dev/null
ok "CRD established (v0-2-47, v0-2-48)"

step "install the tenant-capacity chart"
# The chart carries the CHART_VERSION placeholder, which the release workflow stamps; stamp
# a copy the same way.
cp -R "$CHART_SRC" "$WORK/chart"
sed "s/CHART_VERSION/0.0.0-proof/" "$CHART_SRC/Chart.yaml" > "$WORK/chart/Chart.yaml"
h upgrade --install tenant-capacity "$WORK/chart" --namespace "$CM_NS" --create-namespace --wait >/dev/null
h template tenant-capacity "$WORK/chart" --show-only templates/policy.yaml > "$WORK/policy.yaml"
ok "chart installed"

policy_ready() { [ "$(k get validatingpolicies.policies.kyverno.io "$POLICY" -o jsonpath='{.status.conditionStatus.ready}' 2>/dev/null)" = "true" ]; }
webhook_registered() { k get validatingwebhookconfigurations -o json | grep -q '"selfservicekrateoes"'; }
can_list() { [ "$(k auth can-i list selfservicekrateoes.composition.krateo.io --all-namespaces --as=system:serviceaccount:kyverno:kyverno-admission-controller)" = "yes" ]; }
can_get_cm() { [ "$(k auth can-i get "configmaps/$CM_NAME" -n "$CM_NS" --as=system:serviceaccount:kyverno:kyverno-admission-controller)" = "yes" ]; }
eventually 120 policy_ready || die "ValidatingPolicy $POLICY never became ready: $(k get validatingpolicies.policies.kyverno.io "$POLICY" -o jsonpath='{.status}')"
ok "policy ready"
eventually 120 webhook_registered || die "Kyverno never registered a webhook for selfservicekrateoes"
ok "webhook registered for selfservicekrateoes"
eventually 60 can_list || die "kyverno-admission-controller cannot list selfservicekrateoes (aggregation)"
eventually 60 can_get_cm || die "kyverno-admission-controller cannot get $CM_NS/$CM_NAME"
ok "admission controller RBAC aggregated"

for ns in "$NS_A" "$NS_B" "$NS_C"; do
  k create namespace "$ns" --dry-run=client -o yaml | k apply -f - >/dev/null
done

# --- helpers --------------------------------------------------------------------------------
# create <ns> <name> <version> [finalizer]: prints kubectl's output, returns its status.
create() { # names are quoted: YAML 1.1 reads a bare y, n, yes, no, on or off as a boolean
  local fin=""
  [ -n "${4:-}" ] && fin="  finalizers: [\"$4\"]"
  k create -f - 2>&1 <<EOF
apiVersion: composition.krateo.io/$3
kind: SelfserviceKrateo
metadata:
  name: "$2"
  namespace: "$1"
$fin
spec:
  instanceName: "$2"
EOF
}
expect_allowed() { # <desc> <ns> <name> <version> [finalizer]
  local desc=$1; shift
  local out
  out=$(create "$@") || die "$desc: create was refused: $out"
  ok "$desc"
}
expect_denied() { # <desc> <message> <ns> <name> <version>
  local desc=$1 msg=$2; shift 2
  local out
  if out=$(create "$@"); then
    die "$desc: create was ALLOWED: $out"
  fi
  grep -qF -- "$msg" <<<"$out" || die "$desc: denied, but without the expected message: $out"
  ok "$desc"
}
set_config() { # [value]; no argument = ConfigMap without the key
  if [ $# -eq 0 ]; then
    k -n "$CM_NS" create configmap "$CM_NAME" --from-literal=other-key=1 --dry-run=client -o yaml | k apply -f - >/dev/null
    # apply does not drop a key it did not set; replace the data outright
    k -n "$CM_NS" patch configmap "$CM_NAME" --type=json -p '[{"op":"replace","path":"/data","value":{"other-key":"1"}}]' >/dev/null
  else
    k -n "$CM_NS" create configmap "$CM_NAME" --from-literal="$CM_KEY=$1" --dry-run=client -o yaml | k apply -f - >/dev/null
    k -n "$CM_NS" patch configmap "$CM_NAME" --type=json -p "[{\"op\":\"replace\",\"path\":\"/data\",\"value\":{\"$CM_KEY\":\"$1\"}}]" >/dev/null
  fi
}
delete_obj() { k -n "$1" delete selfservicekrateoes.composition.krateo.io "$2" --wait=true >/dev/null; }

# --- (a) no cap -----------------------------------------------------------------------------
step "(a) no ConfigMap, then a ConfigMap without the key: no cap"
expect_allowed "no ConfigMap: create a (v0-2-47, finalizer)" "$NS_A" a v0-2-47 "$HOLD"
expect_allowed "no ConfigMap: create b (v0-2-48)" "$NS_B" b v0-2-48
expect_allowed "no ConfigMap: create x (3rd)" "$NS_C" x v0-2-48
set_config
expect_allowed "ConfigMap without $CM_KEY: create y (4th)" "$NS_C" y v0-2-48
delete_obj "$NS_C" x
delete_obj "$NS_C" y

# --- (b) at capacity ------------------------------------------------------------------------
step "(b) $CM_KEY=\"2\" with a and b running: the 3rd create is denied"
set_config 2
expect_denied "create c at 2 of 2" "$CAPACITY_MSG" "$NS_C" c v0-2-48

# --- (e) updates at capacity ----------------------------------------------------------------
step "(e) UPDATE at capacity is allowed"
k -n "$NS_A" label selfservicekrateoes.composition.krateo.io a capacity-proof=updated --overwrite >/dev/null \
  || die "label of a at capacity was refused"
k -n "$NS_B" patch selfservicekrateoes.composition.krateo.io b --type=merge -p '{"spec":{"touched":"yes"}}' >/dev/null \
  || die "spec patch of b at capacity was refused"
ok "label and spec patch at capacity allowed"

# --- (f) mutation check ---------------------------------------------------------------------
step "(f) mutation: a broken policy must let (b)'s create through"
create_allowed_then_delete() {
  if create "$NS_C" c v0-2-48 >/dev/null; then delete_obj "$NS_C" c; return 0; fi
  return 1
}
create_denied_with_capacity_msg() {
  local out
  if out=$(create "$NS_C" c v0-2-48); then delete_obj "$NS_C" c; return 1; fi
  grep -qF -- "$CAPACITY_MSG" <<<"$out"
}
mutate() { # <name> <sed expression>
  local name=$1 expr=$2
  sed "$expr" "$WORK/policy.yaml" > "$WORK/mutant.yaml"
  cmp -s "$WORK/policy.yaml" "$WORK/mutant.yaml" && die "mutant '$name' is identical to the policy: the sed did not apply"
  k apply -f "$WORK/mutant.yaml" >/dev/null
  eventually 90 create_allowed_then_delete || die "mutant '$name' survived: (b) still denied with the policy broken"
  ok "mutant '$name' killed: (b) fails without it"
  k apply -f "$WORK/policy.yaml" >/dev/null
  eventually 90 create_denied_with_capacity_msg || die "after restoring the policy, (b) is not denied again"
  ok "policy restored: (b) denied again"
}
mutate "comparison inverted" 's/variables\.count < variables\.limit/variables.count >= variables.limit/'
mutate "Deny removed (Audit)" 's/validationActions: \[Deny\]/validationActions: [Audit]/'

# --- (c) deleting frees a slot ---------------------------------------------------------------
step "(c) deleting one frees a slot"
k -n "$NS_A" delete selfservicekrateoes.composition.krateo.io a --wait=false >/dev/null
[ -n "$(k -n "$NS_A" get selfservicekrateoes.composition.krateo.io a -o jsonpath='{.metadata.deletionTimestamp}')" ] \
  || die "a should still be listed with a deletionTimestamp (finalizer $HOLD)"
ok "a is being deleted (deletionTimestamp set, still listed)"
expect_allowed "create c while a is being deleted (1 of 2 counted)" "$NS_C" c v0-2-48
expect_denied "create d at 2 of 2 again (a not counted, b and c are)" "$CAPACITY_MSG" "$NS_A" d v0-2-48
k -n "$NS_A" patch selfservicekrateoes.composition.krateo.io a --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null
k -n "$NS_A" wait --for=delete selfservicekrateoes.composition.krateo.io/a --timeout=60s >/dev/null
delete_obj "$NS_C" c
expect_allowed "after deleting c outright, create c2" "$NS_C" c2 v0-2-48
expect_denied "and the next create is denied at 2 of 2" "$CAPACITY_MSG" "$NS_A" d v0-2-48

# --- (d) invalid admin value ----------------------------------------------------------------
step "(d) an invalid $CM_KEY fails closed"
for v in abc 0 ""; do
  set_config "$v"
  expect_denied "$CM_KEY=\"$v\": create denied as invalid config" "$INVALID_MSG" "$NS_A" d v0-2-48
done
k -n "$NS_B" label selfservicekrateoes.composition.krateo.io b capacity-proof=invalid-config --overwrite >/dev/null \
  || die "update of b was refused under an invalid config"
ok "UPDATE still allowed under an invalid config"

# --- the cap lifts when the key goes ---------------------------------------------------------
step "removing $CM_KEY lifts the cap"
set_config
expect_allowed "key absent: create d (3rd)" "$NS_A" d v0-2-48

echo
echo "ALL CHECKS PASSED on $CTX"
