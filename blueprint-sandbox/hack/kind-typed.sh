#!/usr/bin/env bash
# The typed test values, live, on a disposable local kind cluster: Kyverno chart 3.9.2, blueprint-rollout and this chart, both from the working
# tree, both with valuesGuard.enabled, this chart with runner.mode real. WRITTEN, NOT YET RUN (the Kyverno CLI cannot prove these; see
# docs/blueprint-sandbox.md "A run with typed values").
#
#   usage: SCRATCH=<empty dir for the kubeconfig> ~/krateo/heavy.sh bash hack/kind-typed.sh
#
# Same life cycle and safety as hack/kind-l1.sh: one script creates the cluster, checks, deletes it (a trap that also verifies it is gone), every
# kubectl and helm call names --kubeconfig and --context, the default kubeconfig is never touched, no Secret is read. The real runner image is
# NOT pulled into the cluster here (the runner Job may sit in ImagePullBackOff): nothing below needs a verdict. What it proves is the
# admission side: the guard and the stamps, the create right, the generated copy and the namespace stamp and its fixedness, the reason guard,
# the platform-only keys, the approval rule (the platform's identity is impersonated to write the tested key a verdict would write) and the marker.
#
# Users are impersonated: admin-a and admin-b are rollout approvers (group admins); gold-admin is an approver in the step-up group
# (krateo:loa:2); alice is in group tenants, no approver.
set -uo pipefail
: "${SCRATCH:?an empty scratch directory for the kubeconfig}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
NAME=${NAME:-bpsbx-typed}
KC="$SCRATCH/kubeconfig"; CTX="kind-$NAME"
STEPUP=krateo:loa:2
k() { kubectl --kubeconfig "$KC" --context "$CTX" "$@"; }
h() { helm --kubeconfig "$KC" --kube-context "$CTX" "$@"; }
A() { k --as=admin-a --as-group=admins "$@"; }                         # approver, no step-up
G() { k --as=gold-admin --as-group=admins --as-group="$STEPUP" "$@"; } # approver with the step-up
B() { k --as=admin-b --as-group=admins --as-group="$STEPUP" "$@"; }    # second approver, with the step-up
T() { k --as=alice --as-group=tenants "$@"; }
P() { k --as=system:serviceaccount:kyverno:kyverno-background-controller "$@"; }   # the platform: what writes the tested keys
N=0 FAILS=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
contains() { if grep -qF -- "$2" <<<"$1"; then pass "$3"; else fail "$3 (no '$2' in: $(head -c 400 <<<"$1"))"; fi; }
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
step() { echo; echo "== $* =="; }
cleanup() {
  rc=$?
  echo; echo "== delete the cluster $NAME =="
  kind delete cluster --name "$NAME" 2>&1 | tail -2
  if kind get clusters 2>/dev/null | grep -qx "$NAME" || docker ps -a --format '{{.Names}}' | grep -q "^$NAME-"; then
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
DIG=sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
RECNS=krateo-blueprint-records
sha() { printf '%s' "$1" | shasum -a 256 | cut -d' ' -f1; }
# values NAME DOC [USER_FN]: write the typed values ConfigMap (create, else replace) as the given user (default G); prints the API server's answer
values() {
  local who=${3:-G}
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: blueprint-sandbox-values-%s, namespace: %s}\ndata:\n  values.yaml: |\n%s\n' "$1" "$RECNS" "$(sed 's/^/    /' <<<"$2")" > "$S/values-$1.yaml"
  if "$who" -n "$RECNS" get cm "blueprint-sandbox-values-$1" >/dev/null 2>&1; then "$who" replace -f "$S/values-$1.yaml" 2>&1; else "$who" create -f "$S/values-$1.yaml" 2>&1; fi
}
vget() { k -n "$RECNS" get cm "blueprint-sandbox-values-$1" -o jsonpath="$2" 2>/dev/null; }
rollout() { k -n krateo-system get cm blueprint-rollout -o json | python3 -c "import json,sys;print(json.load(sys.stdin).get('data',{}).get(sys.argv[1],''))" "$1"; }
record() {
  cat <<YAML | A apply -f - >/dev/null
apiVersion: v1
kind: ConfigMap
metadata: {name: blueprint-record-$1, namespace: $RECNS}
data: {registered.by: admin-a, registered.at: "2026-12-05T08:00:00Z", chart.url: "oci://example/$1", chart.version: 1.0.0, chart.digest: $DIG, chart.by: admin-a, chart.at: "2026-12-05T08:00:00Z"}
YAML
  A -n "$RECNS" patch cm "blueprint-record-$1" --type merge -p "{\"data\":{\"validated.version\":\"1.0.0\",\"validated.digest\":\"$DIG\",\"validated.by\":\"admin-a\",\"validated.at\":\"2026-12-05T08:30:00Z\"}}" >/dev/null
}
runns() { k get ns -o jsonpath='{range .items[?(@.metadata.labels.krateo\.io/sandbox-run)]}{.metadata.name}{"\n"}{end}' 2>/dev/null | head -1; }

step "0. The cluster and what is installed"
kind create cluster --name "$NAME" --kubeconfig "$KC" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 180s > "$S/kind.log" 2>&1 || { tail -5 "$S/kind.log"; fail "kind create"; exit 1; }
[ "$(k config current-context)" = "$CTX" ] && pass "context $CTX" || fail "context"
h upgrade --install kyverno oci://ghcr.io/kyverno/charts/kyverno --version 3.9.2 -n kyverno --create-namespace --wait --timeout 8m > "$S/kyverno.log" 2>&1 \
  && pass "Kyverno chart 3.9.2" || { tail -5 "$S/kyverno.log"; fail "Kyverno install"; exit 1; }
k create ns krateo-system >/dev/null 2>&1
h upgrade --install blueprint-rollout "$S/rollout" -n kyverno --wait --set valuesGuard.enabled=true > "$S/rollout.log" 2>&1 \
  && pass "blueprint-rollout (working tree, valuesGuard on)" || { tail -5 "$S/rollout.log"; fail "rollout install"; exit 1; }
k -n krateo-system get cm blueprint-rollout >/dev/null 2>&1 || k -n krateo-system create cm blueprint-rollout >/dev/null
# the real runner needs the API server's and the denied ranges (documentation addresses here) and ClickHouse's namespace selector (ci/render-values.yaml)
h upgrade --install blueprint-sandbox "$S/chart" -n kyverno --wait -f "$HERE/ci/render-values.yaml" --set runner.mode=real --set valuesGuard.enabled=true --set "valuesGuard.stepUpGroup=$STEPUP" \
  --set 'networkPolicy.apiServerCIDRs={192.0.2.1/32}' --set 'networkPolicy.egressDenyCIDRs={10.0.0.0/8}' --set 'networkPolicy.dnsCIDRs={192.0.2.53/32}' \
  --set networkPolicy.denyLoadBalancerAddresses=false --set teardownSchedule="0 0 1 1 *" > "$S/sbx.log" 2>&1 \
  && pass "blueprint-sandbox (working tree, real runner, valuesGuard on)" || { tail -5 "$S/sbx.log"; fail "sandbox install"; exit 1; }
# the guard is in force when it REFUSES, not when its object exists
for _ in $(seq 1 60); do o=$(T -n "$RECNS" create cm blueprint-sandbox-values-zz --from-literal=values.yaml=a=1 2>&1); grep -qF "blueprint-sandbox-values" <<<"$o" && break; sleep 2; done
contains "$o" "blueprint-sandbox-values" "the values guard is in force (its refusal was served)"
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
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: harness-rollout, namespace: krateo-system}
rules: [{apiGroups: [""], resources: [configmaps], verbs: [get, update, patch]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: harness-rollout, namespace: krateo-system}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: harness-rollout}
subjects: [{apiGroup: rbac.authorization.k8s.io, kind: Group, name: admins}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: harness-tenants, namespace: krateo-sandbox}
rules: [{apiGroups: [""], resources: [configmaps], verbs: [create, get, list]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: harness-tenants, namespace: krateo-sandbox}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: harness-tenants}
subjects: [{apiGroup: rbac.authorization.k8s.io, kind: Group, name: tenants}]
YAML
record web; record api

step "1. Who may write the values, and what they may hold (real hash.sha256 and yaml.parse in the admission controller)"
o=$(values web 'a: 1' A); contains "$o" "krateo:step-up-required acr=gold capability=blueprint.sandbox-values.write;" "an approver without the step-up group is sent to the step-up flow"
o=$(values web 'a: 1' T); contains "$o" "[not-approver]" "a non-approver is refused"
o=$(values nobody 'a: 1'); contains "$o" "[no-record]" "values for a blueprint with no record are refused"
o=$(values web '- not a map'); contains "$o" "[not-a-map]" "a YAML list is refused"
o=$(values web 'a: [1, 2'); contains "$o" "error converting YAML" "a document that does not parse is refused with the evaluator's own text (no code of ours)"
o=$(values web "k: $(head -c 5000 /dev/zero | tr '\0' x)"); contains "$o" "[oversize]" "a document over 4800 bytes is refused"
o=$(values web "k: $(head -c 4700 /dev/zero | tr '\0' x)"); [ -z "$(grep -F 'blueprint-sandbox-values[' <<<"$o")" ] && pass "a document just under the limit is accepted" || fail "just under the limit refused: $o"
k -n "$RECNS" delete cm blueprint-sandbox-values-web >/dev/null 2>&1
o=$(values web 'replicaCount: 2'); contains "$o" "created" "an approver in the step-up group creates the values"
DOC=$(vget web '{.data.values\.yaml}')
expect "$(vget web '{.metadata.annotations.krateo\.io/values-sha256}')" "$(sha "$DOC")" "the platform stamped the sha256 of the exact bytes"
expect "$(vget web '{.metadata.annotations.krateo\.io/values-by}')" "gold-admin" "the platform stamped who wrote it"
o=$(G -n "$RECNS" annotate cm blueprint-sandbox-values-web krateo.io/values-sha256=0000 --overwrite 2>&1)
expect "$(vget web '{.metadata.annotations.krateo\.io/values-sha256}')" "$(sha "$DOC")" "a forged stamp is overwritten by the platform or refused ([stamp-forged]): $(head -c 120 <<<"$o")"
o=$(values web 'a: 1' G | head -c 0); expect "$(vget web '{.metadata.annotations.krateo\.io/values-sha256}')" "$(sha "$(vget web '{.data.values\.yaml}')")" "after an update the stamp is the hash of the new bytes"
o=$(G -n "$RECNS" create cm blueprint-sandbox-values-other --from-literal=values.yaml=a=1 2>&1); contains "$o" "[no-record]" "an approver may create only a values ConfigMap of a blueprint that has a record"
o=$(G -n "$RECNS" create cm some-other-configmap --from-literal=x=1 2>&1); contains "$o" "[create-name]" "an approver may create no other ConfigMap in the record namespace"
o=$(T -n "$RECNS" create cm blueprint-sandbox-values-api --from-literal=values.yaml=a=1 2>&1); contains "$o" "forbidden" "a non-approver has no create right at all"

step "2. A run copies the values, stamps its namespace, and the stamp is fixed (run policy, namespace guard)"
o=$(A -n krateo-sandbox create cm run-web --from-literal=blueprint=web 2>&1); contains "$o" "created" "an approver starts a run"
waitFor 60 runns || fail "no run namespace appeared in 120s"
RUN=$(runns); echo "      run namespace: $RUN"
WANT=$(sha "$(vget web '{.data.values\.yaml}')")
expect "$(k get ns "$RUN" -o jsonpath='{.metadata.annotations.krateo\.io/typed-values-sha256}')" "$WANT" "the run namespace carries the sha256 of the values the run was given"
expect "$(k -n "$RUN" get cm sandbox-typed-values -o jsonpath='{.data.values\.yaml}' 2>/dev/null)" "$(vget web '{.data.values\.yaml}')" "the run namespace holds a byte-for-byte copy"
o=$(k annotate ns "$RUN" krateo.io/typed-values-sha256=none --overwrite 2>&1); contains "$o" "the typed values hash of a run namespace is fixed when it is created" "the stamp of a run namespace cannot be changed"
o=$(values web 'replicaCount: 9'); expect "$(k get ns "$RUN" -o jsonpath='{.metadata.annotations.krateo\.io/typed-values-sha256}')" "$WANT" "changing the values later does not change the run that already started"
POD=$(k -n "$RUN" get pods -o jsonpath='{.items[0].metadata.name}' 2>/dev/null); echo "      runner pod: ${POD:-none}"
k -n "$RUN" get job -o jsonpath='{.items[0].spec.template.spec.containers[0].env}' 2>/dev/null | grep -q TYPED_VALUES && pass "the Job carries TYPED_VALUES=v1 only because a copy exists" || fail "no TYPED_VALUES in the runner Job env"
k -n "$RUN" get job -o jsonpath='{.items[0].spec.template.metadata.annotations}' 2>/dev/null | grep -q sandbox-values-chart-sha256 && fail "the Job's pod template already carries the chart-hash annotation (only the runner reports it)" || pass "the chart-hash annotation is not set by the platform, only reported by the runner"

step "3. The reason guard lets the run's own account report the chart-hash annotation, and only that, only on its own pod"
if [ -n "$POD" ]; then
  RSA=$(k -n "$RUN" get pod "$POD" -o jsonpath='{.spec.serviceAccountName}')
  R() { k --as="system:serviceaccount:$RUN:$RSA" -n "$RUN" "$@"; }
  o=$(R annotate pod "$POD" krateo.io/sandbox-values-chart-sha256=absent --overwrite 2>&1); expect "$(k -n "$RUN" get pod "$POD" -o jsonpath='{.metadata.annotations.krateo\.io/sandbox-values-chart-sha256}')" absent "the run's own account sets the chart hash on its own pod (answer: $(head -c 100 <<<"$o"))"
  o=$(R annotate pod "$POD" krateo.io/sandbox-values-chart-sha256=nothex --overwrite 2>&1); contains "$o" "the hash of the chart's values file is a sha256 or absent" "a malformed chart hash is refused"
  o=$(R annotate pod "$POD" krateo.io/some-other=1 --overwrite 2>&1); contains "$o" "set by that runner on its own pod only" "no other annotation is open to the run's account"
else fail "no runner pod to test the reason guard on"; fi

step "4. The platform-only keys and the approval rule 18b (the platform's identity writes what a verdict would write)"
o=$(A -n krateo-system patch cm blueprint-rollout --type merge -p '{"data":{"web.tested-values-typed":"none"}}' 2>&1); contains "$o" "written by the platform only" "an admin cannot write tested-values-typed"
o=$(A -n krateo-system patch cm blueprint-rollout --type merge -p '{"data":{"web.tested-values-chart":"absent"}}' 2>&1); contains "$o" "written by the platform only" "an admin cannot write tested-values-chart"
CUR=$(sha "$(vget web '{.data.values\.yaml}')")
P -n krateo-system patch cm blueprint-rollout --type merge -p "{\"data\":{\"web.last-test\":\"Passed;run-1;2026-12-05T09:00:00Z\",\"web.tested-digest\":\"$DIG\",\"web.tested-values-typed\":\"$WANT\",\"web.tested-values-chart\":\"absent\"}}" >/dev/null 2>&1 \
  && pass "the platform's identity writes a pass with the typed hash" || fail "the platform could not write the test result"
# approval = admin-b approves the version admin-a submitted and validated
approve() { B -n "$RECNS" patch cm blueprint-record-web --type merge -p "{\"data\":{\"approved.by\":\"admin-b\",\"approved.at\":\"2026-12-05T10:00:00Z\",\"approved.version\":\"1.0.0\",\"approved.digest\":\"$DIG\"}}" 2>&1; }
[ "$WANT" != "$CUR" ] && { o=$(approve); contains "$o" "the typed sandbox values changed after the test passed" "the values changed after the pass: the approval is refused"; } || fail "the harness did not change the values (WANT equals CUR)"
P -n krateo-system patch cm blueprint-rollout --type merge -p "{\"data\":{\"web.tested-values-typed\":\"$CUR\"}}" >/dev/null 2>&1
o=$(approve); [ -z "$(grep -F 'typed sandbox values changed' <<<"$o")" ] && pass "a pass for the current values approves ($(head -c 100 <<<"$o"))" || fail "refused although the pass matches: $o"

step "5. The marker"
expect "$(k -n krateo-sandbox get cm blueprint-sandbox-capabilities -o jsonpath='{.data.sandboxValues}' 2>/dev/null)" v1 "the capability marker is present with everything on"
o=$(A -n krateo-sandbox delete cm blueprint-sandbox-capabilities 2>&1); contains "$o" "forbidden" "an approver cannot delete the marker"
h upgrade blueprint-sandbox "$S/chart" -n kyverno --reuse-values --set valuesGuard.enabled=false > "$S/sbx2.log" 2>&1 && pass "switched the guard off" || { tail -3 "$S/sbx2.log"; fail "switch off"; }
k -n krateo-sandbox get cm blueprint-sandbox-capabilities >/dev/null 2>&1 && fail "the marker is still there with the feature off" || pass "the marker is gone with the feature off"
