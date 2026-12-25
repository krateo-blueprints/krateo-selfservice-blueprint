#!/usr/bin/env bash
# The blast radius of the two fail-closed guards, live, on a disposable kind cluster: Kyverno chart 3.9.2, this tree's
# blueprint-rollout chart (its three policies and the guarded ConfigMap), and the namespace guard of blueprint-sandbox
# (rendered from this tree).
#
#   usage: SCRATCH=<empty dir for the kubeconfig> bash blueprint-rollout/hack/kind-scope.sh      (CI: lint.yaml, job policy-scope-live)
#
# What it proves, each assertion failing the run on a mismatch:
#   1. The generated ValidatingWebhookConfigurations carry the scope (match conditions, namespaceSelector, objectSelector) of
#      both guards, and of a label-scoped probe policy (the shape a ConfigMap descriptor policy uses). The webhooks are dumped.
#   2. With Kyverno's admission controller gone but its webhook configurations in place (a graceful scale-to-0 deletes them, so they are re-applied), a write outside the scope succeeds (an unrelated Namespace, an unrelated
#      ConfigMap, a ConfigMap named like the guarded one in another namespace) and a write in scope is refused.
#      A planted control, an unscoped Fail policy on one namespace, is refused in the same outage: the test can fail.
#   3. With Kyverno up, every forgery of a run namespace is still refused with the guard's message (name prefix alone, each stamp
#      alone, and the old object: delete, strip the stamp).
#   4. The guarded ConfigMap is created by the chart, and a key written to it survives `helm upgrade`.
# One script holds the life of the cluster: kind create, the checks, kind delete (a trap). Every kubectl and helm call names
# --kubeconfig and --context; the default kubeconfig is never read or written. No Secret is read, no login is made.
set -uo pipefail
: "${SCRATCH:?an empty scratch directory for the kubeconfig}"
HERE=$(cd "$(dirname "$0")/../.." && pwd)
NAME=${NAME:-bpscope}
KC="$SCRATCH/kubeconfig"; CTX="kind-$NAME"
k() { kubectl --kubeconfig "$KC" --context "$CTX" "$@"; }
h() { helm --kubeconfig "$KC" --kube-context "$CTX" "$@"; }
ADM() { k --as=admin-a --as-group=admins --as-group=system:masters "$@"; }   # an approver that may write ConfigMaps
BG() { k --as=system:serviceaccount:kyverno:kyverno-background-controller --as-group=system:masters "$@"; }
N=0 FAILS=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
step() { echo; echo "== $* =="; }
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
cleanup() {
  rc=$?
  echo; echo "== delete the cluster $NAME =="
  kind delete cluster --name "$NAME" 2>&1 | tail -2
  if kind get clusters 2>/dev/null | grep -qx "$NAME"; then echo "FAIL  cluster $NAME still exists"; rc=1; else echo "PASS  cluster $NAME is gone"; fi
  [ "$FAILS" = 0 ] || rc=1
  echo; echo "$N checks, $FAILS failed"
  exit "$rc"
}
trap cleanup EXIT
command -v kind >/dev/null && command -v helm >/dev/null && command -v kubectl >/dev/null && command -v python3 >/dev/null || { echo "need kind, helm, kubectl and python3"; exit 2; }
S=$(mktemp -d); export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
for c in blueprint-rollout blueprint-sandbox; do cp -R "$HERE/$c" "$S/$c"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$S/$c/Chart.yaml"; done

# try LABEL WANT(allow|deny) [MSG] -- cmd...   (MSG: a substring the refusal must contain)
try() {
  local label=$1 want=$2 msg=""; shift 2
  [ "$1" = "--msg" ] && { msg=$2; shift 2; }
  [ "$1" = "--" ] && shift
  local out rc got=allow; out=$("$@" 2>&1); rc=$?
  [ $rc -ne 0 ] && got=deny
  if [ "$got" != "$want" ]; then fail "$label (got $got, want $want): $(head -c 300 <<<"$out")"; return; fi
  if [ -n "$msg" ] && ! grep -qF -- "$msg" <<<"$out"; then fail "$label (refused, but not with '$msg'): $(head -c 300 <<<"$out")"; return; fi
  pass "$label [$got]${msg:+ with '$msg'}"
}
nsyaml() { printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n%s\n' "$1" "$2"; }
cmyaml() { printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: %s\n  namespace: %s\n  labels:\n    krateo.io/blueprint-descriptor: "%s"\n' "$1" "$2" "$3"; }
create_ns() { nsyaml "$1" "$2" | k create -f -; }
create_cm() { cmyaml "$1" "$2" "$3" | k create -f -; }
policy_ready() { [ "$(k get validatingpolicies.policies.kyverno.io "$1" -o jsonpath='{.status.conditionStatus.ready}')" = true ]; }
# the generated webhook of a policy: the one whose name or path names it. Prints its JSON.
webhook_of() {
  k get validatingwebhookconfigurations -o json | python3 -c '
import json,sys
p=sys.argv[1]
for c in json.load(sys.stdin)["items"]:
  for w in c.get("webhooks",[]):
    if p in w["name"] or p in w["clientConfig"].get("service",{}).get("path",""):
      w["_config"]=c["metadata"]["name"]; print(json.dumps(w,sort_keys=True))' "$1"
}
have_webhook() { [ -n "$(webhook_of "$1")" ]; }
# jq-style check without jq: python expression over the webhook JSON `w`
wh_check() { webhook_of "$1" | python3 -c 'import json,sys; w=json.loads(sys.stdin.readline()); sys.exit(0 if eval(sys.argv[1]) else 1)' "$2"; }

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
  local d t0=$SECONDS out
  for d in kyverno-admission-controller kyverno-background-controller kyverno-cleanup-controller kyverno-reports-controller; do
    k -n kyverno rollout status "deployment/$d" --timeout=180s >/dev/null 2>&1 && pass "$d is rolled out" || { fail "$d did not roll out within 180s"; return 1; }
  done
  until out=$(policy_probe VALID); do [ $((SECONDS-t0)) -lt 240 ] || { fail "the policy-validation webhook did not answer within 240s: $(head -c 300 <<<"$out")"; return 1; }; sleep 2; done
  pass "the policy-validation webhook answers"
}

step "0. The cluster and Kyverno chart 3.9.2"
kind create cluster --name "$NAME" --kubeconfig "$KC" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 180s > "$S/kind.log" 2>&1 || { tail -5 "$S/kind.log"; exit 1; }
h upgrade --install kyverno oci://ghcr.io/kyverno/charts/kyverno --version 3.9.2 -n kyverno --create-namespace --wait --timeout 8m > "$S/kyverno.log" 2>&1 \
  && pass "Kyverno chart 3.9.2 (app $(k -n kyverno get deploy kyverno-admission-controller -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*://'))" || { tail -5 "$S/kyverno.log"; fail "Kyverno install"; exit 1; }
# Kyverno serves, not only installed: the admission controller, its Service endpoint and the policy webhook (hack/wait-kyverno-ready.sh)
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/hack/wait-kyverno-ready.sh" kubectl --kubeconfig "$KC" --context "$CTX" || exit 1
kyverno_ready || exit 1
k create ns krateo-system >/dev/null; k create ns other >/dev/null; k create ns ctl >/dev/null
k create ns probe-in >/dev/null; k label ns probe-in probe-scope=yes >/dev/null
# a run namespace that exists BEFORE the guard (cluster-admin cannot create one afterwards), for the old-object cases
k create ns bp-sbx-old >/dev/null; k label ns bp-sbx-old krateo.io/sandbox-run-id=r1 >/dev/null

step "1. Install the guards (this tree) and the probe policies"
h upgrade --install blueprint-rollout "$S/blueprint-rollout" -n kyverno --wait --timeout 5m > "$S/rollout.log" 2>&1 \
  && pass "blueprint-rollout from this tree" || { tail -8 "$S/rollout.log"; fail "rollout install"; exit 1; }
h template sandbox "$S/blueprint-sandbox" --show-only templates/namespace-guard.yaml | k apply -f - >/dev/null \
  && pass "blueprint-sandbox namespace guard from this tree" || { fail "namespace guard apply"; exit 1; }
cat <<'YAML' | k apply -f - >/dev/null
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata: {name: scope-probe}
spec:
  validationActions: [Deny]
  failurePolicy: Fail
  evaluation: {admission: {enabled: true}, background: {enabled: false}}
  autogen: {validatingAdmissionPolicy: {enabled: false}}
  matchConstraints:
    namespaceSelector: {matchLabels: {probe-scope: "yes"}}
    objectSelector: {matchLabels: {krateo.io/blueprint-descriptor: "true"}}
    resourceRules: [{apiGroups: [""], apiVersions: [v1], operations: [CREATE, UPDATE], resources: [configmaps]}]
  validations: [{expression: "false", message: "scope-probe: denied"}]
---
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata: {name: scope-control}
spec:
  validationActions: [Deny]
  failurePolicy: Fail
  evaluation: {admission: {enabled: true}, background: {enabled: false}}
  autogen: {validatingAdmissionPolicy: {enabled: false}}
  matchConstraints:
    namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: ctl}}
    resourceRules: [{apiGroups: [""], apiVersions: [v1], operations: [CREATE, UPDATE], resources: [configmaps]}]
  validations: [{expression: "true", message: "scope-control: never denies by itself"}]
YAML
for p in krateo-sandbox-namespace krateo-blueprint-rollout scope-probe scope-control; do
  waitFor 90 policy_ready "$p" && pass "policy $p is ready" || fail "policy $p is not ready"
  waitFor 90 have_webhook "$p" && pass "policy $p has a generated webhook" || fail "policy $p has no generated webhook"
done

step "2. The generated ValidatingWebhookConfigurations carry the scope"
for p in krateo-sandbox-namespace krateo-blueprint-rollout scope-probe scope-control; do
  echo "--- webhook of $p"; webhook_of "$p" | python3 -c 'import json,sys; [print(json.dumps(json.loads(l),indent=1,sort_keys=True)) for l in sys.stdin]'
done
wh_check krateo-sandbox-namespace 'w["failurePolicy"]=="Fail" and any(m["name"]=="protected-namespace" and "bp-sbx-" in m["expression"] and "oldObject" in m["expression"] for m in w.get("matchConditions",[]))' \
  && pass "sandbox guard webhook: Fail, with the protected-namespace match condition on object and oldObject" || fail "sandbox guard webhook lacks the match condition"
wh_check krateo-blueprint-rollout 'w["failurePolicy"]=="Fail" and w.get("namespaceSelector",{}).get("matchLabels")=={"kubernetes.io/metadata.name":"krateo-system"} and any(m["expression"]=="request.name == \"blueprint-rollout\"" for m in w.get("matchConditions",[]))' \
  && pass "rollout guard webhook: Fail, namespaceSelector krateo-system, name match condition" || fail "rollout guard webhook lacks the namespaceSelector or the name condition"
wh_check scope-probe 'w.get("objectSelector",{}).get("matchLabels")=={"krateo.io/blueprint-descriptor":"true"} and w.get("namespaceSelector",{}).get("matchLabels")=={"probe-scope":"yes"}' \
  && pass "label-scoped policy: objectSelector and namespaceSelector are both in the generated webhook" || fail "objectSelector or namespaceSelector was NOT propagated to the webhook"

step "3. Kyverno up: forgeries of a run namespace are refused with the guard's message"
G="blueprint-sandbox: sandbox namespaces and their run stamps are set by the platform only."
try "name prefix alone (no label)" deny --msg "$G" -- create_ns bp-sbx-forged ""
try "run-id label alone (no prefix)" deny --msg "$G" -- create_ns lbl-forged $'  labels:\n    krateo.io/sandbox-run-id: r9'
try "blueprint label alone" deny --msg "$G" -- create_ns lbl2-forged $'  labels:\n    krateo.io/sandbox-blueprint: web'
try "krateo.io/blueprint annotation alone" deny --msg "$G" -- create_ns ann-forged $'  annotations:\n    krateo.io/blueprint: web'
try "chart-digest annotation alone" deny --msg "$G" -- create_ns dig-forged $'  annotations:\n    krateo.io/chart-digest: sha256:aa'
try "tenant-username sandbox-test alone" deny --msg "$G" -- create_ns ten-forged $'  annotations:\n    krateo.io/tenant-username: sandbox-test'
try "delete a run namespace (old object in scope)" deny --msg "$G" -- k delete ns bp-sbx-old
try "strip the stamp off a run namespace (old object in scope)" deny --msg "$G" -- k label ns bp-sbx-old krateo.io/sandbox-run-id-
try "an unrelated namespace is created" allow -- create_ns up-unrelated ""
try "a tenant namespace (another tenant-username) is created" allow -- create_ns up-tenant $'  annotations:\n    krateo.io/tenant-username: alice'
try "descriptor-labelled ConfigMap in the probe namespace is refused by the probe policy" deny --msg "scope-probe: denied" -- create_cm up-d probe-in true
try "unlabelled ConfigMap in the probe namespace is admitted" allow -- create_cm up-e probe-in false

step "4. The outage: Kyverno's admission controller is gone and its webhook configurations are still there"
# A graceful stop is not an outage: when the admission controller is scaled to 0, Kyverno deletes its own webhook
# configurations (kyverno-resource-validating-webhook-cfg disappears) and every policy fails open. A crash, a node loss or
# an unready Kyverno leaves the configurations in place. So the configuration is saved, the admission controller scaled to 0
# and, once its pods are gone, the saved configuration applied again: dead pods, no stale connection, webhooks in place.
k get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg -o json | python3 -c '
import json,sys
o=json.load(sys.stdin); m=o["metadata"]
for f in ("uid","resourceVersion","creationTimestamp","generation","managedFields","ownerReferences"): m.pop(f,None)
json.dump(o,sys.stdout)' > "$S/vwc.json"
k -n kyverno scale deploy kyverno-admission-controller --replicas=0 >/dev/null
waitFor 90 bash -c "[ -z \"\$(kubectl --kubeconfig $KC --context $CTX -n kyverno get pods -l app.kubernetes.io/component=admission-controller -o name)\" ]" \
  && pass "no admission controller pod is left" || fail "the admission controller pods did not go away"
echo "after the graceful stop, Kyverno's own configurations: $(k get validatingwebhookconfigurations -o name | tr '\n' ' ')"
k apply -f "$S/vwc.json" >/dev/null && pass "the saved webhook configuration is back in place" || fail "could not re-apply the saved webhook configuration"
[ -n "$(webhook_of scope-control)" ] && [ -n "$(webhook_of krateo-sandbox-namespace)" ] && [ -n "$(webhook_of krateo-blueprint-rollout)" ] \
  && pass "the generated webhooks are configured during the outage" || fail "a generated webhook is missing: the outage is not the one under test"
W="failed calling webhook"
echo "-- diagnostics: what the API server sees during the outage"
k get validatingwebhookconfigurations
for p in krateo-sandbox-namespace scope-control; do echo "webhook $p now:"; webhook_of "$p" | python3 -c 'import json,sys; [print(json.dumps({x:json.loads(l).get(x) for x in ("name","failurePolicy","timeoutSeconds")})) for l in sys.stdin]'; done
W="failed calling webhook"
# Wait until the control namespace is refused by the dead webhook (the outage is effective, the control can fail).
outage_effective() { k -n ctl delete cm settle --ignore-not-found >/dev/null 2>&1; local o; o=$(k -n ctl create cm settle 2>&1); grep -qF "$W" <<<"$o"; }
waitFor 60 outage_effective && pass "the dead webhook now refuses writes in the control namespace (the outage is effective)" || fail "the outage never became effective"
echo "-- out of scope: must succeed"
try "create an unrelated namespace" allow -- create_ns out-unrelated ""
try "label an unrelated namespace" allow -- k label ns other probe=1 --overwrite
try "create a tenant namespace" allow -- create_ns out-tenant $'  annotations:\n    krateo.io/tenant-username: alice'
try "delete an unrelated namespace" allow -- k delete ns out-unrelated --wait=false
try "write an unrelated ConfigMap in krateo-system" allow -- k -n krateo-system create cm unrelated
try "write a ConfigMap named blueprint-rollout in another namespace" allow -- k -n other create cm blueprint-rollout
try "label-scoped probe: unlabelled ConfigMap in the selected namespace" allow -- create_cm out-b probe-in false
try "label-scoped probe: labelled ConfigMap in a non-selected namespace" allow -- create_cm out-c other true
echo "-- in scope: must be refused, by the unavailable webhook"
try "create a run namespace by name" deny --msg "$W" -- create_ns bp-sbx-out ""
try "create a namespace with a stamp label" deny --msg "$W" -- create_ns out-lbl $'  labels:\n    krateo.io/sandbox-run-id: r9'
try "delete a run namespace (old object)" deny --msg "$W" -- k delete ns bp-sbx-old
try "write the guarded ConfigMap krateo-system/blueprint-rollout (still the chart's own, existing)" deny --msg "$W" -- k -n krateo-system patch cm blueprint-rollout --type merge -p '{"data":{"web.stage":"platform"}}'
try "label-scoped probe: labelled ConfigMap in the selected namespace" deny --msg "$W" -- create_cm out-d probe-in true
echo "-- planted control: an unscoped Fail policy on one namespace is refused in the same outage"
try "control: ConfigMap in the namespace the unscoped control policy guards" deny --msg "$W" -- k -n ctl create cm control

step "5. Kyverno back; the guarded ConfigMap survives helm upgrade"
k -n kyverno scale deploy kyverno-admission-controller --replicas=1 >/dev/null
kyverno_ready && pass "Kyverno is back" || fail "Kyverno did not come back"
for p in krateo-sandbox-namespace krateo-blueprint-rollout; do waitFor 90 policy_ready "$p" || fail "policy $p is not ready again"; done
sleep 5
waitFor 90 bash -c "kubectl --kubeconfig $KC --context $CTX -n kyverno get endpointslices -l kubernetes.io/service-name=kyverno-svc -o jsonpath='{.items[*].endpoints[*].conditions.ready}' | grep -q true"
[ "$(k -n krateo-system get cm blueprint-rollout -o jsonpath='{.metadata.annotations.helm\.sh/resource-policy}')" = keep ] \
  && pass "the chart created krateo-system/blueprint-rollout, kept on uninstall" || fail "krateo-system/blueprint-rollout is missing or not kept"
try "an approver writes web.stage through the guard" allow -- ADM -n krateo-system patch cm blueprint-rollout --type merge -p '{"data":{"web.stage":"platform"}}'
try "the platform identity writes web.last-test through the guard" allow -- BG -n krateo-system patch cm blueprint-rollout --type merge -p '{"data":{"web.last-test":"Failed;r1;2026-12-08T00:00:00Z"}}'
data_of() { k -n krateo-system get cm blueprint-rollout -o jsonpath="{.data.$1}"; }
[ "$(data_of web\\.stage)" = platform ] && [ "$(data_of web\\.last-test)" = "Failed;r1;2026-12-08T00:00:00Z" ] && pass "both keys are written" || fail "keys not written"
h upgrade blueprint-rollout "$S/blueprint-rollout" -n kyverno --wait --timeout 5m > "$S/up1.log" 2>&1 && pass "helm upgrade (same values)" || { tail -5 "$S/up1.log"; fail "helm upgrade"; }
h upgrade blueprint-rollout "$S/blueprint-rollout" -n kyverno --reuse-values --set 'reservedNames={x}' --wait --timeout 5m > "$S/up2.log" 2>&1 && pass "helm upgrade (changed values)" || { tail -5 "$S/up2.log"; fail "helm upgrade 2"; }
echo "data after the upgrades: $(k -n krateo-system get cm blueprint-rollout -o jsonpath='{.data}')"
[ "$(data_of web\\.stage)" = platform ] && [ "$(data_of web\\.last-test)" = "Failed;r1;2026-12-08T00:00:00Z" ] \
  && pass "the written keys survive helm upgrade" || fail "a written key was lost by helm upgrade"
