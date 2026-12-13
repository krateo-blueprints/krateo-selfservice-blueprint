#!/usr/bin/env bash
# Live test of the image index guard (templates/image-index-policy.yaml), and of the approver RBAC with the record guard
# (templates/approver-rbac.yaml, impersonating a user in an approver group), on a throw-away kind cluster with
# the real Kyverno the chart targets (Kyverno 3.9.2 = v1.19.2, as docs/blueprint-rollout.md requires).
#
# The cluster's whole life is inside this one script: create, install, test, delete by its exact name (trap, so
# also on failure). Run it inside one heavy-job slot:   ~/krateo/heavy.sh blueprint-rollout/hack/kind-test.sh
# It never touches another cluster, writes only its own kubeconfig (every kubectl/helm call names it), refuses to
# start with less than 10 GiB free in the container runtime, and never reads a Secret.
# Needs kind, kubectl, helm and docker on PATH. Env: KIND_NODE_IMAGE (default kindest/node:v1.36.4).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-kindest/node:v1.36.4}"
kyverno_chart=3.9.2
cluster="index-guard-e2e-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }

docker pull -q "$node_image" >/dev/null
free_kb="$(docker run --rm --entrypoint df "$node_image" -Pk / | awk 'NR==2{print $4}')"; echo "free in the container runtime: ${free_kb} KiB"
[ -n "$free_kb" ] && [ "$free_kb" -ge $((10 * 1024 * 1024)) ] || { echo "FAIL: less than 10 GiB free in the container runtime (${free_kb:-unknown} KiB)"; exit 1; }

cp -R "$here" "$work/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
for i in kyverno kyvernopre background-controller; do
  img="reg.kyverno.io/kyverno/$i:v1.19.2"
  if docker image inspect "$img" >/dev/null 2>&1; then kind load docker-image "$img" --name "$cluster" >/dev/null; fi
done
helm --kubeconfig "$kc" --kube-context "kind-$cluster" install kyverno kyverno --repo https://kyverno.github.io/kyverno \
  --version "$kyverno_chart" -n kyverno --create-namespace --wait --timeout 6m \
  --set cleanupController.enabled=false --set reportsController.enabled=false --set admissionController.replicas=1
K -n kyverno get deploy -o wide | sed -n 1,5p
# A ready Deployment is not a serving webhook: wait (bounded, 180s) until Kyverno's policy-validation webhook answers a
# server-side dry run of a minimal valid ValidatingPolicy, the path the chart install takes next.
webhook_deadline=$((SECONDS + 180))
until K apply --dry-run=server -f - >/dev/null 2>"$work/probe.err" <<'YAML'
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata: {name: readiness-probe}
spec:
  validationActions: [Audit]
  matchConstraints: {resourceRules: [{apiGroups: [""], apiVersions: [v1], operations: [CREATE], resources: [configmaps]}]}
  validations: [{expression: "true", message: "probe"}]
YAML
do
  [ "$SECONDS" -lt "$webhook_deadline" ] || { echo "FAIL: the Kyverno policy-validation webhook did not answer within 180s: $(head -c 300 "$work/probe.err")"; exit 1; }
  sleep 2
done
echo "PASS: Kyverno policy webhook answers"

ns=krateo-blueprint-records
writer="system:serviceaccount:krateo-system:cmp-usage-collector-index-writer"
K create namespace krateo-system
# The rollout ConfigMap the record guard reads at approval time (rule 18) is created, empty, by the chart itself
# (templates/config.yaml): no test result in it.
# Setup as cluster-admin, BEFORE the guards exist: the blueprint record for "web" (approved digest A) and a
# record that has no approval yet ("raw"). The writer's RBAC is not the chart's job (docs), so grant it here.
K create namespace "$ns"
K label namespace "$ns" app.kubernetes.io/part-of=krateo-blueprint-rollout
A="$(printf 'a%.0s' $(seq 64))"; B="$(printf 'b%.0s' $(seq 64))"
I1="sha256:$(printf '1%.0s' $(seq 64))"; I2="sha256:$(printf '2%.0s' $(seq 64))"
K -n "$ns" create configmap blueprint-record-web --from-literal=approved.digest="sha256:$A" --from-literal=chart.digest="sha256:$A" --from-literal=chart.metering=adapter --from-literal=approved.metering=adapter
K -n "$ns" create configmap blueprint-record-raw --from-literal=chart.url=x
K -n "$ns" create role index-writer --verb=get,create,update,patch,delete --resource=configmaps
K -n "$ns" create rolebinding index-writer --role=index-writer --user="$writer"
K -n "$ns" create rolebinding registrant --role=index-writer --user=reg-user
helm --kubeconfig "$kc" --kube-context "kind-$cluster" install blueprint-rollout "$work/chart" \
  --set createRecordNamespace=false --set 'imageIndex.writers={'"$writer"'}' \
  --set imageIndex.platformAnchor.version=v0-1-0 --set imageIndex.platformAnchor.namespace=krateo-system --set imageIndex.platformAnchor.name=installer
if ! K wait --for=jsonpath='{.status.conditionStatus.ready}'=true validatingpolicy/krateo-blueprint-image-index --timeout=120s; then
  K get validatingpolicy krateo-blueprint-image-index -o jsonpath='{.status}{"\n"}'; K -n kyverno logs deploy/kyverno-admission-controller --tail=40 || true; exit 1
fi
# Admission webhooks for a new policy are configured asynchronously: wait until a refusal is served.
for i in $(seq 60); do
  out="$(K -n "$ns" create configmap blueprint-images-probe --from-literal=metering=host 2>&1 || true)"
  case "$out" in *"only the blueprint image index writer"*) break;; esac; sleep 2
done
case "$out" in *"only the blueprint image index writer"*) ;; *) echo "FAIL: guard never became active: $out"; exit 1;; esac

pass=0; fail=0
# expect <allow|deny:fragment> <description> -- kubectl-args...
expect() {
  local want="$1" what="$2"; shift 3
  local out rc=0; out="$("$@" 2>&1)" || rc=$?
  case "$want" in
    allow) if [ $rc -eq 0 ]; then pass=$((pass+1)); echo "ok   $what"; else fail=$((fail+1)); echo "FAIL $what: wanted allow, got: $out"; fi;;
    deny:*) if [ $rc -ne 0 ] && [[ "$out" == *"${want#deny:}"* ]]; then pass=$((pass+1)); echo "ok   $what -> ${want#deny:}"; else fail=$((fail+1)); echo "FAIL $what: wanted deny '${want#deny:}', got rc=$rc: $out"; fi;;
  esac
}
asW() { K -n "$ns" --as "$writer" "$@"; }
asAdmin() { K -n "$ns" "$@"; }
cm() { # cm <name> <data json object> -> a ConfigMap manifest on stdout
  printf '{"apiVersion":"v1","kind":"ConfigMap","metadata":{"name":"%s","namespace":"%s"},"data":%s}' "$1" "$ns" "$2"; }
create_idx() { cm "$1" "$2" | asW create -f -; }
KEYA="sha256-$A"; KEYB="sha256-$B"

expect allow "writer creates an index whose key is the record's approved.digest" -- create_idx blueprint-images-web "{\"metering\":\"adapter\",\"$KEYA\":\"$I1\"}"
expect "deny:only the blueprint image index writer" "cluster-admin cannot create an index" -- asAdmin create configmap blueprint-images-other --from-literal=metering=host
expect "deny:only the blueprint image index writer" "cluster-admin cannot update an index" -- asAdmin patch configmap blueprint-images-web --type merge -p '{"data":{"metering":"adapter"}}'
expect "deny:only the blueprint image index writer" "cluster-admin cannot delete an index" -- asAdmin delete configmap blueprint-images-web
expect "deny:an image index cannot be deleted" "the writer cannot delete an index" -- asW delete configmap blueprint-images-web
expect allow "writer adds an image digest to an existing key" -- asW patch configmap blueprint-images-web --type merge -p "{\"data\":{\"$KEYA\":\"$I1,$I2\"}}"
expect "deny:image digests cannot be removed" "writer cannot remove an image digest" -- asW patch configmap blueprint-images-web --type merge -p "{\"data\":{\"$KEYA\":\"$I2\"}}"
expect "deny:a chart digest cannot be removed" "writer cannot remove a digest key" -- asW patch configmap blueprint-images-web --type merge -p "{\"data\":{\"$KEYA\":null}}"
expect "deny:approved digest of the blueprint record" "writer cannot add a key that is not the approved digest" -- asW patch configmap blueprint-images-web --type merge -p "{\"data\":{\"$KEYB\":\"$I1\"}}"
expect "deny:metering must be adapter or host" "writer cannot set an invalid metering" -- asW patch configmap blueprint-images-web --type merge -p '{"data":{"metering":"both"}}'
expect "deny:metering must equal the blueprint record" "writer cannot set a metering the record did not approve" -- asW patch configmap blueprint-images-web --type merge -p '{"data":{"metering":"host"}}'
expect allow "writer keeps the record's metering" -- asW patch configmap blueprint-images-web --type merge -p '{"data":{"metering":"adapter"}}'
expect "deny:the image digests of a chart are" "writer cannot add a malformed image digest" -- asW patch configmap blueprint-images-web --type merge -p "{\"data\":{\"$KEYA\":\"$I1,$I2,sha256:xyz\"}}"
expect "deny:the only keys are metering" "writer cannot add an unknown key" -- asW patch configmap blueprint-images-web --type merge -p '{"data":{"note":"x"}}'
expect "deny:approved digest of the blueprint record" "no key while the record has no approval" -- create_idx blueprint-images-raw "{\"metering\":\"host\",\"$KEYA\":\"$I1\"}"
expect "deny:has no approval yet" "no index for a record without approval" -- asW create configmap blueprint-images-raw --from-literal=metering=host
expect allow "a ConfigMap with the same name outside the record namespace is not guarded" -- K -n default create configmap blueprint-images-web --from-literal=x=y

# chart.metering through the record guard, then the index must follow the record.
rec() { local j="$1"; shift; printf '{"apiVersion":"v1","kind":"ConfigMap","metadata":{"name":"blueprint-record-m1","namespace":"%s"},"data":%s}' "$ns" "$j" | K -n "$ns" --as reg-user "$@"; }
mk() { rec "{\"chart.url\":\"oci://x\",\"chart.version\":\"1\",\"chart.digest\":\"sha256:$A\",\"registered.by\":\"reg-user\",\"registered.at\":\"t0\",\"chart.by\":\"reg-user\",\"chart.at\":\"t0\",\"chart.metering\":\"$1\"}" create -f -; }
expect "deny:chart.metering must be adapter or host" "registrant cannot register an invalid chart.metering" -- mk both
expect allow "registrant registers chart.metering host" -- mk host
expect "deny:chart.at must be set to the time" "chart.metering cannot change without a new submission" -- K -n "$ns" --as reg-user patch configmap blueprint-record-m1 --type merge -p '{"data":{"chart.metering":"adapter"}}'
expect allow "chart.metering changes as a new submission (new chart.at)" -- K -n "$ns" --as reg-user patch configmap blueprint-record-m1 --type merge -p '{"data":{"chart.metering":"adapter","chart.at":"t1"}}'
expect "deny:has no approval yet" "an index cannot follow a record that is only submitted" -- create_idx blueprint-images-m1 '{"metering":"host"}'
# A new submission moves chart.metering of the approved record "web"; the index follows the APPROVAL, not the submission.
expect allow "registrant submits web with chart.metering host (pending)" -- K -n "$ns" --as reg-user patch configmap blueprint-record-web --type merge -p '{"data":{"chart.metering":"host","chart.by":"reg-user","chart.at":"t1"}}'
expect "deny:metering must equal the blueprint record" "the index cannot follow a pending submission" -- asW patch configmap blueprint-images-web --type merge -p '{"data":{"metering":"host"}}'
expect allow "the index keeps the approved metering" -- asW patch configmap blueprint-images-web --type merge -p '{"data":{"metering":"adapter"}}'

F="the image index writer can change image indexes only"
expect "deny:$F" "the writer cannot patch a blueprint record" -- asW patch configmap blueprint-record-web --type merge -p '{"data":{"note":"x"}}'
expect "deny:$F" "the writer cannot create a record" -- asW create configmap blueprint-record-new --from-literal=chart.url=x
expect "deny:$F" "the writer cannot delete a record" -- asW delete configmap blueprint-record-web
expect "deny:$F" "the writer cannot create foo" -- asW create configmap foo --from-literal=a=b
expect "deny:there is no blueprint record for this index" "the writer cannot create an index for an unregistered blueprint" -- asW create configmap blueprint-images-ghost --from-literal=metering=host
expect allow "cluster-admin may still touch a non-index ConfigMap (not this guard's business)" -- asAdmin create configmap foo --from-literal=a=b

# Approver RBAC (templates/approver-rbac.yaml): a user in an approver group, as the portal's Approve step runs. The record guard
# still evaluates every write, and the approver can reach nothing that could widen the approver list.
appr=admins; me=approver-u
asU() { K --as "$me" --as-group "$appr" "$@"; }
# expect_can <yes|no> <description> -- <kubectl auth can-i args>; decided by the API server's SelfSubjectAccessReview.
expect_can() {
  local want="$1" what="$2"; shift 3
  local out; out="$(asU auth can-i "$@" 2>/dev/null || true)"; out="${out%%$'\n'*}"
  if [ "$out" = "$want" ]; then pass=$((pass+1)); echo "ok   can-i $what -> $want"; else fail=$((fail+1)); echo "FAIL can-i $what: wanted $want, got '$out'"; fi
}
settings_json="$(K -n krateo-system get configmap blueprint-rollout-settings -o jsonpath='{.data.approverGroups}')"
if [ "$settings_json" = '["admins"]' ]; then pass=$((pass+1)); echo "ok   settings render in krateo-system"; else fail=$((fail+1)); echo "FAIL settings in krateo-system: '$settings_json'"; fi
if K -n "$ns" get configmap blueprint-rollout-settings >/dev/null 2>&1; then fail=$((fail+1)); echo "FAIL settings also exist in the record namespace"; else pass=$((pass+1)); echo "ok   no settings ConfigMap in the record namespace"; fi
expect allow "remove the scratch ConfigMap foo the earlier case left in the record namespace" -- asAdmin delete configmap foo
other="$(K -n "$ns" get configmap -o name | grep -v -e '/blueprint-record-' -e '/blueprint-images-' -e '/kube-root-ca.crt$' || true)"
if [ -z "$other" ]; then pass=$((pass+1)); echo "ok   the record namespace holds only records and image indexes"; else fail=$((fail+1)); echo "FAIL the record namespace holds: $other"; fi
if [ -z "$(K get clusterrole,clusterrolebinding -l app.kubernetes.io/part-of=krateo-blueprint-rollout -o name)" ]; then pass=$((pass+1)); echo "ok   the chart created no ClusterRole or ClusterRoleBinding"; else fail=$((fail+1)); echo "FAIL the chart created a cluster-scoped RBAC object"; fi
expect_can yes "approver can patch a record" -- patch configmaps/blueprint-record-x -n "$ns"
expect_can yes "approver can get a record" -- get configmaps/blueprint-record-x -n "$ns"
expect_can no "approver cannot list configmaps in the record namespace" -- list configmaps -n "$ns"
expect_can no "approver cannot create a configmap in the record namespace" -- create configmaps -n "$ns"
expect_can no "approver cannot update a configmap in the record namespace" -- update configmaps/blueprint-record-x -n "$ns"
expect_can no "approver cannot delete a record" -- delete configmaps/blueprint-record-x -n "$ns"
expect_can yes "approver can get the settings" -- get configmaps/blueprint-rollout-settings -n krateo-system
expect_can yes "approver can get the rollout ConfigMap" -- get configmaps/blueprint-rollout -n krateo-system
for v in patch update delete; do
  expect_can no "approver cannot $v the settings" -- "$v" configmaps/blueprint-rollout-settings -n krateo-system
  expect_can no "approver cannot $v the rollout ConfigMap" -- "$v" configmaps/blueprint-rollout -n krateo-system
done
expect_can no "approver cannot create configmaps in krateo-system" -- create configmaps -n krateo-system
expect_can no "approver cannot get another ConfigMap in krateo-system" -- get configmaps/other -n krateo-system
expect_can no "approver cannot read Secrets cluster-wide" -- get secrets --all-namespaces
for n in "$ns" krateo-system kyverno default; do
  expect_can no "approver cannot get Secrets in $n" -- get secrets -n "$n"
  expect_can no "approver cannot list Secrets in $n" -- list secrets -n "$n"
done
# The widget and RESTAction kinds are not installed on this cluster, and `kubectl auth can-i` treats a kind it cannot discover as
# cluster-scoped. So these are SelfSubjectAccessReviews made as the approver, with the namespace set explicitly.
# expect_sar <yes|no> <description> <namespace> <verb> <group> <resource>
expect_sar() {
  local want="$1" what="$2" sns="$3" verb="$4" grp="$5" res="$6" out got=no
  out="$(printf '{"apiVersion":"authorization.k8s.io/v1","kind":"SelfSubjectAccessReview","spec":{"resourceAttributes":{"namespace":"%s","verb":"%s","group":"%s","resource":"%s"}}}' "$sns" "$verb" "$grp" "$res" \
    | asU create --validate=false -f - -o jsonpath='{.status.allowed}' 2>&1 || true)"
  case "$out" in true) got=yes;; false) got=no;; *) got="error: $out";; esac
  if [ "$got" = "$want" ]; then pass=$((pass+1)); echo "ok   SAR $what -> $want"; else fail=$((fail+1)); echo "FAIL SAR $what: wanted $want, got '$out'"; fi
}
W=widgets.templates.krateo.io
expect_sar no "approver cannot read widgets (the page chart grants that, not this one)" default get $W buttons
expect_sar no "approver cannot read RESTActions (the page chart grants that, not this one)" default get templates.krateo.io restactions
expect_can no "approver cannot read cluster-wide" -- get namespaces
# The chart renders nothing in a namespace it does not create or the platform does not guarantee: every namespaced object of the
# release is in the record namespace or krateo-system (the settings and rollout namespace).
nss="$(helm --kubeconfig "$kc" --kube-context "kind-$cluster" get manifest blueprint-rollout | sed -n 's/^  namespace: *//p' | tr -d '"' | sort -u | tr '\n' ' ')"
bad="$(for x in $nss; do [ "$x" = "$ns" ] || [ "$x" = krateo-system ] || echo "$x"; done)"
if [ -n "$nss" ] && [ -z "$bad" ]; then pass=$((pass+1)); echo "ok   the release renders only in: $nss"; else fail=$((fail+1)); echo "FAIL the release renders in unexpected namespaces: '$bad' (all: '$nss')"; fi
# A user in no approver group gets nothing from the chart.
out="$(K --as stranger --as-group tenants auth can-i patch configmaps/blueprint-record-x -n "$ns" 2>/dev/null || true)"
if [ "$out" = no ]; then pass=$((pass+1)); echo "ok   a user outside the approver groups cannot patch a record"; else fail=$((fail+1)); echo "FAIL a non-approver can patch a record: '$out'"; fi
# Real requests as the approver. The settings read returns the groups.
got="$(asU -n krateo-system get configmap blueprint-rollout-settings -o jsonpath='{.data.approverGroups}' 2>&1 || true)"
if [ "$got" = '["admins"]' ]; then pass=$((pass+1)); echo "ok   approver reads the settings"; else fail=$((fail+1)); echo "FAIL approver read of the settings: $got"; fi
expect "deny:forbidden" "approver cannot patch the settings (RBAC)" -- asU -n krateo-system patch configmap blueprint-rollout-settings --type merge -p '{"data":{"approverGroups":"[\"admins\",\"tenants\"]"}}'
expect "deny:forbidden" "approver cannot patch the rollout ConfigMap (RBAC)" -- asU -n krateo-system patch configmap blueprint-rollout --type merge -p '{"data":{"web.stage":"all"}}'
expect "deny:forbidden" "approver cannot create a ConfigMap in the record namespace (RBAC)" -- asU -n "$ns" create configmap sneaky --from-literal=approverGroups='["tenants"]'
expect "deny:forbidden" "approver cannot delete a record (RBAC)" -- asU -n "$ns" delete configmap blueprint-record-m1
# The approver's merge-PATCH of a record reaches the record guard: allowed when it follows the rules, refused by the guard otherwise.
expect allow "approver merge-patches blueprint-record-m1 (validate step), allowed by the guard" -- asU -n "$ns" patch configmap blueprint-record-m1 --type merge -p "{\"data\":{\"validated.version\":\"1\",\"validated.digest\":\"sha256:$A\",\"validated.by\":\"$me\",\"validated.at\":\"2026-12-05T10:00:00Z\"}}"
expect "deny:registered.by, registered.at and chart.url cannot be changed" "the record guard refuses an approver's patch of registered.by" -- asU -n "$ns" patch configmap blueprint-record-m1 --type merge -p "{\"data\":{\"registered.by\":\"$me\"}}"
expect "deny:are written together and cannot be removed" "the record guard refuses a partial approval from an approver" -- asU -n "$ns" patch configmap blueprint-record-m1 --type merge -p "{\"data\":{\"approved.by\":\"$me\"}}"
expect "deny:the sandbox test has not passed" "the record guard refuses an approval without a passing sandbox test" -- asU -n "$ns" patch configmap blueprint-record-m1 --type merge -p "{\"data\":{\"approved.by\":\"$me\",\"approved.at\":\"2026-12-05T11:00:00Z\",\"approved.version\":\"1\",\"approved.digest\":\"sha256:$A\",\"approved.metering\":\"adapter\"}}"

# Teardown: deleting the namespace is the one delete that passes; the namespace controller must empty it.
K delete namespace "$ns" --wait=false >/dev/null
gone=no; for i in $(seq 60); do K get namespace "$ns" >/dev/null 2>&1 || { gone=yes; break; }; sleep 2; done
if [ "$gone" = yes ]; then pass=$((pass+1)); echo "ok   namespace teardown empties the index and finishes"; else fail=$((fail+1)); echo "FAIL namespace teardown wedged"; K get namespace "$ns" -o jsonpath='{.status.conditions}' || true; fi

echo; echo "kind live test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
