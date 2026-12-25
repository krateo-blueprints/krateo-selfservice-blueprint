#!/usr/bin/env bash
# Live test of the record guard (templates/record-policy.yaml) and of the approver RBAC (templates/approver-rbac.yaml,
# impersonating a user in an approver group), on a throw-away kind cluster with
# the real Kyverno the chart targets (Kyverno 3.9.2 = v1.19.2, as docs/blueprint-rollout.md requires).
#
# The cluster's whole life is inside this one script: create, install, test, delete by its exact name (trap, so
# also on failure). Run it inside one heavy-job slot:   ~/krateo/heavy.sh blueprint-rollout/hack/kind-test.sh
# It never touches another cluster, writes only its own kubeconfig (every kubectl/helm call names it), refuses to
# start with less than 10 GiB free in the container runtime, and never reads a Secret.
# Needs kind, kubectl, helm and docker on PATH. Env: KIND_NODE_IMAGE (default mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5, pinned by digest).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
kyverno_chart=3.9.2
cluster="rollout-e2e-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
# set -e must never end this script without saying where: the failing command and its line (a command in a condition or after || does not trigger it).
set -E
trap 'rc=$?; echo "FAIL (unexpected exit $rc) at line $LINENO: $BASH_COMMAND" >&2' ERR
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
# Kyverno serves, not only installed: the admission controller, its Service endpoint and the policy webhook (hack/wait-kyverno-ready.sh)
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/hack/wait-kyverno-ready.sh" kubectl --kubeconfig "$kc" --context "kind-$cluster" || exit 1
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
K create namespace krateo-system
# The rollout ConfigMap the record guard reads at approval time (rule 18) is created, empty, by the chart itself
# (templates/config.yaml): no test result in it.
# Setup as cluster-admin, BEFORE the guards exist: the blueprint record for "web" (approved digest A) and a
# record that has no approval yet ("raw"). The registrant's RBAC is not the chart's job (docs), so grant it here.
K create namespace "$ns"
K label namespace "$ns" app.kubernetes.io/part-of=krateo-blueprint-rollout
A="$(printf 'a%.0s' $(seq 64))"
K -n "$ns" create configmap blueprint-record-web --from-literal=approved.digest="sha256:$A" --from-literal=chart.digest="sha256:$A" --from-literal=chart.metering=adapter --from-literal=approved.metering=adapter
K -n "$ns" create configmap blueprint-record-raw --from-literal=chart.url=x
K -n "$ns" create role registrant --verb=get,create,update,patch,delete --resource=configmaps
K -n "$ns" create rolebinding registrant --role=registrant --user=reg-user
helm --kubeconfig "$kc" --kube-context "kind-$cluster" install blueprint-rollout "$work/chart" \
  --set createRecordNamespace=false
if ! K wait --for=jsonpath='{.status.conditionStatus.ready}'=true validatingpolicy/krateo-blueprint-record --timeout=120s; then
  K get validatingpolicy krateo-blueprint-record -o jsonpath='{.status}{"\n"}'; K -n kyverno logs deploy/kyverno-admission-controller --tail=40 || true; exit 1
fi
# Admission webhooks for a new policy are configured asynchronously: wait until a refusal is served.
for i in $(seq 60); do
  out="$(K -n "$ns" --as reg-user create configmap blueprint-record-probe --from-literal=chart.url=x 2>&1 || true)"
  case "$out" in *"registered.by must be the username"*) break;; esac; sleep 2
done
case "$out" in *"registered.by must be the username"*) ;; *) echo "FAIL: guard never became active: $out"; exit 1;; esac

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
# chart.metering through the record guard.
rec() { local j="$1"; shift; printf '{"apiVersion":"v1","kind":"ConfigMap","metadata":{"name":"blueprint-record-m1","namespace":"%s"},"data":%s}' "$ns" "$j" | K -n "$ns" --as reg-user "$@"; }
mk() { rec "{\"chart.url\":\"oci://x/web\",\"chart.version\":\"1\",\"chart.digest\":\"sha256:$A\",\"registered.by\":\"reg-user\",\"registered.at\":\"t0\",\"chart.by\":\"reg-user\",\"chart.at\":\"t0\",\"chart.metering\":\"$1\"}" create -f -; }
expect "deny:chart.metering must be adapter or host" "registrant cannot register an invalid chart.metering" -- mk both
expect allow "registrant registers chart.metering host" -- mk host
expect "deny:chart.at must be set to the time" "chart.metering cannot change without a new submission" -- K -n "$ns" --as reg-user patch configmap blueprint-record-m1 --type merge -p '{"data":{"chart.metering":"adapter"}}'
expect allow "chart.metering changes as a new submission (new chart.at)" -- K -n "$ns" --as reg-user patch configmap blueprint-record-m1 --type merge -p '{"data":{"chart.metering":"adapter","chart.at":"t1"}}'
# A new submission moves chart.metering of the approved record "web".
expect allow "registrant submits web with chart.metering host (pending)" -- K -n "$ns" --as reg-user patch configmap blueprint-record-web --type merge -p '{"data":{"chart.metering":"host","chart.by":"reg-user","chart.at":"t1"}}'

# Approver RBAC (templates/approver-rbac.yaml): a user in an approver group, as the portal's Approve step runs. The record guard
# still evaluates every write, and the approver can reach nothing that could widen the approver list.
appr=admins; me=approver-u
asU() { K --as "$me" --as-group "$appr" --as-group krateo:loa:2 "$@"; }
# expect_can <yes|no> <description> -- <kubectl auth can-i args>; decided by the API server's SelfSubjectAccessReview.
expect_can() {
  local want="$1" what="$2"; shift 3
  local out; out="$(asU auth can-i "$@" 2>/dev/null || true)"; out="${out%%$'\n'*}"
  if [ "$out" = "$want" ]; then pass=$((pass+1)); echo "ok   can-i $what -> $want"; else fail=$((fail+1)); echo "FAIL can-i $what: wanted $want, got '$out'"; fi
}
settings_json="$(K -n krateo-system get configmap blueprint-rollout-settings -o jsonpath='{.data.approverGroups}')"
if [ "$settings_json" = '["admins"]' ]; then pass=$((pass+1)); echo "ok   settings render in krateo-system"; else fail=$((fail+1)); echo "FAIL settings in krateo-system: '$settings_json'"; fi
if K -n "$ns" get configmap blueprint-rollout-settings >/dev/null 2>&1; then fail=$((fail+1)); echo "FAIL settings also exist in the record namespace"; else pass=$((pass+1)); echo "ok   no settings ConfigMap in the record namespace"; fi
other="$(K -n "$ns" get configmap -o name | grep -v -e '/blueprint-record-' -e '/kube-root-ca.crt$' || true)"
if [ -z "$other" ]; then pass=$((pass+1)); echo "ok   the record namespace holds only records"; else fail=$((fail+1)); echo "FAIL the record namespace holds: $other"; fi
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
got="$(asU -n krateo-system get configmap blueprint-rollout-settings -o jsonpath='{.data.decide\.reject}' 2>&1 || true)"
if [ "$got" = true ]; then pass=$((pass+1)); echo "ok   approver reads decide.reject"; else fail=$((fail+1)); echo "FAIL approver read of decide.reject: $got"; fi
expect "deny:forbidden" "approver cannot change decide.reject (RBAC)" -- asU -n krateo-system patch configmap blueprint-rollout-settings --type merge -p '{"data":{"decide.reject":"false"}}'
expect "deny:forbidden" "approver cannot patch the settings (RBAC)" -- asU -n krateo-system patch configmap blueprint-rollout-settings --type merge -p '{"data":{"approverGroups":"[\"admins\",\"tenants\"]"}}'
expect "deny:forbidden" "approver cannot patch the rollout ConfigMap (RBAC)" -- asU -n krateo-system patch configmap blueprint-rollout --type merge -p '{"data":{"web.stage":"all"}}'
expect "deny:forbidden" "approver cannot create a ConfigMap in the record namespace (RBAC)" -- asU -n "$ns" create configmap sneaky --from-literal=approverGroups='["tenants"]'
expect "deny:forbidden" "approver cannot delete a record (RBAC)" -- asU -n "$ns" delete configmap blueprint-record-m1
# The approver's merge-PATCH of a record reaches the record guard: allowed when it follows the rules, refused by the guard otherwise.
expect allow "approver merge-patches blueprint-record-m1 (validate step), allowed by the guard" -- asU -n "$ns" patch configmap blueprint-record-m1 --type merge -p "{\"data\":{\"validated.version\":\"1\",\"validated.digest\":\"sha256:$A\",\"validated.by\":\"$me\",\"validated.at\":\"2026-12-05T10:00:00Z\"}}"
expect "deny:registered.by, registered.at and chart.url cannot be changed" "the record guard refuses an approver's patch of registered.by" -- asU -n "$ns" patch configmap blueprint-record-m1 --type merge -p "{\"data\":{\"registered.by\":\"$me\"}}"
expect "deny:are written together and cannot be removed" "the record guard refuses a partial approval from an approver" -- asU -n "$ns" patch configmap blueprint-record-m1 --type merge -p "{\"data\":{\"approved.by\":\"$me\"}}"
expect "deny:the sandbox test has not passed" "the record guard refuses an approval without a passing sandbox test" -- asU -n "$ns" patch configmap blueprint-record-m1 --type merge -p "{\"data\":{\"approved.by\":\"$me\",\"approved.at\":\"2026-12-05T11:00:00Z\",\"approved.version\":\"1\",\"approved.digest\":\"sha256:$A\",\"approved.metering\":\"adapter\"}}"

# Rule 41: a decision by an approver without the level group is refused by the ValidatingAdmissionPolicy of templates/record-step-up-policy.yaml, which
# names reason Forbidden: an HTTP 403 carrying the marker the portal turns into the request for the code (a Kyverno webhook denial would be a 400 and the
# portal asks only on a 403). Everything else about the write is valid or refused later by the record guard.
APP="{\"data\":{\"approved.by\":\"$me\",\"approved.at\":\"2026-12-05T11:00:00Z\",\"approved.version\":\"1\",\"approved.digest\":\"sha256:$A\",\"approved.metering\":\"adapter\"}}"
REJ="{\"data\":{\"rejected.by\":\"$me\",\"rejected.at\":\"2026-12-05T11:00:00Z\",\"rejected.version\":\"1\",\"rejected.digest\":\"sha256:$A\",\"rejected.reason\":\"the chart is not ready yet\"}}"
MARK="krateo:step-up-required acr=gold capability=blueprint.record.decide;"
asNoLevel() { K -n "$ns" --as "$me" --as-group "$appr" "$@"; }
status_of() { # <patch json>: "<code> <marker yes|no>" of a patch made without the level group
  local o c m=no; o="$(asNoLevel -v=8 patch configmap blueprint-record-m1 --type merge -p "$1" 2>&1 || true)"
  c="$(grep -aoE '"code":[0-9]+' <<<"$o" | tail -1 | tr -d '"code:' || true)"
  [[ "$o" == *"$MARK"* ]] && m=yes
  echo "${c:-none} $m"
}
chk() { # <description> <want> <got>
  if [ "$3" = "$2" ]; then pass=$((pass+1)); echo "ok   $1 -> $3"; else fail=$((fail+1)); echo "FAIL $1: wanted '$2', got '$3'"; fi
}
chk "an approval without the level group is a 403 with the marker" "403 yes" "$(status_of "$APP")"
chk "a rejection without the level group is a 403 with the marker" "403 yes" "$(status_of "$REJ")"
expect allow "an ordinary write of the record without the level group goes through" -- asNoLevel patch configmap blueprint-record-m1 --type merge -p '{"data":{"note":"x"}}'
out="$(K -n "$ns" --as "$me" --as-group "$appr" --as-group krateo:principal:delegated --as-group krateo:loa:2 patch configmap blueprint-record-m1 --type merge -p "$APP" 2>&1 || true)"
if [[ "$out" != *"$MARK"* && "$out" == *"only rollout approvers can approve a blueprint version"* ]]; then pass=$((pass+1)); echo "ok   a delegated credential is not asked for the level: rule 14 refuses it"; else fail=$((fail+1)); echo "FAIL a delegated credential: $(head -c 300 <<<"$out")"; fi
# Rule 62: m1's submission is undecided and was made by reg-user; an approver who is not its submitter cannot change its package data, its submitter can.
USAGE='[{"name":"cpu","unit":"core","kind":"gauge"}]'
expect "deny:waiting for a decision and was submitted by someone else" "an approver cannot change another person's undecided submission (reject it first)" -- asU -n "$ns" patch configmap blueprint-record-m1 --type merge -p "{\"data\":{\"chart.usage\":\"$(printf '%s' "$USAGE" | sed 's/"/\\"/g')\",\"chart.by\":\"$me\",\"chart.at\":\"2026-12-24T09:00:00Z\"}}"
expect allow "its submitter changes it" -- K -n "$ns" --as reg-user patch configmap blueprint-record-m1 --type merge -p "{\"data\":{\"chart.usage\":\"$(printf '%s' "$USAGE" | sed 's/"/\\"/g')\",\"chart.at\":\"2026-12-24T09:30:00Z\"}}"
# Installing or removing (rules 52 to 61): the same VAP, its own capability and text; the record guard's install rules decide the rest.
INS='{"data":{"install.state":"present","install.by":"'"$me"'","install.at":"2026-12-23T20:00:00Z","install.presentBy":"'"$me"'","install.presentAt":"2026-12-23T20:00:00Z"}}'
IMARK="krateo:step-up-required acr=gold capability=blueprint.install.decide; Installing or removing a blueprint"
istatus() { local o c m=no; o="$(asNoLevel -v=8 patch configmap blueprint-record-m1 --type merge -p "$INS" 2>&1 || true)"
  c="$(grep -aoE '"code":[0-9]+' <<<"$o" | tail -1 | tr -d '"code:' || true)"; [[ "$o" == *"$IMARK"* ]] && m=yes; echo "${c:-none} $m"; }
chk "an install write without the level group is a 403 with the install marker" "403 yes" "$(istatus)"
out="$(K -n "$ns" --as "$me" --as-group "$appr" --as-group krateo:principal:delegated --as-group krateo:loa:2 patch configmap blueprint-record-m1 --type merge -p "$INS" 2>&1 || true)"
if [[ "$out" != *"capability=blueprint.install.decide"* && "$out" == *"not through a delegated credential, can change install"* ]]; then pass=$((pass+1)); echo "ok   a delegated credential is refused install.* by rule 54, and is not asked for the level"; else fail=$((fail+1)); echo "FAIL delegated install: $out"; fi
out="$(K -n "$ns" --as system:serviceaccount:krateo-definition-writer:definition-writer --as-group "$appr" --as-group krateo:loa:2 patch configmap blueprint-record-m1 --type merge -p "$INS" 2>&1 || true)"
if [[ "$out" == *"this account never writes install.*"* ]]; then pass=$((pass+1)); echo "ok   the definition writer is refused install.* by name, even with the approver and level groups"; else fail=$((fail+1)); echo "FAIL definition writer install: $out"; fi
expect "deny:only an approved version can be made present" "with the level, install on a record that has no approval is refused by the guard" -- asU -n "$ns" patch configmap blueprint-record-m1 --type merge -p "$INS"
K patch validatingadmissionpolicy krateo-blueprint-record-decision-level --type json -p '[{"op":"remove","path":"/spec/validations/1/reason"}]' >/dev/null
sleep 3
got="$(istatus)"
if [ "$got" != "403 yes" ]; then pass=$((pass+1)); echo "ok   control: without the reason the install refusal is no longer a 403 ($got)"; else fail=$((fail+1)); echo "FAIL control: the install reason was removed and the refusal is still a 403"; fi
K patch validatingadmissionpolicy krateo-blueprint-record-decision-level --type json -p '[{"op":"add","path":"/spec/validations/1/reason","value":"Forbidden"}]' >/dev/null
sleep 3
chk "the install refusal is a 403 with the marker again after the reason is restored" "403 yes" "$(istatus)"
# The install path on an approved record (web): who may do what. Two approvers, both with the level group: $me and approver-v.
v=approver-v
asV() { K -n "$ns" --as "$v" --as-group "$appr" --as-group krateo:loa:2 "$@"; }
iw() { local who=$1 by=$2 t=$3; shift 3; "$who" -n "$ns" patch configmap blueprint-record-web --type merge -p "{\"data\":{$* ,\"install.by\":\"$by\",\"install.at\":\"2026-12-24T01:0$t:00Z\"}}"; }
OTHER="need an approver other than the one who made it present"
expect allow "approver 1 makes web present" -- iw asU "$me" 1 '"install.state":"present","install.presentBy":"'"$me"'","install.presentAt":"2026-12-24T01:01:00Z"'
expect allow "approver 2 sets Automatic on a present blueprint" -- iw asV "$v" 2 '"install.upgradePolicy":"Automatic"'
expect allow "approver 2 removes the blueprint (another person than presentBy)" -- iw asV "$v" 3 '"install.state":"removed"'
expect "deny:$OTHER" "approver 2 alone cannot make it present again with Automatic kept (the path that slipped)" -- iw asV "$v" 4 '"install.state":"present","install.presentBy":"'"$v"'","install.presentAt":"2026-12-24T01:04:00Z"'
expect allow "approver 2 makes it present again once Automatic is cleared" -- iw asV "$v" 5 '"install.state":"present","install.presentBy":"'"$v"'","install.presentAt":"2026-12-24T01:05:00Z","install.upgradePolicy":null'
expect "deny:$OTHER" "no install.targets means every customer: going from none to a list by the same person is refused" -- iw asV "$v" 6 '"install.targets":"[\"east\"]"'
expect allow "the other approver may narrow it to a list" -- iw asU "$me" 7 '"install.targets":"[\"east\"]"'
expect allow "from a list back to none (every customer) needs no second person" -- iw asU "$me" 8 '"install.targets":null'
# The exact answer a browser gets (HTTP code and body) for the four kinds of refusal, through kubectl proxy with impersonation. Printed, not asserted.
rawpatch() { # <label> <record> <patch json> <kubectl impersonation args...>
  # The proxy is started as kubectl itself (not through K, whose subshell would be the pid we kill and would leave kubectl running), on a
  # port the kernel picks (--port=0, read from its first line): a fixed or random port can already belong to an earlier proxy, and then
  # the answer printed here would be that proxy's, for another identity, and a `kill` of a proxy that never started ended the script.
  local label=$1 rec=$2 body=$3 pid out code port="" i; shift 3
  kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@" proxy --port=0 >"$work/proxy.out" 2>&1 & pid=$!
  for i in $(seq 30); do
    port="$(sed -n 's/^Starting to serve on 127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$work/proxy.out" | head -1)"; [ -n "$port" ] && break; sleep 1
  done
  if [ -z "$port" ]; then
    fail=$((fail+1)); echo "FAIL raw answer $label: kubectl proxy did not start within 30 s: $(head -c 300 "$work/proxy.out")"
    kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; return 0
  fi
  out="$(curl -s -o "$work/raw.body" -w '%{http_code}' -X PATCH -H 'Content-Type: application/merge-patch+json' --data "$body" "http://127.0.0.1:$port/api/v1/namespaces/$ns/configmaps/$rec" || true)"
  echo "RAW $label: HTTP $out"; echo "RAW $label: $(tr -d '\n' <"$work/raw.body" | head -c 900)"
  kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
}
rawpatch "rule 54 (delegated credential, install.*)" blueprint-record-m1 "$INS" --as "$me" --as-group "$appr" --as-group krateo:principal:delegated --as-group krateo:loa:2
rawpatch "rule 61 (install on a record without an approval)" blueprint-record-m1 "$INS" --as "$me" --as-group "$appr" --as-group krateo:loa:2
rawpatch "rule 60 (same person sets Automatic)" blueprint-record-web '{"data":{"install.upgradePolicy":"Automatic","install.by":"'"$v"'","install.at":"2026-12-24T01:09:00Z"}}' --as "$v" --as-group "$appr" --as-group krateo:loa:2
rawpatch "step-up policy (install without the level group)" blueprint-record-m1 "$INS" --as "$me" --as-group "$appr"
# Who writes a RECORD: the managers in metadata.managedFields of two records (names, operation and the data keys each owns). Printed, not asserted.
for rec in blueprint-record-m1 blueprint-record-web; do
  K -n "$ns" get configmap "$rec" -o json --show-managed-fields | jq -r --arg r "$rec" '.metadata.managedFields[] | "MANAGED \($r): \(.manager) \(.operation) \(.subresource // "-") keys=\((.fieldsV1["f:data"] // {}) | keys | map(ltrimstr("f:")) | join(","))"' || true
done
# Controls: the checks above must see a policy that is broken or absent.
K patch validatingadmissionpolicy krateo-blueprint-record-decision-level --type json -p '[{"op":"remove","path":"/spec/validations/0/reason"}]' >/dev/null
sleep 3
got="$(status_of "$APP")"
if [ "$got" != "403 yes" ]; then pass=$((pass+1)); echo "ok   control: without the reason the approval refusal is no longer a 403 ($got)"; else fail=$((fail+1)); echo "FAIL control: the reason was removed and the refusal is still a 403"; fi
K delete validatingadmissionpolicybinding krateo-blueprint-record-decision-level >/dev/null
sleep 3
got="$(status_of "$APP")"
if [[ "$got" == *" no" ]]; then pass=$((pass+1)); echo "ok   control: without the policy the marker is gone ($got)"; else fail=$((fail+1)); echo "FAIL control: the policy was removed and the marker is still there ($got)"; fi

# Teardown: deleting the namespace is the one delete that passes; the namespace controller must empty it.
K delete namespace "$ns" --wait=false >/dev/null
gone=no; for i in $(seq 60); do K get namespace "$ns" >/dev/null 2>&1 || { gone=yes; break; }; sleep 2; done
if [ "$gone" = yes ]; then pass=$((pass+1)); echo "ok   namespace teardown empties the namespace and finishes"; else fail=$((fail+1)); echo "FAIL namespace teardown wedged"; K get namespace "$ns" -o jsonpath='{.status.conditions}' || true; fi

echo; echo "kind live test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
