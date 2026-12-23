#!/usr/bin/env bash
# The first layer, live, on a disposable local kind cluster: Kyverno chart 3.9.2, blueprint-rollout and this chart, both
# from the working tree (the rollout guards carry rule 18's contract check and the platform-only tested-contract key),
# with the stub runner.
#
#   usage: SCRATCH=<empty dir for the kubeconfig> ~/krateo/heavy.sh bash hack/kind-l1.sh
#
# ONE script holds the whole life of the cluster: kind create, the checks, kind delete (a trap, so a failure also
# deletes it, and it verifies the cluster is gone). Every kubectl and helm call names --kubeconfig and --context; the
# default kubeconfig (~/.kube) is never read or written. No Secret is read, no login is made. The registry is read
# anonymously.
#
# Users are impersonated (--as, --as-group): admin-a and admin-b are rollout approvers (group admins); alice is in
# group tenants and holds a Role that lets her create ConfigMaps in the sandbox namespace, to reach the policy's own
# check; eve has no grant at all, to reach RBAC. The harness Roles for admins (the record namespace and the rollout
# ConfigMap) stand in for the portal's derived roles; the chart's own grant is the sandbox namespace Role.
set -uo pipefail
: "${SCRATCH:?an empty scratch directory for the kubeconfig}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
NAME=${NAME:-bpsbx-l1}
KC="$SCRATCH/kubeconfig"; CTX="kind-$NAME"
k() { kubectl --kubeconfig "$KC" --context "$CTX" "$@"; }
h() { helm --kubeconfig "$KC" --kube-context "$CTX" "$@"; }
A() { k --as=admin-a --as-group=admins "$@"; }      # approver, submits and validates
B() { k --as=admin-b --as-group=admins --as-group=krateo:loa:2 "$@"; }      # second approver, with the level a decision needs (blueprint-rollout rule 41)
T() { k --as=alice --as-group=tenants "$@"; }       # not an approver, may create ConfigMaps in the sandbox namespace
E() { k --as=eve --as-group=outsiders "$@"; }       # no grant
N=0 FAILS=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
contains() { if grep -qF -- "$2" <<<"$1"; then pass "$3"; else fail "$3 (no '$2' in: $(head -c 400 <<<"$1"))"; fi; }
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
eq() { [ "$("${@:2}")" = "$1" ]; }          # eq WANT cmd...: the command's output is WANT
filled() { [ -n "$("$@")" ]; }                 # filled cmd...: the command prints something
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
RID_OF() { A -n krateo-sandbox get cm "run-$1" -o jsonpath='{.metadata.uid}' 2>/dev/null | tr -d - | cut -c1-12 | sed 's/^/r/'; }
sbx() { h upgrade --install blueprint-sandbox "$S/chart" -n kyverno --wait "$@" > "$S/sbx.log" 2>&1 || { tail -5 "$S/sbx.log"; return 1; }; }
# record NAME: register and validate a blueprint record as admin-a (what the portal's Register and Validate steps write)
record() {
  cat <<YAML | A apply -f - >/dev/null
apiVersion: v1
kind: ConfigMap
metadata: {name: blueprint-record-$1, namespace: krateo-blueprint-records}
data: {registered.by: admin-a, registered.at: "2026-12-05T08:00:00Z", chart.url: "oci://example/$1", chart.version: 1.0.0, chart.digest: sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, chart.by: admin-a, chart.at: "2026-12-05T08:00:00Z"}
YAML
  A -n krateo-blueprint-records patch cm "blueprint-record-$1" --type merge -p '{"data":{"validated.version":"1.0.0","validated.digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","validated.by":"admin-a","validated.at":"2026-12-05T08:01:00Z"}}' >/dev/null
}
rolloutHas() { k -n krateo-system get cm blueprint-rollout -o json | python3 -c "import json,sys;print('yes' if sys.argv[1] in json.load(sys.stdin).get('data',{}) else 'no')" "$1"; }
lastcol() { rollout "$1" | cut -d';' -f2; }
rollout() { k -n krateo-system get cm blueprint-rollout --show-managed-fields -o json | python3 -c "import json,sys;print(json.load(sys.stdin).get('data',{}).get(sys.argv[1],''))" "$1"; }
runs_left() { k get ns -o name | grep -c '^namespace/bp-sbx-' ; }

# Kyverno is ready when it SERVES, not when `helm --wait` returns: every controller is rolled out, the admission service has
# a ready endpoint, and the policy-validation webhook answers a server-side dry run. Each wait is bounded and FAILs by name.
policy_probe() {   # policy_probe VALID|INVALID: server-side dry run of a trivial ValidatingPolicy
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
  local d t0=$SECONDS
  for d in kyverno-admission-controller kyverno-background-controller kyverno-cleanup-controller kyverno-reports-controller; do
    k -n kyverno rollout status "deployment/$d" --timeout=180s >/dev/null 2>&1 && pass "$d is rolled out" || { fail "$d did not roll out within 180s"; return 1; }
  done
  waitFor 90 eq true bash -c "kubectl --kubeconfig $KC --context $CTX -n kyverno get endpointslices -l kubernetes.io/service-name=kyverno-svc -o jsonpath='{.items[*].endpoints[*].conditions.ready}' | grep -q true && echo true" \
    && pass "kyverno-svc has a ready endpoint" || { fail "kyverno-svc has no ready endpoint within 180s"; return 1; }
  local n=0 out
  until out=$(policy_probe VALID); do n=$((n+1)); [ $((SECONDS-t0)) -lt 240 ] || { fail "the policy-validation webhook did not answer within 240s: $(head -c 300 <<<"$out")"; return 1; }; sleep 2; done
  pass "the policy-validation webhook answers a server-side dry run of a valid policy (after $n refused probes)"
  out=$(policy_probe INVALID); contains "$out" "denied the request" "the same probe with an invalid policy is refused by Kyverno's webhook (it validates, it does not just answer)"
}
step "0. The cluster and what is installed (no local build: charts from the registry and this tree)"
kind create cluster --name "$NAME" --kubeconfig "$KC" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 180s > "$S/kind.log" 2>&1 || { tail -5 "$S/kind.log"; exit 1; }
[ "$(k config current-context)" = "$CTX" ] && pass "context $CTX, kubeconfig $KC" || fail "context"
h upgrade --install kyverno oci://ghcr.io/kyverno/charts/kyverno --version 3.9.2 -n kyverno --create-namespace --wait --timeout 8m > "$S/kyverno.log" 2>&1 \
  && pass "Kyverno chart 3.9.2 (app $(k -n kyverno get deploy kyverno-admission-controller -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*://'))" || { tail -5 "$S/kyverno.log"; fail "Kyverno install"; exit 1; }
kyverno_ready || exit 1
k create ns krateo-system >/dev/null 2>&1   # the rollout chart installs into it and does not create it
h upgrade --install blueprint-rollout "$S/rollout" -n kyverno --wait > "$S/rollout.log" 2>&1 \
  && pass "blueprint-rollout (working tree)" || { tail -5 "$S/rollout.log"; fail "rollout install"; exit 1; }
k -n krateo-system get cm blueprint-rollout >/dev/null 2>&1 || k -n krateo-system create cm blueprint-rollout >/dev/null
# Teardown is OFF for steps 1-6 and ON again at step 7: teardown deletes a request, and with it the run namespace, as soon as the
# result is written, on a clock the script does not control. A run namespace that is already terminating is not validated by the
# API server on DELETE (see step 4), so steps 3-6 would otherwise race the teardown clock.
sbx --set ttl=3h --set runner.sleepSeconds=6 --set teardownSchedule="0 0 1 1 *" && pass "blueprint-sandbox (working tree) installed, teardown schedule off until step 7" || { fail "sandbox install"; exit 1; }
# A policy is in force when its webhook refuses what it must, not when its object exists: wait for the first planted refusal
# of each guard (bounded), and FAIL by name if it never comes. This is the same refusal the later steps assert.
served() {   # served "<what>" "<expected text>" cmd...
  local what=$1 want=$2 out; shift 2
  for _ in $(seq 1 60); do out=$("$@" 2>&1); grep -qF -- "$want" <<<"$out" && { pass "$what is in force (its refusal was served)"; return 0; }; sleep 2; done
  fail "$what was not in force within 120s: $(head -c 300 <<<"$out")"; return 1
}
served "the rollout guard" "written by the platform only" k -n krateo-system patch cm blueprint-rollout --type merge -p '{"data":{"readiness.last-test":"x"}}' || exit 1
served "the sandbox namespace guard" "set by the platform only" k create ns bp-sbx-readiness || exit 1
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
for b in web web-fail web-badreason web-hang vfail ttlbp; do record "$b"; done
A -n krateo-system patch cm blueprint-rollout --type merge -p '{"data":{"other.stage":"platform"}}' >/dev/null && pass "an admin wrote another blueprint's stage into the rollout ConfigMap first"
k get validatingpolicy,mutatingpolicy,generatingpolicy,deletingpolicy -o name | sed 's/^/      /'

step "1. RBAC of the request (the portal creates it under the admin's own identity)"
expect "$(A -n krateo-sandbox auth can-i create configmaps)" yes "an admin-group user can create ConfigMaps in krateo-sandbox"
expect "$(A -n krateo-sandbox auth can-i get configmaps)" yes "  and get them"
expect "$(A -n krateo-sandbox auth can-i list configmaps)" yes "  and list them"
expect "$(A -n krateo-sandbox auth can-i watch configmaps)" yes "  and watch them"
expect "$(A -n krateo-sandbox auth can-i list jobs.batch)" yes "  and list Jobs"
expect "$(A -n krateo-sandbox auth can-i delete configmaps)" no "  but not delete a ConfigMap (the platform removes a request)"
expect "$(A -n krateo-sandbox auth can-i update configmaps)" no "  nor update one"
expect "$(A -n krateo-sandbox auth can-i create jobs.batch)" no "  nor create a Job"
expect "$(A auth can-i create configmaps -n krateo-system)" no "  nor create ConfigMaps in krateo-system"
expect "$(E -n krateo-sandbox auth can-i create configmaps)" no "a user outside the approver groups cannot create ConfigMaps in krateo-sandbox"
expect "$(k get clusterrolebindings -o json | python3 -c "
import json,sys
print(sum(1 for b in json.load(sys.stdin)['items'] if b['roleRef']['name'].startswith('krateo-sandbox')))")" 0 "no ClusterRoleBinding names a krateo-sandbox ClusterRole"

step "2. Who may start a run, and what a request must be"
o=$(E -n krateo-sandbox create cm run-web --from-literal=blueprint=web 2>&1); contains "$o" "forbidden" "a user with no grant is refused by RBAC"
o=$(T -n krateo-sandbox create cm run-web --from-literal=blueprint=web 2>&1); contains "$o" "blueprint-sandbox: only rollout approvers can start a sandbox test." "a non-approver who may create ConfigMaps is refused by the policy"
o=$(A -n krateo-sandbox create cm run-nope --from-literal=blueprint=nope 2>&1); contains "$o" "blueprint-sandbox: nope: no blueprint record exists; register the blueprint first." "a blueprint with no record is refused"
A -n krateo-blueprint-records create cm blueprint-record-fresh --from-literal=registered.by=admin-a --from-literal=registered.at=2026-12-05T08:00:00Z --from-literal=chart.url=oci://x/fresh --from-literal=chart.version=1.0.0 --from-literal=chart.digest=sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa --from-literal=chart.by=admin-a --from-literal=chart.at=2026-12-05T08:00:00Z >/dev/null
o=$(A -n krateo-sandbox create cm run-fresh --from-literal=blueprint=fresh 2>&1); contains "$o" "blueprint-sandbox: fresh: the record's current version is not validated; validate it before testing." "an unvalidated record is refused"
o=$(A -n krateo-sandbox create cm run-web --from-literal=blueprint=web --from-literal=digest=sha256:evil 2>&1); contains "$o" "blueprint-sandbox: a test request carries the data key blueprint and nothing else." "a requester cannot supply a digest"
cat <<'YAML' > "$S/forged.yaml"
apiVersion: v1
kind: ConfigMap
metadata: {name: run-web, namespace: krateo-sandbox, annotations: {krateo.io/chart-digest: "sha256:evil", krateo.io/requested-by: someone-else}}
data: {blueprint: web}
YAML
cat <<'YAML' > "$S/forged2.yaml"
apiVersion: v1
kind: ConfigMap
metadata: {name: run-web, namespace: krateo-sandbox, labels: {krateo.io/sandbox-run-id: rforged}}
data: {blueprint: web}
YAML
o=$(A create -f "$S/forged2.yaml" 2>&1); contains "$o" "blueprint-sandbox: the labels and annotations of a test request are set by the platform." "a requester cannot put a run id on the request"
sleep 1; k -n krateo-sandbox get cm run-web >/dev/null 2>&1 && fail "the forged request exists" || pass "no request exists after the refusals"
expect "$(runs_left)" 0 "no run namespace exists after the refusals"

step "3. A run: a concurrent second request, the stamps, the confinement"
( A create -f "$S/forged.yaml" > "$S/c1.out" 2>&1 ) & ( A create -f "$S/forged.yaml" > "$S/c2.out" 2>&1 ) & wait
ok=$(cat "$S/c1.out" "$S/c2.out" | grep -c 'created'); ae=$(cat "$S/c1.out" "$S/c2.out" | grep -c 'AlreadyExists')
expect "$ok/$ae" "1/1" "two concurrent requests for web: one is created, the other is AlreadyExists"
o=$(A -n krateo-sandbox create cm run-web --from-literal=blueprint=web 2>&1); contains "$o" "already exists" "a later request while the run lives is refused as AlreadyExists (HTTP 409)"
A -n krateo-sandbox create cm run-web-fail --from-literal=blueprint=web-fail >/dev/null
A -n krateo-sandbox create cm run-web-badreason --from-literal=blueprint=web-badreason >/dev/null
# Diagnostic (informational): catch the failing Jobs while they exist and print their annotations and conditions.
for _ in $(seq 1 60); do
  J=$(k -n krateo-sandbox get jobs -o json 2>/dev/null | python3 -c "
import json,sys
for j in json.load(sys.stdin)['items']:
    c=[x['type'] for x in j.get('status',{}).get('conditions',[]) if x['status']=='True']
    if 'Failed' in c: print(j['metadata']['name'], json.dumps(j['metadata'].get('annotations')), c, json.dumps(j['metadata'].get('labels',{}).get('krateo.io/sandbox-blueprint')))")
  [ -n "$J" ] && { echo "      diag failed jobs: $J"; break; }; sleep 1; done
RID=$(RID_OF web); NS="bp-sbx-$RID"
expect "$(printf %s "$RID" | wc -c | tr -d ' ')" 13 "the run id is r + 12 hex digits of the request's UID ($RID)"
waitFor 60 k get ns "$NS" && pass "run namespace $NS generated" || fail "run namespace $NS"
waitFor 60 k -n krateo-sandbox get job "sandbox-runner-$RID" && pass "runner Job generated" || { fail "runner Job"; k -n kyverno logs -l app.kubernetes.io/component=background-controller --tail=600 2>&1 | grep -iE "krateo-sandbox-run|generat|denied|forbidden" | tail -14 | cut -c1-600 | sed "s/^/      diag bg: /"; k -n "$NS" get all,rolebinding,networkpolicy,resourcequota,limitrange 2>&1 | sed "s/^/      diag ns: /"; }
for r in resourcequota/sandbox-quota limitrange/sandbox-limits networkpolicy/default-deny rolebinding/sandbox-runner; do
  waitFor 30 k -n "$NS" get "$r" && pass "$r exists in the run namespace" || fail "$r missing"; done
expect "$(k -n "$NS" get networkpolicy default-deny -o jsonpath='{.spec.policyTypes[*]}')" "Ingress Egress" "default-deny covers ingress and egress"
expect "$(k -n "$NS" get rolebinding sandbox-runner -o jsonpath='{.roleRef.kind}/{.roleRef.name}')" ClusterRole/krateo-sandbox-runner "the runner is bound to its ClusterRole by a RoleBinding in the run namespace"
expect "$(k -n "$NS" get rolebinding sandbox-runner -o jsonpath='{.subjects[0].namespace}/{.subjects[0].name}')" krateo-sandbox/sandbox-runner "  for the runner service account"

step "4. Forged stamps are refused (cluster-admin and a rollout approver; only Kyverno's controllers may stamp)"
o=$(k create ns bp-sbx-forged 2>&1); contains "$o" "blueprint-sandbox: sandbox namespaces and their run stamps are set by the platform only." "cluster-admin cannot create a namespace under the run prefix"
k create ns team-a >/dev/null 2>&1 && pass "an ordinary namespace is created as usual" || fail "an ordinary namespace was refused"
o=$(k label ns team-a krateo.io/sandbox-run-id=rforged 2>&1); contains "$o" "set by the platform only" "cluster-admin cannot add the run-id label to another namespace"
o=$(k annotate ns team-a krateo.io/blueprint=web 2>&1); contains "$o" "set by the platform only" "cluster-admin cannot add the blueprint annotation"
o=$(k annotate ns team-a krateo.io/tenant-username=sandbox-test 2>&1); contains "$o" "set by the platform only" "cluster-admin cannot claim the sandbox tenant username"
# The chart digest of a run: only the platform sets it, at creation, and nobody changes it after.
CD=$(k get ns "$NS" -o jsonpath='{.metadata.annotations.krateo\.io/chart-digest}')
expect "$CD" "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" "the run namespace carries krateo.io/chart-digest, sha256:<64 hex>, the record's digest"
OTHERD=sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc
o=$(k annotate ns team-a krateo.io/chart-digest=$OTHERD 2>&1); contains "$o" "set by the platform only" "cluster-admin cannot put a chart digest on another namespace"
o=$(k annotate ns "$NS" krateo.io/chart-digest=$OTHERD --overwrite 2>&1); contains "$o" "set by the platform only" "cluster-admin cannot change the chart digest of a run namespace"
o=$(k annotate ns "$NS" krateo.io/chart-digest- 2>&1); contains "$o" "set by the platform only" "cluster-admin cannot remove it"
o=$(printf 'apiVersion: v1\nkind: Namespace\nmetadata: {name: lookalike, annotations: {krateo.io/chart-digest: %s}}\n' $OTHERD | k create -f - 2>&1); contains "$o" "set by the platform only" "cluster-admin cannot create a namespace that carries a chart digest"
o=$(k --as=system:serviceaccount:krateo-sandbox:sandbox-runner annotate ns "$NS" krateo.io/chart-digest=$OTHERD --overwrite 2>&1); contains "$o" "forbidden" "the runner service account cannot change it"
o=$(k --as=system:serviceaccount:kyverno:default annotate ns "$NS" krateo.io/chart-digest=$OTHERD --overwrite 2>&1); contains "$o" "forbidden" "a workload service account of the install namespace cannot change it"
o=$(T annotate ns "$NS" krateo.io/chart-digest=$OTHERD --overwrite 2>&1); contains "$o" "forbidden" "a tenant cannot change it"
o=$(k --as=system:serviceaccount:kyverno:kyverno-background-controller annotate ns "$NS" krateo.io/chart-digest=$OTHERD --overwrite 2>&1); contains "$o" "fixed when it is created" "not even the platform changes it after creation"
o=$(k --as=system:serviceaccount:kyverno:kyverno-background-controller annotate ns "$NS" krateo.io/chart-digest- 2>&1); contains "$o" "fixed when it is created" "nor removes it"
expect "$(k get ns "$NS" -o jsonpath='{.metadata.annotations.krateo\.io/chart-digest}')" "$CD" "the chart digest of the run is what it was at creation"
o=$(k annotate ns team-a krateo.io/tenant-username=alice 2>&1); contains "$o" "annotated" "another tenant username on an ordinary namespace is not touched by the guard"
o=$(k label ns "$NS" krateo.io/sandbox-run-id=rforged --overwrite 2>&1); contains "$o" "set by the platform only" "cluster-admin cannot change the run id of a run namespace"
o=$(k label ns "$NS" krateo.io/sandbox-run-id- 2>&1); contains "$o" "set by the platform only" "cluster-admin cannot remove it"
o=$(k annotate ns "$NS" krateo.io/blueprint=api --overwrite 2>&1); contains "$o" "set by the platform only" "cluster-admin cannot point it at another blueprint"
expect "$(k get ns "$NS" -o jsonpath='{.metadata.deletionTimestamp}')" "" "the run namespace is not terminating before the delete is attempted (the API server validates only the first DELETE of a namespace)"
o=$(k delete ns "$NS" 2>&1); contains "$o" "set by the platform only" "cluster-admin cannot delete a run namespace"
expect "$(k get ns "$NS" -o jsonpath='{.metadata.deletionTimestamp}')" "" "the refused delete left the run namespace alive"
# The API server skips admission for a DELETE of a namespace that is already terminating (the delete is a no-op: the platform
# already started it). Pin that behaviour: the DELETE is accepted and changes nothing, and every write that could change a stamp
# is still refused.
BG() { k --as=system:serviceaccount:kyverno:kyverno-background-controller "$@"; }
printf 'apiVersion: v1\nkind: Namespace\nmetadata: {name: bp-sbx-held, finalizers: [example.com/hold]}\n' | BG apply -f - >/dev/null
o=$(k delete ns bp-sbx-held --wait=false 2>&1); contains "$o" "set by the platform only" "a live protected namespace (held by a finalizer) is refused its delete"
BG delete ns bp-sbx-held --wait=false >/dev/null 2>&1
expect "$(k get ns bp-sbx-held -o jsonpath='{.status.phase}')" Terminating "the platform's own delete started its termination"
k delete ns bp-sbx-held --wait=false >/dev/null 2>&1 && pass "a DELETE of an already-terminating namespace is accepted by the API server without admission (a no-op)" || fail "a DELETE of a terminating namespace was refused"
o=$(k label ns bp-sbx-held krateo.io/sandbox-run-id=rforged 2>&1); contains "$o" "set by the platform only" "a terminating protected namespace still refuses stamp changes"
BG patch ns bp-sbx-held --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1
waitFor 30 bash -c "! kubectl --kubeconfig $KC --context $CTX get ns bp-sbx-held" && pass "the held namespace is gone" || fail "the held namespace stayed"
o=$(A label ns "$NS" krateo.io/sandbox-run-id=rforged --overwrite 2>&1); contains "$o" "forbidden" "an approver cannot touch a namespace at all (RBAC)"
expect "$(k get ns "$NS" -o jsonpath='{.metadata.labels.krateo\.io/sandbox-run-id}')" "$RID" "the stamp is unchanged after every attempt"
k delete ns team-a >/dev/null 2>&1 && pass "an ordinary namespace is deleted as usual" || fail "an ordinary namespace could not be deleted"

step "5. The result: Kyverno's background controller writes last-test and tested-digest, and the rollout guard admits it"
waitFor 90 k -n krateo-sandbox wait --for=condition=complete "job/sandbox-runner-$RID" --timeout=1s && pass "the runner Job completed" || { fail "the runner Job did not complete"; k -n krateo-sandbox describe job "sandbox-runner-$RID" 2>&1 | tail -15 | sed "s/^/      diag job: /"; k -n krateo-sandbox get events --sort-by=.lastTimestamp 2>&1 | tail -8 | cut -c1-400 | sed "s/^/      diag event: /"; k -n kyverno logs -l app.kubernetes.io/component=background-controller --tail=400 2>&1 | grep -iE "krateo-sandbox-run|generat|error|denied" | tail -12 | cut -c1-500 | sed "s/^/      diag bg: /"; }
waitFor 60 filled rollout web.last-test && pass "web.last-test was written" || fail "web.last-test was not written"
LT=$(rollout web.last-test)
case "$LT" in "Passed;$RID;20"*Z) pass "web.last-test = $LT";; *) fail "web.last-test = '$LT'";; esac
expect "$(rollout web.tested-digest)" sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa "web.tested-digest is the digest stamped on the run namespace"
expect "$(rollout other.stage)" platform "another blueprint's key survived the write"
o=$(A -n krateo-system patch cm blueprint-rollout --type merge -p '{"data":{"web.last-test":"Passed;forged;2026-12-05T00:00:00Z"}}' 2>&1); contains "$o" "blueprint-rollout: web: last-test, tested-digest and tested-contract are written by the platform only." "an approver cannot write last-test (the guard refuses)"
o=$(k -n krateo-system patch cm blueprint-rollout --type merge -p '{"data":{"web.tested-digest":"sha256:evil"}}' 2>&1); contains "$o" "written by the platform only" "cluster-admin cannot write tested-digest"
o=$(k --as=system:serviceaccount:krateo-sandbox:sandbox-runner -n krateo-system patch cm blueprint-rollout --type merge -p '{"data":{"web.last-test":"Passed;forged;x"}}' 2>&1); contains "$o" "forbidden" "the runner service account cannot write the rollout ConfigMap"
expect "$(rollout web.last-test)" "$LT" "last-test is unchanged after the forgeries"

# Diagnostic (informational): every runner pod now, and the log of each one that did not succeed.
sleep 8
k -n krateo-sandbox get pods -o wide 2>&1 | sed 's/^/      diag pods: /'
for p in $(k -n krateo-sandbox get pods -o name 2>/dev/null); do ph=$(k -n krateo-sandbox get "$p" -o jsonpath='{.status.phase}'); [ "$ph" = Succeeded ] || { echo "      diag $p ($ph) env/log:"; k -n krateo-sandbox get "$p" -o jsonpath='{.status.containerStatuses[0].state}{"\n"}{.metadata.annotations}{"\n"}' 2>&1 | sed 's/^/        /'; k -n krateo-sandbox logs "$p" --all-containers --tail=15 2>&1 | sed 's/^/        log: /'; }; done
step "6. Failure results (stub flows web-fail and web-badreason ran with web), and Approve"
for b in web-fail web-badreason; do waitFor 90 filled rollout $b.last-test || true; done
r1=$(RID_OF web-fail 2>/dev/null); LTF=$(rollout web-fail.last-test); LTB=$(rollout web-badreason.last-test)
case "$LTF" in "Failed;"*";install:helm-failed") pass "web-fail.last-test = $LTF";; *) fail "web-fail.last-test = '$LTF'";; esac
case "$LTB" in "Failed;"*";reason-malformed") pass "web-badreason.last-test = $LTB";; *) fail "web-badreason.last-test = '$LTB'";; esac
expect "$(rollout web-fail.tested-digest)" sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa "a failed run also records the digest it ran"
APP='{"data":{"approved.by":"admin-b","approved.at":"2026-12-05T09:00:00Z","approved.version":"1.0.0","approved.digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}'
o=$(B -n krateo-blueprint-records patch cm blueprint-record-web-fail --type merge -p "$APP" 2>&1); contains "$o" "the sandbox test has not passed for this digest" "a second admin cannot approve a blueprint whose test Failed"
o=$(k --as=admin-b --as-group=admins -n krateo-blueprint-records patch cm blueprint-record-web --type merge -p "$APP" 2>&1); contains "$o" "krateo:step-up-required acr=gold capability=blueprint.record.decide" "the same second admin WITHOUT krateo:loa:2 is refused with the step-up text"
o=$(B -n krateo-blueprint-records patch cm blueprint-record-web --type merge -p "$APP" 2>&1); contains "$o" "patched" "a second admin approves web after the Passed write (the record guard reads last-test)"

step "7. Teardown leaves nothing (request, run namespaces, Jobs, pods)"
sbx --set ttl=3h --set runner.sleepSeconds=6 --set teardownSchedule="*/1 * * * *" && pass "teardown schedule on (every minute)" || fail "upgrade"
waitFor 120 eq 0 bash -c "kubectl --kubeconfig $KC --context $CTX -n krateo-sandbox get cm -o name | grep -c 'configmap/run-'" && pass "every request was deleted once its result was written" || fail "a request is still there: $(k -n krateo-sandbox get cm -o name | grep 'configmap/run-' | tr '\n' ' ')"
waitFor 60 eq 0 runs_left && pass "no run namespace is left" || fail "run namespaces left: $(k get ns -o name | grep bp-sbx- | tr '\n' ' ')"
waitFor 90 eq 0 bash -c "kubectl --kubeconfig $KC --context $CTX -n krateo-sandbox get job,pod -o name | wc -l | tr -d ' '" && pass "no runner Job or pod is left" || fail "left: $(k -n krateo-sandbox get job,pod -o name | tr '\n' ' ')"
expect "$(k get all,resourcequota,limitrange,networkpolicy,rolebinding -A -l krateo.io/sandbox-run-id -o name | wc -l | tr -d ' ')" 0 "nothing anywhere still carries a run id"
A -n krateo-sandbox create cm run-web --from-literal=blueprint=web >/dev/null 2>&1 && pass "the slot run-web is free again" || fail "the slot run-web is still held"
waitFor 60 eq 1 runs_left && pass "a second test of the same blueprint runs"
RID2=$(RID_OF web); [ "$RID2" != "$RID" ] && pass "with a new run id ($RID2 is not $RID)" || fail "the same run id again"
waitFor 90 eq "$RID2" lastcol web.last-test && pass "and its result replaces the first (last-test now names $RID2)" || fail "the second result was not written"

step "8. Deadline, and a failing verdict (the verdict seam)"
sbx --set ttl=3h --set runner.sleepSeconds=6 --set activeDeadlineSeconds=60 --set stubVerdict=fail --set teardownSchedule="*/1 * * * *" && pass "upgraded: Job deadline 60 s, stub verdict fail"
A -n krateo-sandbox create cm run-web-hang --from-literal=blueprint=web-hang >/dev/null
# The reason guard: only the runner, on its own pod, can set the reason the write-back reads. The hang pod is live.
RH=$(RID_OF web-hang); HP=""
for _ in $(seq 1 60); do HP=$(k -n krateo-sandbox get pods -l "job-name=sandbox-runner-$RH" -o name 2>/dev/null | head -1)
  [ -n "$HP" ] && [ "$(k -n krateo-sandbox get "$HP" -o jsonpath='{.status.phase}')" = Running ] && break; sleep 2; done
HPN=${HP#pod/}
REASONMSG="a runner's reason is set by that runner on its own pod only."
SAR=system:serviceaccount:krateo-sandbox:sandbox-runner
o=$(k -n krateo-sandbox annotate pod "$HPN" krateo.io/sandbox-reason=forged --overwrite 2>&1); contains "$o" "$REASONMSG" "cluster-admin cannot set the reason on the runner pod"
o=$(k --as=system:serviceaccount:krateo-sandbox:default -n krateo-sandbox annotate pod "$HPN" krateo.io/sandbox-reason=forged --overwrite 2>&1); contains "$o" "forbidden" "another service account of the namespace cannot (RBAC)"
o=$(k --as="$SAR" -n krateo-sandbox annotate pod "$HPN" krateo.io/sandbox-reason=forged --overwrite 2>&1); contains "$o" "$REASONMSG" "the runner service account, used from outside a pod, cannot"
o=$(k --as="$SAR" --as-user-extra=authentication.kubernetes.io/pod-name=sandbox-runner-rzzzzzzzzzzz-zzzzz -n krateo-sandbox annotate pod "$HPN" krateo.io/sandbox-reason=forged --overwrite 2>&1); contains "$o" "$REASONMSG" "the runner service account, with another pod's name, cannot"
o=$(T -n krateo-sandbox annotate pod "$HPN" krateo.io/sandbox-reason=forged --overwrite 2>&1); contains "$o" "forbidden" "a tenant cannot"
o=$(A -n krateo-sandbox annotate pod "$HPN" krateo.io/sandbox-reason=forged --overwrite 2>&1); contains "$o" "forbidden" "an approver cannot"
o=$(k --as=system:serviceaccount:kyverno:kyverno-background-controller -n krateo-sandbox annotate pod "$HPN" krateo.io/sandbox-reason=forged --overwrite 2>&1); contains "$o" "forbidden" "Kyverno's background controller cannot (it holds no pod write)"
expect "$(k -n krateo-sandbox get pod "$HPN" -o jsonpath='{.metadata.annotations.krateo\.io/sandbox-reason}')" "" "the reason on the runner pod is unchanged after all of that"
o=$(k -n krateo-sandbox exec "$HPN" -- sh -c 'sa=/var/run/secrets/kubernetes.io/serviceaccount; curl -sS -o /dev/null -w "http=%{http_code}" --cacert $sa/ca.crt -H "Authorization: Bearer $(cat $sa/token)" -X PATCH -H "Content-Type: application/merge-patch+json" -d "{\"metadata\":{\"annotations\":{\"krateo.io/sandbox-reason\":\"install:own\"}}}" "https://kubernetes.default.svc/api/v1/namespaces/$NS/pods/$POD"' 2>&1); expect "$o" "http=200" "the runner, with its own token, on its own pod, can set the reason"
expect "$(k -n krateo-sandbox get pod "$HPN" -o jsonpath='{.metadata.annotations.krateo\.io/sandbox-reason}')" "install:own" "and the reason is what the runner wrote"
A -n krateo-sandbox create cm run-vfail --from-literal=blueprint=vfail >/dev/null
waitFor 100 filled rollout web-hang.last-test; waitFor 60 filled rollout vfail.last-test
case "$(rollout web-hang.last-test)" in "Failed;"*";deadline-exceeded") pass "web-hang.last-test = $(rollout web-hang.last-test)";; *) fail "web-hang.last-test = '$(rollout web-hang.last-test)'";; esac
case "$(rollout vfail.last-test)" in "Failed;"*";verdict:fail") pass "vfail.last-test = $(rollout vfail.last-test): a Complete Job with a fail verdict is Failed";; *) fail "vfail.last-test = '$(rollout vfail.last-test)'";; esac
waitFor 150 eq 0 runs_left && pass "both runs were torn down" || fail "run namespaces left: $(k get ns -o name | grep bp-sbx- | tr '\n' ' ')"

LTF2=$(rollout web-fail.last-test); case "$LTF2" in "Failed;"*";install:helm-failed") pass "web-fail.last-test is unchanged after the forgery attempts";; *) fail "web-fail.last-test = '$LTF2'";; esac

step "8b. The contract stamp, tested-contract, and rule 18 (a blueprint that opted in with contract.version v2)"
sbx --set ttl=3h --set runner.sleepSeconds=6 --set stubVerdict=pass --set teardownSchedule="*/1 * * * *" && pass "upgraded: stub verdict pass again" || fail "upgrade"
for b in cweb cplain cweb-fail; do record "$b"; done
for b in cweb cweb-fail; do A -n krateo-blueprint-records patch cm "blueprint-record-$b" --type merge -p '{"data":{"contract.version":"v2"}}' >/dev/null && pass "blueprint-record-$b opted in (contract.version v2)"; done
for b in cweb cplain cweb-fail; do A -n krateo-sandbox create cm "run-$b" --from-literal=blueprint=$b >/dev/null; done
RC=$(RID_OF cweb); RP2=$(RID_OF cplain); RF=$(RID_OF cweb-fail)
waitFor 60 k get ns "bp-sbx-$RC" && waitFor 60 k get ns "bp-sbx-$RP2" && waitFor 60 k get ns "bp-sbx-$RF" && pass "three run namespaces generated" || fail "run namespaces missing"
expect "$(k -n krateo-sandbox get cm run-cweb -o jsonpath='{.metadata.annotations.krateo\.io/chart-contract}')" v2 "the request of the opted-in blueprint carries krateo.io/chart-contract v2 (stamped from its record)"
expect "$(k -n krateo-sandbox get cm run-cplain -o jsonpath='{.metadata.annotations.krateo\.io/chart-contract}')" "" "the request of a blueprint that has not opted in carries it empty"
expect "$(k get ns "bp-sbx-$RC" -o jsonpath='{.metadata.labels.krateo\.io/contract-version}')" v2 "the opted-in run namespace carries the contract stamp, label krateo.io/contract-version=v2"
expect "$(k get ns "bp-sbx-$RF" -o jsonpath='{.metadata.labels.krateo\.io/contract-version}')" v2 "so does the other opted-in blueprint's"
expect "$(k get ns "bp-sbx-$RP2" -o json | python3 -c 'import json,sys;print("krateo.io/contract-version" in json.load(sys.stdin)["metadata"].get("labels",{}))')" False "a run namespace of a blueprint that has not opted in carries no stamp"
# The stamp is unforgeable like the others.
k create ns team-b >/dev/null 2>&1
o=$(k label ns team-b krateo.io/contract-version=v2 2>&1); contains "$o" "set by the platform only" "cluster-admin cannot stamp another namespace with the contract stamp"
o=$(k label ns "bp-sbx-$RP2" krateo.io/contract-version=v2 2>&1); contains "$o" "set by the platform only" "cluster-admin cannot opt a run namespace in"
o=$(k label ns "bp-sbx-$RC" krateo.io/contract-version- 2>&1); contains "$o" "set by the platform only" "cluster-admin cannot take a run out of the check"
o=$(k label ns "bp-sbx-$RC" krateo.io/contract-version=v3 --overwrite 2>&1); contains "$o" "set by the platform only" "nor change its value"
o=$(printf 'apiVersion: v1\nkind: Namespace\nmetadata: {name: lookalike2, labels: {krateo.io/contract-version: v2}}\n' | k create -f - 2>&1); contains "$o" "set by the platform only" "nor create a namespace that carries it"
o=$(A label ns team-b krateo.io/contract-version=v2 2>&1); contains "$o" "forbidden" "an approver cannot touch a namespace at all (RBAC)"
k delete ns team-b >/dev/null 2>&1
for b in cweb cplain cweb-fail; do waitFor 90 filled rollout $b.last-test; done
case "$(rollout cweb.last-test)" in "Passed;$RC;20"*Z) pass "cweb.last-test = $(rollout cweb.last-test)";; *) fail "cweb.last-test = '$(rollout cweb.last-test)'";; esac
expect "$(rollout cweb.tested-contract)" v2 "a stamped run that passed writes cweb.tested-contract v2, in the same patch as last-test"
case "$(rollout cplain.last-test)" in "Passed;$RP2;20"*Z) pass "cplain.last-test = $(rollout cplain.last-test)";; *) fail "cplain.last-test = '$(rollout cplain.last-test)'";; esac
expect "$(rolloutHas cplain.tested-contract)" no "a run without the stamp writes no tested-contract (nothing changes for a blueprint that has not opted in)"
case "$(rollout cweb-fail.last-test)" in "Failed;"*";install:helm-failed") pass "cweb-fail.last-test = $(rollout cweb-fail.last-test)";; *) fail "cweb-fail.last-test = '$(rollout cweb-fail.last-test)'";; esac
expect "$(rolloutHas cweb-fail.tested-contract)/$(rollout cweb-fail.tested-contract)" "yes/" "a stamped run that failed writes tested-contract as the empty string"
# Only the platform writes the key.
o=$(A -n krateo-system patch cm blueprint-rollout --type merge -p '{"data":{"cplain.tested-contract":"v2"}}' 2>&1); contains "$o" "blueprint-rollout: cplain: last-test, tested-digest and tested-contract are written by the platform only." "an approver cannot write tested-contract"
o=$(k -n krateo-system patch cm blueprint-rollout --type merge -p '{"data":{"cweb-fail.tested-contract":"v2"}}' 2>&1); contains "$o" "written by the platform only" "cluster-admin cannot forge a pass over a cleared tested-contract"
o=$(A -n krateo-system patch cm blueprint-rollout --type merge -p '{"data":{"cweb.tested-contract":""}}' 2>&1); contains "$o" "written by the platform only" "an approver cannot clear it either"
expect "$(rollout cweb.tested-contract)" v2 "tested-contract is unchanged after the forgeries"
# Rule 18 of the record guard: an approval for an opted-in blueprint also needs tested-contract v2.
APPC='{"data":{"approved.by":"admin-b","approved.at":"2026-12-05T09:00:00Z","approved.version":"1.0.0","approved.digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}'
o=$(B -n krateo-blueprint-records patch cm blueprint-record-cweb-fail --type merge -p "$APPC" 2>&1); contains "$o" "the sandbox test has not passed for this digest" "rule 18: an opted-in blueprint whose test failed is told the test did not pass (the first message)"
A -n krateo-blueprint-records patch cm blueprint-record-cplain --type merge -p '{"data":{"contract.version":"v2"}}' >/dev/null && pass "cplain opts in after its run (an approver may set contract.version at any time)"
o=$(B -n krateo-blueprint-records patch cm blueprint-record-cplain --type merge -p "$APPC" 2>&1); contains "$o" "blueprint-rollout: cplain: this blueprint has opted in to the blueprint contract (contract.version v2) and the sandbox test did not prove it for this digest (tested-contract v2 is required)." "rule 18: Passed and the right digest are not enough for an opted-in blueprint without tested-contract v2"
o=$(B -n krateo-blueprint-records patch cm blueprint-record-cweb --type merge -p "$APPC" 2>&1); contains "$o" "patched" "rule 18: the opted-in blueprint with a stamped pass and tested-contract v2 is approved"
# A new test that fails must clear the old proof. cweb is approved, so a new run of it is allowed once the first is torn down.
waitFor 150 eq 0 runs_left && pass "the first contract runs were torn down" || fail "run namespaces left: $(k get ns -o name | grep bp-sbx- | tr '\n' ' ')"
sbx --set ttl=3h --set runner.sleepSeconds=6 --set stubVerdict=fail --set teardownSchedule="*/1 * * * *" && pass "upgraded: stub verdict fail"
A -n krateo-sandbox create cm run-cweb --from-literal=blueprint=cweb >/dev/null
RC2=$(RID_OF cweb); [ -n "$RC2" ] && [ "$RC2" != "$RC" ] && pass "a second run of cweb ($RC2)" || fail "no second run of cweb"
waitFor 90 eq "$RC2" lastcol cweb.last-test && pass "its result replaced the first (last-test names $RC2)" || fail "the second result was not written"
case "$(rollout cweb.last-test)" in "Failed;$RC2;"*";verdict:fail") pass "cweb.last-test = $(rollout cweb.last-test)";; *) fail "cweb.last-test = '$(rollout cweb.last-test)'";; esac
expect "$(rolloutHas cweb.tested-contract)/$(rollout cweb.tested-contract)" "yes/" "the failed run cleared tested-contract: an earlier pass cannot outlive a new test"
waitFor 150 eq 0 runs_left && pass "the contract runs were torn down" || fail "run namespaces left: $(k get ns -o name | grep bp-sbx- | tr '\n' ' ')"

# An unstamped run REMOVES the key (a real deletion, not an empty value): "" always means the latest run was stamped and failed.
col_not() { [ "$(lastcol "$1")" != "$2" ]; }   # col_not KEY RUNID: the key's run id is no longer RUNID
rerun() {   # rerun BP PREVIOUS-RUN-ID: start a run of BP and wait until its result names another run
  A -n krateo-sandbox create cm "run-$1" --from-literal=blueprint="$1" >/dev/null || return 1
  waitFor 90 col_not "$1.last-test" "$2"
}
sbx --set ttl=3h --set runner.sleepSeconds=6 --set stubVerdict=pass --set teardownSchedule="*/1 * * * *" && pass "upgraded: stub verdict pass" || fail "upgrade"
expect "$(rolloutHas cweb.tested-contract)/$(rollout cweb.tested-contract)" "yes/" "before: cweb.tested-contract is the empty string (the last stamped run failed)"
A -n krateo-blueprint-records patch cm blueprint-record-cweb --type merge -p '{"data":{"contract.version":null}}' >/dev/null && pass "cweb opts out (an approver may remove contract.version at any time)" || fail "opt-out refused"
rerun cweb "$RC2" && pass "an unstamped run of cweb ended" || fail "no result of the unstamped run"
case "$(rollout cweb.last-test)" in "Passed;"*) pass "cweb.last-test = $(rollout cweb.last-test)";; *) fail "cweb.last-test = '$(rollout cweb.last-test)'";; esac
expect "$(rolloutHas cweb.tested-contract)" no "an unstamped run after a stamped failure REMOVED the key (absent, not an empty value)"
expect "$(rollout other.stage)" platform "other keys of the ConfigMap are untouched"
waitFor 150 eq 0 runs_left && pass "the unstamped run was torn down" || fail "run namespaces left"
# v2 -> absent
A -n krateo-blueprint-records patch cm blueprint-record-cweb --type merge -p '{"data":{"contract.version":"v2"}}' >/dev/null && pass "cweb opts in again"
RCX=$(lastcol cweb.last-test); rerun cweb "$RCX" && pass "a stamped run of cweb ended" || fail "no result of the stamped run"
expect "$(rollout cweb.tested-contract)" v2 "a stamped pass writes v2 again"
waitFor 150 eq 0 runs_left && pass "the stamped run was torn down" || fail "run namespaces left"
A -n krateo-blueprint-records patch cm blueprint-record-cweb --type merge -p '{"data":{"contract.version":null}}' >/dev/null && pass "cweb opts out again"
RCY=$(lastcol cweb.last-test); rerun cweb "$RCY" && pass "an unstamped run of cweb ended" || fail "no result of the unstamped run"
expect "$(rolloutHas cweb.tested-contract)" no "an unstamped run after a stamped pass REMOVED the v2 key"
# absent -> absent: another unstamped run, no key, no error
waitFor 150 eq 0 runs_left && pass "the run was torn down" || fail "run namespaces left"
RCZ=$(lastcol cweb.last-test); rerun cweb "$RCZ" && pass "a further unstamped run ended, with the key already absent (idempotent)" || fail "the run with an absent key wrote no result"
expect "$(rolloutHas cweb.tested-contract)" no "the key is still absent"
waitFor 150 eq 0 runs_left && pass "the run was torn down" || fail "run namespaces left"
step "9. The TTL alone removes a run whose teardown never fires"
sbx --set ttl=2m --set runner.sleepSeconds=6 --set stubVerdict=pass --set teardownSchedule="0 0 1 1 *" && pass "upgraded: TTL 2m, teardown schedule disabled"
A -n krateo-sandbox create cm run-ttlbp --from-literal=blueprint=ttlbp >/dev/null
waitFor 30 eq 1 runs_left && pass "the run exists"
waitFor 60 filled rollout ttlbp.last-test && pass "its result was written"
sleep 20; expect "$(k -n krateo-sandbox get cm run-ttlbp -o name 2>/dev/null)" "configmap/run-ttlbp" "the request is still there before the TTL (teardown is off)"
waitFor 130 eq "" bash -c "kubectl --kubeconfig $KC --context $CTX -n krateo-sandbox get cm run-ttlbp -o name 2>/dev/null" && pass "the TTL deleted the request" || fail "the request outlived its TTL"
waitFor 60 eq 0 runs_left && pass "and the run namespace is gone" || fail "the run namespace outlived its TTL"

step "10. Real mode (second layer's isolation): the per-run account, the run namespace's policies and the runner's own policy are generated and accepted"
# The runner image of this tree does not exist in a registry, so the Job's pod cannot start; what is proven here is what the
# policy generates and what the cluster accepts and grants, not a live run (that is a later change).
sbx --set runner.mode=real --set 'networkPolicy.apiServerCIDRs={192.0.2.1/32}' --set 'networkPolicy.egressDenyCIDRs={10.0.0.0/8,169.254.0.0/16}' \
    --set 'networkPolicy.dnsCIDRs={192.0.2.53/32}' --set teardownSchedule="0 0 1 1 *" \
    --set verdict.clickhouse.namespaceSelector.matchLabels.kubernetes\\.io/metadata\\.name=krateo-system \
    --set verdict.clickhouse.podSelector.matchLabels.app=krateo-clickstack-clickhouse-clickhouse --set verdict.clickhouse.port=8123 \
  && pass "upgraded to runner.mode real, with the required CIDRs" || { fail "real mode install"; exit 1; }
o=$(h -n kyverno upgrade --install blueprint-sandbox "$S/chart" --set runner.mode=real --set verdict.clickhouse.namespaceSelector.matchLabels.a=b --set verdict.clickhouse.podSelector.matchLabels.a=b --set verdict.clickhouse.port=8123 --dry-run 2>&1); contains "$o" "needs networkPolicy.apiServerCIDRs" "real mode refuses to render without the API server's addresses"
o=$(h -n kyverno upgrade --install blueprint-sandbox "$S/chart" --set runner.mode=real --set 'networkPolicy.apiServerCIDRs={192.0.2.1/32}' --set 'networkPolicy.egressDenyCIDRs={10.0.0.0/8}' --set 'networkPolicy.dnsCIDRs={192.0.2.53/32}' --dry-run 2>&1); contains "$o" "needs verdict.clickhouse.namespaceSelector" "real mode refuses to render without where ClickHouse is"
waitFor 60 k get ns krateo-sandbox-verdict && pass "the verdict namespace exists" || fail "verdict namespace missing"
expect "$(k -n krateo-sandbox-verdict get networkpolicy -o json | python3 -c 'import json,sys;print(sorted(x["metadata"]["name"] for x in json.load(sys.stdin)["items"]))')" "['sandbox-verdict-apiserver', 'sandbox-verdict-clickhouse', 'sandbox-verdict-default-deny', 'sandbox-verdict-dns']" "the verdict namespace has the four verdict NetworkPolicies"
expect "$(k -n krateo-sandbox-verdict get networkpolicy sandbox-verdict-clickhouse -o jsonpath='{.spec.egress[0].to[0].namespaceSelector.matchLabels} {.spec.egress[0].to[0].podSelector.matchLabels} {.spec.egress[0].ports[0].port}')" '{"kubernetes.io/metadata.name":"krateo-system"} {"app":"krateo-clickstack-clickhouse-clickhouse"} 8123' "ClickHouse egress follows the values"
waitFor 60 k -n krateo-sandbox get networkpolicy sandbox-runner && pass "the runner's NetworkPolicy exists in krateo-sandbox" || fail "runner NetworkPolicy missing"
expect "$(k -n krateo-sandbox get networkpolicy sandbox-runner -o jsonpath='{.spec.policyTypes[*]}')" "Ingress Egress" "it covers ingress and egress"
expect "$(k -n krateo-sandbox get networkpolicy sandbox-runner -o jsonpath='{.spec.podSelector.matchExpressions[0].key}/{.spec.podSelector.matchExpressions[0].operator}')" "krateo.io/sandbox-run-id/Exists" "it selects every runner pod by the run-id label"
expect "$(k -n krateo-sandbox get networkpolicy sandbox-runner -o jsonpath='{.spec.ingress}')" "" "it has no ingress rule"
expect "$(k -n krateo-sandbox get networkpolicy sandbox-runner -o jsonpath='{.spec.egress[*].to[*].ipBlock.cidr}')" "192.0.2.53/32 192.0.2.1/32" "its own rules hold no internet rule (DNS and API server addresses only) (the TCP 443 rule is the egress policy's)"
waitFor 60 k -n krateo-sandbox get networkpolicy sandbox-runner-egress && pass "the egress policy generated sandbox-runner-egress" || fail "sandbox-runner-egress missing"
expect "$(k -n krateo-sandbox get networkpolicy sandbox-runner-egress -o jsonpath='{.spec.egress[0].to[0].ipBlock.cidr} {.spec.egress[0].to[0].ipBlock.except[*]} {.spec.egress[0].ports[0].port}')" "0.0.0.0/0 10.0.0.0/8 169.254.0.0/16 443" "its internet rule is TCP 443 minus the denied ranges"
expect "$(k -n krateo-sandbox get serviceaccount sandbox-runner -o name 2>/dev/null)" "" "the shared runner service account no longer exists"
record realbp
# The run policy is updated in place; give Kyverno's controllers time to compile and load the real-mode version before a request.
waitFor 60 eq 1 bash -c "kubectl --kubeconfig $KC --context $CTX get generatingpolicy krateo-sandbox-run -o jsonpath='{.spec.variables[*].name}' | grep -c runnerAccess"
waitFor 60 eq true bash -c "kubectl --kubeconfig $KC --context $CTX get generatingpolicy krateo-sandbox-run -o jsonpath='{.status.conditionStatus.ready}'"; sleep 20
A -n krateo-sandbox create cm run-realbp --from-literal=blueprint=realbp >/dev/null && pass "a request for realbp is created"
RR=$(RID_OF realbp); NSR="bp-sbx-$RR"; SAN="sandbox-runner-$RR"
waitFor 60 k get ns "$NSR" && pass "run namespace $NSR generated" || fail "run namespace $NSR"
for r in networkpolicy/default-deny networkpolicy/allow-dns networkpolicy/allow-same-namespace networkpolicy/collector-egress-gateway rolebinding/sandbox-runner; do
  waitFor 30 k -n "$NSR" get "$r" && pass "$r exists in the run namespace" || fail "$r missing"; done
waitFor 30 k -n krateo-sandbox get serviceaccount "$SAN" && pass "ServiceAccount $SAN exists in krateo-sandbox" || fail "ServiceAccount $SAN missing"
expect "$(k -n krateo-sandbox get rolebinding "$SAN" -o jsonpath='{.roleRef.kind}/{.roleRef.name} {.subjects[0].name}')" "Role/sandbox-runner $SAN" "its RoleBinding binds the Role that sets the reason on a pod"
expect "$(k -n "$NSR" get rolebinding sandbox-runner -o jsonpath='{.roleRef.kind}/{.roleRef.name} {.subjects[0].namespace}/{.subjects[0].name}')" "ClusterRole/krateo-sandbox-runner krateo-sandbox/$SAN" "the run namespace's RoleBinding names this run's account, not a shared one"
waitFor 60 k -n krateo-sandbox get job "sandbox-runner-$RR" && pass "the runner Job is generated" || fail "runner Job missing"
expect "$(k -n krateo-sandbox get job "sandbox-runner-$RR" -o jsonpath='{.spec.template.spec.serviceAccountName}')" "$SAN" "the Job runs as the run's own account"
expect "$(k -n "$NSR" get networkpolicy allow-dns -o jsonpath='{.spec.policyTypes[*]} {.spec.egress[0].to[0].podSelector.matchLabels.k8s-app} {.spec.egress[0].to[1].ipBlock.cidr} {.spec.egress[0].ports[*].port}')" "Egress kube-dns 192.0.2.53/32 53 53" "allow-dns: egress to the DNS pods and the DNS address of the values, on 53"
expect "$(k -n "$NSR" get networkpolicy allow-same-namespace -o jsonpath='{.spec.policyTypes[*]} {.spec.ingress[0].from[0].podSelector} {.spec.egress[0].to[0].podSelector}')" "Ingress Egress {} {}" "allow-same-namespace: the run's own pods, both ways"
expect "$(k -n "$NSR" get networkpolicy collector-egress-gateway -o jsonpath='{.spec.policyTypes[*]} {.spec.podSelector.matchLabels}')" 'Egress {"app.kubernetes.io/instance":"sandbox-collector","app.kubernetes.io/name":"opentelemetry-collector"}' "collector-egress-gateway selects the collector's pods only"
expect "$(k -n "$NSR" get networkpolicy collector-egress-gateway -o jsonpath='{.spec.egress[0].to[0].namespaceSelector.matchLabels} {.spec.egress[0].to[0].podSelector.matchLabels} {.spec.egress[0].ports[0].port}')" '{"kubernetes.io/metadata.name":"krateo-system"} {"app.kubernetes.io/component":"krateo-otel-gateway"} 4317' "it reaches the gateway by the component label alone, on 4317"
expect "$(k -n "$NSR" get networkpolicy -o json | python3 -c 'import json,sys;print(sorted(x["metadata"]["name"] for x in json.load(sys.stdin)["items"]))')" "['allow-dns', 'allow-same-namespace', 'collector-egress-gateway', 'default-deny']" "the run namespace has exactly these four NetworkPolicies"
# What the run's account can and cannot do, as the API server's authorizer answers (a SubjectAccessReview per question; the
# reason of an allow, which names the binding, is printed when an unexpected allow is found).
RSA="system:serviceaccount:krateo-sandbox:$SAN"
SARPY='import json,sys
d=json.load(sys.stdin)["status"]
print("yes" if d.get("allowed") else "no")
if d.get("allowed"): sys.stderr.write("      allowed by: %s\n" % d.get("reason"))'
can() {   # can VERB GROUP RESOURCE [SUBRESOURCE [NAMESPACE [NAME]]]  ->  yes | no
  local v=$1 g=$2 r=$3 sub=${4:-} ns=${5:-} nm=${6:-}
  cat <<YAML | k create -o json -f - 2>&1 | python3 -c "$SARPY"
apiVersion: authorization.k8s.io/v1
kind: SubjectAccessReview
spec:
  user: $RSA
  groups: [system:serviceaccounts, "system:serviceaccounts:krateo-sandbox", system:authenticated]
  resourceAttributes: {verb: "$v", group: "$g", resource: "$r", subresource: "$sub", namespace: "$ns", name: "$nm"}
YAML
}
expect "$(can create apps deployments "" "$NSR")" yes "the run's account can create deployments in its run namespace"
expect "$(can create "" secrets "" "$NSR")" yes "and Secrets there (Helm's release storage)"
expect "$(can get "" pods "" "$NSR")" yes "and read pods there (readiness)"
for v in create delete update patch deletecollection get list watch; do expect "$(can "$v" networking.k8s.io networkpolicies "" "$NSR")" no "it cannot $v networkpolicies in its run namespace"; done
expect "$(can create "" resourcequotas "" "$NSR")" no "it cannot change the run's quota"
expect "$(can create "" pods exec "$NSR")" no "it cannot exec into a pod"
expect "$(can get "" secrets "" krateo-system)" no "it cannot read Secrets of krateo-system"
expect "$(can get "" configmaps "" krateo-system)" no "or ConfigMaps of krateo-system"
expect "$(can patch "" configmaps "" krateo-system blueprint-rollout)" no "or write the rollout ConfigMap"
expect "$(can get "" secrets "" krateo-sandbox)" no "or read Secrets of krateo-sandbox"
expect "$(can get "" configmaps "" krateo-sandbox)" no "or ConfigMaps of krateo-sandbox"
expect "$(can create apps deployments "" default)" no "or create anything in another namespace"
expect "$(can get "" namespaces)" no "it cannot read namespaces (cluster-scoped)"
expect "$(can get rbac.authorization.k8s.io clusterroles)" no "it cannot read clusterroles"
expect "$(can get rbac.authorization.k8s.io clusterrolebindings)" no "it cannot read clusterrolebindings"
expect "$(can get apiextensions.k8s.io customresourcedefinitions)" no "it cannot read customresourcedefinitions"
expect "$(can get "" nodes)" no "it cannot read nodes"
expect "$(can create rbac.authorization.k8s.io clusterroles)" no "it cannot create a ClusterRole"
expect "$(can bind rbac.authorization.k8s.io clusterroles "" "" krateo-sandbox-runner)" no "it cannot bind roles"
expect "$(can escalate rbac.authorization.k8s.io roles "" "$NSR")" no "it cannot escalate a role"
expect "$(can patch "" pods "" krateo-sandbox)" yes "it can patch pods of krateo-sandbox (its reason annotation; the reason guard confines it to its own pod)"
o=$(k --as="$RSA" -n "$NSR" delete networkpolicy default-deny 2>&1); contains "$o" "forbidden" "deleting the run's default-deny is refused"
o=$(k --as=system:serviceaccount:krateo-sandbox:sandbox-runner-rzzzzzzzzzzz -n "$NSR" get pods 2>&1); contains "$o" "forbidden" "another run's account holds nothing in this run namespace"
# The reason guard in real mode: the run's account counts only from its own pod, and the shared account's name is no longer enough.
RP=$(k -n krateo-sandbox get pods -l "job-name=sandbox-runner-$RR" -o name 2>/dev/null | head -1); RPN=${RP#pod/}
if [ -n "$RPN" ]; then
  RM="a runner's reason is set by that runner on its own pod only."
  o=$(k -n krateo-sandbox annotate pod "$RPN" krateo.io/sandbox-reason=forged --overwrite 2>&1); contains "$o" "$RM" "real mode: cluster-admin cannot set the reason on the runner pod"
  o=$(k --as="$RSA" -n krateo-sandbox annotate pod "$RPN" krateo.io/sandbox-reason=forged --overwrite 2>&1); contains "$o" "$RM" "real mode: the run's account, used from outside the pod, cannot"
  o=$(k --as="$RSA" --as-user-extra=authentication.kubernetes.io/pod-name="$RPN" -n krateo-sandbox annotate pod "$RPN" krateo.io/sandbox-reason=install:x --overwrite 2>&1); expect "$(grep -c 'annotated' <<<"$o")" 1 "real mode: the run's account, on the pod its token was issued to, can"
else fail "no runner pod to test the real-mode reason guard against"; fi
# The phase (docs "The phase"): the run's own account may set krateo.io/sandbox-phase(-at) on its own pod, from the pod, and nothing else may.
if [ -n "$RPN" ]; then
  PM="a runner's reason is set by that runner on its own pod only."
  PAT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  o=$(k -n krateo-sandbox annotate pod "$RPN" krateo.io/sandbox-phase=testing krateo.io/sandbox-phase-at="$PAT" --overwrite 2>&1); contains "$o" "$PM" "real mode: cluster-admin cannot set the phase"
  o=$(A -n krateo-sandbox annotate pod "$RPN" krateo.io/sandbox-phase=testing krateo.io/sandbox-phase-at="$PAT" --overwrite 2>&1); expect "$(grep -c 'annotated' <<<"$o")" 0 "real mode: an approver cannot set the phase"
  o=$(k --as="$RSA" -n krateo-sandbox annotate pod "$RPN" krateo.io/sandbox-phase=testing krateo.io/sandbox-phase-at="$PAT" --overwrite 2>&1); contains "$o" "$PM" "real mode: the run's account, used from outside the pod, cannot set the phase"
  PA="--as=$RSA --as-user-extra=authentication.kubernetes.io/pod-name=$RPN -n krateo-sandbox"
  o=$(k $PA annotate pod "$RPN" krateo.io/sandbox-phase=installing krateo.io/sandbox-phase-at="$PAT" --overwrite 2>&1); expect "$(grep -c 'annotated' <<<"$o")" 1 "real mode: the run's own pod can set the phase installing, with a UTC time"
  o=$(k $PA annotate pod "$RPN" krateo.io/sandbox-phase=cleaning-up --overwrite 2>&1); contains "$o" "installing or testing" "a phase outside the closed set is refused"
  o=$(k $PA annotate pod "$RPN" krateo.io/sandbox-phase-at=yesterday --overwrite 2>&1); contains "$o" "UTC (RFC 3339)" "a time that is not UTC RFC 3339 is refused"
  expect "$(A -n krateo-sandbox get pod "$RPN" -o jsonpath='{.metadata.annotations.krateo\.io/sandbox-phase}')" installing "an approver group reads the phase from the pod"
  expect "$(A -n krateo-sandbox auth can-i get pods 2>&1)" yes "the approver group can read pods in the sandbox namespace"
  expect "$(A -n krateo-sandbox auth can-i get pods --subresource=log 2>&1)" no "and cannot read their logs"
  expect "$(A -n krateo-sandbox auth can-i create pods --subresource=exec 2>&1)" no "and cannot exec into them"
fi
# The run's account may change only the reason of a pod of its own run (admission, same policy as the reason guard): a second run
# supplies another run's pod. Its pod may sit in ImagePullBackOff; it exists, which is all that is needed.
record realbp2
A -n krateo-sandbox create cm run-realbp2 --from-literal=blueprint=realbp2 >/dev/null
RR2=$(RID_OF realbp2); RSA2="system:serviceaccount:krateo-sandbox:sandbox-runner-$RR2"; RPN2=""
for _ in $(seq 1 60); do RPN2=$(k -n krateo-sandbox get pods -l "job-name=sandbox-runner-$RR2" -o name 2>/dev/null | head -1); RPN2=${RPN2#pod/}; [ -n "$RPN2" ] && break; sleep 2; done
if [ -n "$RPN" ] && [ -n "$RPN2" ]; then
  RM2="a runner may change the reason of a pod of its own run and nothing else."
  AS="--as=$RSA --as-user-extra=authentication.kubernetes.io/pod-name=$RPN -n krateo-sandbox"
  o=$(k $AS annotate pod "$RPN2" krateo.io/sandbox-reason=install:x --overwrite 2>&1); contains "$o" "set by that runner on its own pod only" "run A cannot set the reason on run B's pod"
  o=$(k $AS label pod "$RPN2" foo=bar 2>&1); contains "$o" "$RM2" "run A cannot change anything else on run B's pod"
  o=$(k $AS label pod "$RPN" krateo.io/sandbox-run-id- 2>&1); contains "$o" "$RM2" "run A cannot remove its own pod's run-id label"
  o=$(k $AS label pod "$RPN" krateo.io/sandbox-run-id="$RR2" --overwrite 2>&1); contains "$o" "$RM2" "run A cannot relabel its own pod as run B"
  o=$(k $AS label pod "$RPN" foo=bar 2>&1); contains "$o" "$RM2" "run A cannot add a label to its own pod"
  o=$(k $AS annotate pod "$RPN" foo=bar 2>&1); contains "$o" "$RM2" "run A cannot add another annotation to its own pod"
  expect "$(k -n krateo-sandbox get pod "$RPN2" -o jsonpath='{.metadata.labels.foo} {.metadata.labels.krateo\.io/sandbox-run-id}')" " $RR2" "run B's pod is unchanged after all of that"
  expect "$(k -n krateo-sandbox get pod "$RPN" -o jsonpath='{.metadata.labels.foo} {.metadata.labels.krateo\.io/sandbox-run-id}')" " $RR" "and so is run A's"
  o=$(k $AS annotate pod "$RPN" krateo.io/sandbox-reason=install:again --overwrite 2>&1); contains "$o" "annotated" "run A can still set its own reason"
  o=$(k --as=system:serviceaccount:krateo-sandbox:sandbox-runner --as-user-extra=authentication.kubernetes.io/pod-name="$RPN" -n krateo-sandbox label pod "$RPN" foo=bar 2>&1); contains "$o" "forbidden" "the old shared account holds nothing (and has no binding in real mode)"
else fail "no runner pods of two runs to test the cross-run guard against"; fi
k -n krateo-sandbox delete cm run-realbp2 >/dev/null
# Teardown removes everything the run generated, the account included.
k -n krateo-sandbox delete cm run-realbp >/dev/null
waitFor 60 eq 0 runs_left && pass "the real-mode run namespace is gone with its request" || fail "run namespaces left: $(k get ns -o name | grep bp-sbx- | tr '\n' ' ')"
waitFor 30 eq "" bash -c "kubectl --kubeconfig $KC --context $CTX -n krateo-sandbox get serviceaccount $SAN -o name 2>/dev/null" && pass "and the run's ServiceAccount is gone" || fail "ServiceAccount $SAN outlived the run"
