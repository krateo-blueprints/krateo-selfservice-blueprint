# Shared helpers for the spikes. Sourced, never run. No `set -x` anywhere: a secret may be in a variable.
FAILS=0
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS+1)); }
step() { echo; echo "=== $* ==="; }
note() { echo "NOTE: $*"; }
trim() { head -c "${1:-600}"; }
summary() { echo; echo "=== SUMMARY: $FAILS failed assertion(s) ==="; [ "$FAILS" -eq 0 ]; }

SAAS_SHA=ae6510d3c3287bae15fa6c9c7a19eb9bd6e43c7f
KYVERNO_VERSION=3.9.2

# waitFor <seconds> <cmd...>: re-run cmd (quietly) until it succeeds.
waitFor() { local n=$1; shift; local t0=$SECONDS; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -lt "$n" ] || return 1; sleep 2; done; }

policy_probe() {   # VALID|INVALID: a server-side dry run of a trivial ValidatingPolicy
  local expr=true; [ "$1" = INVALID ] && expr='object.foo(('
  cat <<YAML | kubectl apply --dry-run=server -f - 2>&1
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
  local d t0=$SECONDS
  for d in kyverno-admission-controller kyverno-background-controller kyverno-cleanup-controller kyverno-reports-controller; do
    kubectl -n kyverno rollout status "deployment/$d" --timeout=180s >/dev/null 2>&1 && pass "$d is rolled out" || { fail "$d did not roll out within 180s"; return 1; }
  done
  waitFor 90 bash -c "kubectl -n kyverno get endpointslices -l kubernetes.io/service-name=kyverno-svc -o jsonpath='{.items[*].endpoints[*].conditions.ready}' | grep -q true" \
    && pass "kyverno-svc has a ready endpoint" || { fail "kyverno-svc has no ready endpoint within 90s"; return 1; }
  local n=0 out
  until out=$(policy_probe VALID); do n=$((n+1)); [ $((SECONDS-t0)) -lt 240 ] || { fail "the policy webhook did not accept a valid dry-run within 240s: $(trim 300 <<<"$out")"; return 1; }; sleep 2; done
  pass "a valid policy is accepted by a server-side dry run (after $n refused probes)"
  out=$(policy_probe INVALID); grep -q "denied the request" <<<"$out" \
    && pass "a planted invalid-CEL policy is refused by Kyverno's webhook" || { fail "invalid-CEL policy was not refused: $(trim 300 <<<"$out")"; return 1; }
}

install_kyverno() {
  if helm -n kyverno status kyverno >/dev/null 2>&1; then note "kyverno already installed"; return 0; fi
  curl -fsSL "https://raw.githubusercontent.com/krateo-platformops/saas/$SAAS_SHA/policies/kyverno/kyverno-values.yaml" -o "$WORK/kyverno-values.yaml" || { fail "fetch saas kyverno values"; return 1; }
  # The grants this spike's policies need, aggregated into Kyverno's controllers BEFORE any policy exists (Kyverno checks them at policy creation).
  kubectl apply -f - <<'YAML' >/dev/null
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: spike-kyverno-background, labels: {rbac.kyverno.io/aggregate-to-background-controller: "true"}}
rules:
  - {apiGroups: [batch], resources: [jobs], verbs: [get, list, watch]}
  - {apiGroups: [""], resources: [configmaps], verbs: [get, list, watch, create, update, patch]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: spike-kyverno-admission, labels: {rbac.kyverno.io/aggregate-to-admission-controller: "true"}}
rules:
  - {apiGroups: [batch], resources: [jobs], verbs: [get, list, watch]}
  - {apiGroups: [""], resources: [configmaps], verbs: [get, list, watch]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: spike-kyverno-reports, labels: {rbac.kyverno.io/aggregate-to-reports-controller: "true"}}
rules:
  - {apiGroups: [batch], resources: [jobs], verbs: [get, list, watch]}
  - {apiGroups: [""], resources: [configmaps], verbs: [get, list, watch]}
YAML
  helm upgrade --install kyverno "oci://ghcr.io/kyverno/charts/kyverno" --version "$KYVERNO_VERSION" -n kyverno --create-namespace \
    -f "$WORK/kyverno-values.yaml" --wait --timeout 8m >"$WORK/kyverno-install.log" 2>&1 \
    && pass "Kyverno chart $KYVERNO_VERSION installed with the platform values (saas @ ${SAAS_SHA:0:7})" || { tail -8 "$WORK/kyverno-install.log"; fail "kyverno install"; return 1; }
  echo "app image: $(kubectl -n kyverno get deploy kyverno-background-controller -o jsonpath='{.spec.template.spec.containers[0].image}')"
}
