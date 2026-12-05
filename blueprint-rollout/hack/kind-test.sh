#!/usr/bin/env bash
# Live test of the image index guard (templates/image-index-policy.yaml) on a throw-away kind cluster with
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

ns=krateo-blueprint-records
writer="system:serviceaccount:krateo-system:cmp-usage-collector-index-writer"
K create namespace krateo-system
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
  --set createRecordNamespace=false --set 'imageIndex.writers={'"$writer"'}'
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
expect "deny:has no approval yet" "an index cannot follow a record that is only submitted" -- create_idx blueprint-images-m1 '{"metering":"adapter"}'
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

# Teardown: deleting the namespace is the one delete that passes; the namespace controller must empty it.
K delete namespace "$ns" --wait=false >/dev/null
gone=no; for i in $(seq 60); do K get namespace "$ns" >/dev/null 2>&1 || { gone=yes; break; }; sleep 2; done
if [ "$gone" = yes ]; then pass=$((pass+1)); echo "ok   namespace teardown empties the index and finishes"; else fail=$((fail+1)); echo "FAIL namespace teardown wedged"; K get namespace "$ns" -o jsonpath='{.status.conditions}' || true; fi

echo; echo "kind live test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
