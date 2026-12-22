#!/usr/bin/env bash
# The typed test values, live, on a disposable local kind cluster: Kyverno chart 3.9.2, blueprint-rollout and this chart, both from the working
# tree, both with valuesGuard.enabled, this chart with runner.mode real (the approvers' create right is this chart's, rendered once the guard is in the cluster). WRITTEN, NOT YET RUN (the Kyverno CLI cannot prove these; see
# docs/blueprint-sandbox.md "A run with typed values").
#
#   usage: SCRATCH=<empty dir for the kubeconfig> ~/krateo/heavy.sh bash hack/kind-typed.sh
#
# Same life cycle and safety as hack/kind-l1.sh: one script creates the cluster, checks, deletes it (a trap that also verifies it is gone), every
# kubectl and helm call names --kubeconfig and --context, the default kubeconfig is never touched, no Secret is read. The real runner image is
# NOT pulled into the cluster here (the runner Job may sit in ImagePullBackOff): nothing below needs a verdict. What it proves is the
# admission side: the guard and the stamps, the create right, the bytes carried in the Job and the namespace stamp and its fixedness, the reason guard,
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
TG() { k --as=alice --as-group=tenants --as-group="$STEPUP" "$@"; }    # in the step-up group, not an approver
V() { k --as=visitor --as-group=visitors "$@"; }                       # a user with no right at all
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
# shacm NAME: the sha256 of the EXACT bytes of values.yaml of the stored object (a command substitution would strip the trailing newline)
shacm() { k -n "$RECNS" get cm "blueprint-sandbox-values-$1" -o jsonpath='{.data.values\.yaml}' 2>/dev/null | shasum -a 256 | cut -d' ' -f1; }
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
# The approvers' create right is rendered by this chart only while the guard policy is in the cluster: on this first install it was not, so the right is
# absent now (and the guard alone refuses everybody), and the next upgrade adds it. The right does not exist before the upgrade:
k -n "$RECNS" get role blueprint-sandbox-approver-create >/dev/null 2>&1 && fail "the create right exists on the first install, before the guard was in the cluster" || pass "no create right on the first install (the guard was not yet in the cluster)"
h upgrade blueprint-sandbox "$S/chart" -n kyverno --wait -f "$HERE/ci/render-values.yaml" --set runner.mode=real --set valuesGuard.enabled=true --set "valuesGuard.stepUpGroup=$STEPUP" \
  --set 'networkPolicy.apiServerCIDRs={192.0.2.1/32}' --set 'networkPolicy.egressDenyCIDRs={10.0.0.0/8}' --set 'networkPolicy.dnsCIDRs={192.0.2.53/32}' \
  --set networkPolicy.denyLoadBalancerAddresses=false --set teardownSchedule="0 0 1 1 *" > "$S/sbx1b.log" 2>&1 \
  && pass "blueprint-sandbox upgraded once (the guard is now in the cluster)" || { tail -5 "$S/sbx1b.log"; fail "sandbox upgrade 1"; exit 1; }
k -n "$RECNS" get role blueprint-sandbox-approver-create >/dev/null 2>&1 && pass "the create right is rendered once the guard is in the cluster (the lookup)" || fail "the create right is missing after the upgrade"
k -n "$RECNS" get role blueprint-rollout-approver-records -o jsonpath='{.rules[0].verbs}' | grep -q create && fail "blueprint-rollout renders a create right" || pass "blueprint-rollout renders no create right"
cat <<'YAML' | k apply -f - >/dev/null
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: harness-records, namespace: krateo-blueprint-records}
rules: [{apiGroups: [""], resources: [configmaps], verbs: [get, list, update, patch]}]   # NO create: the chart's own Role must supply it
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
---
# tenants may create in the record namespace in THIS harness only, so that the guard (and not RBAC) is what refuses a non-approver
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: harness-tenants-records, namespace: krateo-blueprint-records}
rules: [{apiGroups: [""], resources: [configmaps], verbs: [create, get, list, update, patch]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: harness-tenants-records, namespace: krateo-blueprint-records}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: harness-tenants-records}
subjects: [{apiGroup: rbac.authorization.k8s.io, kind: Group, name: tenants}]
YAML
# the guard is in force when it REFUSES, not when its object exists
for _ in $(seq 1 60); do o=$(TG -n "$RECNS" create cm blueprint-sandbox-values-zz --from-literal=values.yaml=a=1 2>&1); grep -qF "blueprint-sandbox-values" <<<"$o" && break; sleep 2; done
contains "$o" "blueprint-sandbox-values" "the values guard is in force (its refusal was served)"
record web; record api

step "1. Who may write the values, and what they may hold (real hash.sha256 and yaml.parse in the admission controller)"
o=$(values web 'a: 1' A); contains "$o" "krateo:step-up-required acr=gold capability=blueprint.sandbox-values.write;" "an approver without the step-up group is sent to the step-up flow"
o=$(values web 'a: 1' TG); contains "$o" "[not-approver]" "a non-approver is refused"
o=$(values nobody 'a: 1'); contains "$o" "[no-record]" "values for a blueprint with no record are refused"
o=$(values web '- not a map'); contains "$o" "[not-a-map]" "a YAML list is refused"
o=$(values web 'a: [1, 2'); contains "$o" "error converting YAML" "a document that does not parse is refused with the evaluator's own text (no code of ours)"
o=$(values web "k: $(head -c 5000 /dev/zero | tr '\0' x)"); contains "$o" "[oversize]" "a document over 4800 bytes is refused"
o=$(values web "k: $(head -c 4700 /dev/zero | tr '\0' x)"); [ -z "$(grep -F 'blueprint-sandbox-values[' <<<"$o")" ] && pass "a document just under the limit is accepted" || fail "just under the limit refused: $o"
k -n "$RECNS" delete cm blueprint-sandbox-values-web >/dev/null 2>&1
o=$(values web 'replicaCount: 2
quoted: "a \"b\" c" # comment
other: '"'"'it'"'"''"'"'s'"'"'
text: café 中\\n %s %d'); contains "$o" "created" "an approver in the step-up group creates the values (quotes, a comment, an apostrophe, multibyte characters, a backslash: the bytes must reach the run unchanged)"
DOC=$(vget web '{.data.values\.yaml}')
expect "$(vget web '{.metadata.annotations.krateo\.io/values-sha256}')" "$(shacm web)" "the platform stamped the sha256 of the exact bytes"
expect "$(vget web '{.metadata.annotations.krateo\.io/values-set-by}')" "gold-admin" "the platform stamped who wrote it"
o=$(G -n "$RECNS" annotate cm blueprint-sandbox-values-web krateo.io/values-sha256=0000 --overwrite 2>&1)
expect "$(vget web '{.metadata.annotations.krateo\.io/values-sha256}')" "$(shacm web)" "a forged stamp is overwritten by the platform or refused ([stamp-forged]): $(head -c 120 <<<"$o")"
o=$(values web 'a: 1' G | head -c 0); expect "$(vget web '{.metadata.annotations.krateo\.io/values-sha256}')" "$(shacm web)" "after an update the stamp is the hash of the new bytes"
o=$(G -n "$RECNS" create cm blueprint-sandbox-values-other --from-literal=values.yaml=a=1 2>&1); contains "$o" "[no-record]" "an approver may create only a values ConfigMap of a blueprint that has a record"
o=$(G -n "$RECNS" create cm some-other-configmap --from-literal=x=1 2>&1); contains "$o" "[create-name]" "an approver may create no other ConfigMap in the record namespace"
o=$(V -n "$RECNS" create cm blueprint-sandbox-values-api --from-literal=values.yaml=a=1 2>&1); contains "$o" "forbidden" "a user outside the approver groups has no create right at all (RBAC)"

step "2. A run copies the values, stamps its namespace, and the stamp is fixed (run policy, namespace guard)"
o=$(A -n krateo-sandbox create cm run-web --from-literal=blueprint=web 2>&1); contains "$o" "created" "an approver starts a run"
# the run id is the one the platform put in the Job's name (the request ConfigMap is gone once the run ends)
for _ in $(seq 1 60); do JOB=$(k -n krateo-sandbox get jobs -o name 2>/dev/null | grep 'sandbox-runner-' | head -1); [ -n "$JOB" ] && break; sleep 2; done
RID=${JOB##*sandbox-runner-}
[ -n "$RID" ] || { echo "      no runner Job in krateo-sandbox after 120s; events:"; k get events -A --sort-by=.lastTimestamp 2>&1 | grep -iE "sandbox|bp-sbx|policy" | tail -15; k -n kyverno logs -l app.kubernetes.io/component=background-controller --tail=400 2>&1 | grep -iE "krateo-sandbox-run|error|denied|forbidden" | tail -15 | cut -c1-400; fail "the platform did not generate the runner Job (the run policy produced nothing)"; exit 1; }
RUN="bp-sbx-$RID"
waitFor 60 k get ns "$RUN" || fail "no run namespace $RUN in 120s"
echo "      run: $RID, namespace $RUN"
# Stop here, with the reason, when the platform did not generate the runner Job: everything after this needs it.
if ! waitFor 60 k -n krateo-sandbox get job "sandbox-runner-$RID"; then
  echo "      no Job sandbox-runner-$RID in krateo-sandbox; run namespace: $(k get ns "$RUN" -o name 2>&1); jobs there: $(k -n krateo-sandbox get jobs -o name 2>&1 | tr '\n' ' ')"
  echo "      events:"; k get events -A --sort-by=.lastTimestamp 2>&1 | grep -iE "sandbox|bp-sbx|krateo-sandbox-run|policy" | tail -15
  echo "      background controller:"; k -n kyverno logs -l app.kubernetes.io/component=background-controller --tail=400 2>&1 | grep -iE "krateo-sandbox-run|error|denied|forbidden" | tail -15 | cut -c1-400
  fail "the platform did not generate the runner Job for run $RID (not a verdict problem: the run policy did not produce it)"; exit 1
fi
WANT=$(shacm web)
expect "$(k get ns "$RUN" -o jsonpath='{.metadata.annotations.krateo\.io/typed-values-sha256}')" "$WANT" "the run namespace carries the sha256 of the values the run was given"
expect "$(k -n "$RUN" get cm sandbox-typed-values 2>&1 | grep -c NotFound)" 1 "no ConfigMap copy is written anywhere (the bytes travel in the Job)"
expect "$(k -n krateo-sandbox get job "sandbox-runner-$RID" -o jsonpath='{.spec.template.metadata.annotations.krateo\.io/sandbox-typed-values}' 2>/dev/null)" "$(vget web '{.data.values\.yaml}')" "the Job's pod template carries the bytes, byte for byte, fixed with the Job"
k -n krateo-sandbox get job "sandbox-runner-$RID" -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="TYPED_VALUES_DOC")].valueFrom.fieldRef.fieldPath}' 2>/dev/null | grep -q "metadata.annotations" && pass "TYPED_VALUES_DOC is a downward-API fieldRef, so Kubernetes expands nothing in it" || fail "TYPED_VALUES_DOC is not a fieldRef"
o=$(k annotate ns "$RUN" krateo.io/typed-values-sha256=none --overwrite 2>&1); contains "$o" "set by the platform only" "cluster-admin cannot change the stamp of a run namespace"
o=$(P annotate ns "$RUN" krateo.io/typed-values-sha256=none --overwrite 2>&1); contains "$o" "the typed values hash of a run namespace is fixed when it is created" "not even the platform's identity can change the stamp of a run namespace (it is fixed at creation)"
o=$(values web 'replicaCount: 9'); expect "$(k get ns "$RUN" -o jsonpath='{.metadata.annotations.krateo\.io/typed-values-sha256}')" "$WANT" "changing the values later does not change the run that already started"
POD=$(k -n krateo-sandbox get pods -l "krateo.io/sandbox-run-id=$RID" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
echo "      runner pod: ${POD:-none}"
k -n krateo-sandbox get job "sandbox-runner-$RID" -o jsonpath='{.spec.template.spec.containers[0].env}' 2>/dev/null | grep -q TYPED_VALUES && pass "the Job carries TYPED_VALUES=v1 only because there are bytes" || fail "no TYPED_VALUES in the runner Job env"

step "3. The reason guard lets the run's own account report the chart-hash annotation, and only that, only on its own pod"
if [ -n "$POD" ]; then
  RSA=$(k -n krateo-sandbox get pod "$POD" -o jsonpath='{.spec.serviceAccountName}')
  # the run's own account as the API server sees it from its pod: the service account, and the pod it is projected into (the guard checks both)
  R() { k --as="system:serviceaccount:krateo-sandbox:$RSA" --as-user-extra="authentication.kubernetes.io/pod-name=$POD" -n krateo-sandbox "$@"; }
  o=$(R annotate pod "$POD" krateo.io/sandbox-values-chart-sha256=absent --overwrite 2>&1); expect "$(k -n krateo-sandbox get pod "$POD" -o jsonpath='{.metadata.annotations.krateo\.io/sandbox-values-chart-sha256}')" absent "the run's own account sets the chart hash on its own pod (answer: $(head -c 100 <<<"$o"))"
  o=$(R annotate pod "$POD" krateo.io/sandbox-values-chart-sha256=nothex --overwrite 2>&1); contains "$o" "the hash of the chart's values file is a sha256 or absent" "a malformed chart hash is refused"
  o=$(R annotate pod "$POD" krateo.io/some-other=1 --overwrite 2>&1); contains "$o" "a runner may change the reason of a pod of its own run and nothing else" "no other annotation is open to the run's account"
else fail "no runner pod to test the reason guard on"; fi

step "4. The platform-only keys and the approval rule 18b (the platform's identity writes what a verdict would write)"
o=$(A -n krateo-system patch cm blueprint-rollout --type merge -p '{"data":{"web.tested-values-typed":"none"}}' 2>&1); contains "$o" "written by the platform only" "an admin cannot write tested-values-typed"
o=$(A -n krateo-system patch cm blueprint-rollout --type merge -p '{"data":{"web.tested-values-chart":"absent"}}' 2>&1); contains "$o" "written by the platform only" "an admin cannot write tested-values-chart"
CUR=$(shacm web)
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
k -n "$RECNS" get role blueprint-sandbox-approver-create >/dev/null 2>&1 && fail "the create right is still there with the guard off" || pass "the create right is gone with the guard off (it leaves with the guard, in the same upgrade)"

step "6. The marker follows the rollout chart's rules (a lookup at upgrade time: rollout first, then this chart)"
SBX=(-n kyverno --wait -f "$HERE/ci/render-values.yaml" --set runner.mode=real --set valuesGuard.enabled=true --set "valuesGuard.stepUpGroup=$STEPUP"
  --set 'networkPolicy.apiServerCIDRs={192.0.2.1/32}' --set 'networkPolicy.egressDenyCIDRs={10.0.0.0/8}' --set 'networkPolicy.dnsCIDRs={192.0.2.53/32}'
  --set networkPolicy.denyLoadBalancerAddresses=false --set teardownSchedule="0 0 1 1 *")
h upgrade --install blueprint-rollout "$S/rollout" -n kyverno --wait --set valuesGuard.enabled=false > "$S/rollout2.log" 2>&1 && pass "the rollout chart's switch is off" || fail "rollout switch off"
h upgrade blueprint-sandbox "$S/chart" "${SBX[@]}" > "$S/sbx3.log" 2>&1 && pass "this chart upgraded with its own switch on (the guard policy is gone: off removed it, so this is also a first install of the guard)" || { tail -3 "$S/sbx3.log"; fail "sandbox upgrade"; }
k -n krateo-sandbox get cm blueprint-sandbox-capabilities >/dev/null 2>&1 && fail "the marker is rendered although the rollout rules are not in force" || pass "no marker while the rollout rules are not in force (this chart first is the unsafe order, and it is harmless)"
h upgrade --install blueprint-rollout "$S/rollout" -n kyverno --wait --set valuesGuard.enabled=true > "$S/rollout3.log" 2>&1 && pass "the rollout chart's switch is on again" || fail "rollout switch on"
h upgrade blueprint-sandbox "$S/chart" "${SBX[@]}" > "$S/sbx4.log" 2>&1 && pass "this chart upgraded again" || { tail -3 "$S/sbx4.log"; fail "sandbox upgrade 2"; }
expect "$(k -n krateo-sandbox get cm blueprint-sandbox-capabilities -o jsonpath='{.data.sandboxValues}' 2>/dev/null)" v1 "the marker appears once the rollout rules are in force and the guard is in the cluster"
k -n "$RECNS" get role blueprint-sandbox-approver-create >/dev/null 2>&1 && pass "the create right is back with the guard" || fail "the create right is missing after the second upgrade"

step "7. No typed value in any message (the marker UNIQMARK7731 is typed; nothing may bring it back)"
LOG="$S/refusals.txt"; : > "$LOG"
for doc in 'a: *UNIQMARK7731' 'a: &UNIQMARK7731 x' 'a: !UNIQMARK7731 x' '? [UNIQMARK7731]' 'UNIQMARK7731: [a, b' '- UNIQMARK7731' 'password: UNIQMARK7731'; do
  values web "$doc" G >> "$LOG" 2>&1; k -n "$RECNS" delete cm blueprint-sandbox-values-web >/dev/null 2>&1
done
values web 'name: UNIQMARK7731' G >> "$LOG" 2>&1
A -n krateo-sandbox create cm run-web --from-literal=blueprint=web >> "$LOG" 2>&1
sleep 20
{ k get events -A -o json; k -n kyverno logs -l app.kubernetes.io/part-of=kyverno --tail=2000 --prefix 2>/dev/null; for r in $(k get ns -o name | grep bp-sbx-); do k -n "${r#namespace/}" logs --all-containers=true --tail=500 --prefix 2>/dev/null; k get "$r" -o json; done; } >> "$LOG" 2>&1
if grep -q UNIQMARK7731 "$LOG"; then echo "      where: $(grep -c UNIQMARK7731 "$LOG") lines; first: $(grep UNIQMARK7731 "$LOG" | head -1 | cut -c1-200)"; fail "the typed marker came back in a refusal, an event or a log"; else pass "the typed marker appears in no refusal, event, controller log, runner log or namespace object"; fi
