#!/usr/bin/env bash
# Spike: a ServiceAccount bound only to a namespaced Role can (a) discover scope and (b) helm-install the pinned
# otel-collector-daemonset chart, fetched anonymously by digest, creating no cluster-scoped object.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=${WORK:-$(mktemp -d)}; export WORK
. "$HERE/lib.sh"

NS=sbx-run; SA=sandbox-runner; AS="system:serviceaccount:$NS:$SA"
REPO=krateo-platformops/charts/otel-collector-daemonset
DIGEST=sha256:4a9c7682d9e8e878565554c52f0f2180ef61e09afda5ebeb7dac2e2b0e756c8a
VERSION=0.1.47

step "1. A namespace, a ServiceAccount and a namespaced Role (no ClusterRole, no ClusterRoleBinding)"
kubectl create ns "$NS" >/dev/null
kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: $SA, namespace: $NS}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: runner, namespace: $NS}
rules:
  - {apiGroups: [""], resources: [pods, pods/log, services, endpoints, configmaps, secrets, serviceaccounts, events], verbs: ["*"]}
  - {apiGroups: [apps], resources: [deployments, replicasets, statefulsets, daemonsets], verbs: ["*"]}
  - {apiGroups: [batch], resources: [jobs, cronjobs], verbs: ["*"]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: runner, namespace: $NS}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: runner}
subjects: [{kind: ServiceAccount, name: $SA, namespace: $NS}]
YAML
echo "bindings that name the SA: $(kubectl get rolebinding,clusterrolebinding -A -o json | jq -r --arg sa "$SA" --arg ns "$NS" '[.items[] | select(.subjects[]? | .kind=="ServiceAccount" and .name==$sa and .namespace==$ns) | "\(.kind)/\(.metadata.name)"] | join(",")')"

step "2a. Discovery as that ServiceAccount distinguishes namespaced from cluster-scoped kinds"
kubectl api-resources --as="$AS" -o wide --verbs=list 2>"$WORK/disc.err" >"$WORK/disc.txt"; rc=$?
echo "exit=$rc lines=$(wc -l <"$WORK/disc.txt") stderr=$(trim 300 <"$WORK/disc.err")"
[ "$rc" -eq 0 ] && pass "api-resources works as the namespaced-only SA" || fail "discovery refused"
kubectl api-resources --as="$AS" --namespaced=true -o name >"$WORK/ns.txt" 2>/dev/null
kubectl api-resources --as="$AS" --namespaced=false -o name >"$WORK/cl.txt" 2>/dev/null
echo "namespaced kinds: $(wc -l <"$WORK/ns.txt"); cluster-scoped kinds: $(wc -l <"$WORK/cl.txt")"
for k in pods deployments.apps; do grep -qx "$k" "$WORK/ns.txt" && pass "$k classified namespaced" || fail "$k not classified namespaced"; done
for k in namespaces nodes clusterroles.rbac.authorization.k8s.io customresourcedefinitions.apiextensions.k8s.io priorityclasses.scheduling.k8s.io; do grep -qx "$k" "$WORK/cl.txt" && pass "$k classified cluster-scoped" || fail "$k not classified cluster-scoped"; done
echo "raw discovery as the SA: GET /api -> $(kubectl get --raw /api --as="$AS" 2>&1 | head -c 80)"
echo "raw discovery as the SA: GET /apis -> $(kubectl get --raw /apis --as="$AS" 2>&1 | head -c 80)"
for what in "get namespaces" "list clusterroles" "list customresourcedefinitions" "create deployments -n $NS" "create networkpolicies -n $NS"; do
  echo "can-i $what: $(kubectl auth can-i $what --as="$AS")"
done
[ "$(kubectl auth can-i get namespaces --as="$AS")" = no ] && pass "the SA has no cluster-scoped read grant (discovery alone classifies scope)" || fail "the SA can read namespaces"
n=$(kubectl api-resources --as="$AS" -o name 2>/dev/null | grep -c .); echo "(for reference, kinds visible: $n)"

step "2b. Fetch the chart anonymously by digest and verify the manifest sha"
TOKEN=$(curl -fsS "https://ghcr.io/token?service=ghcr.io&scope=repository:$REPO:pull" | jq -r .token); echo "::add-mask::$TOKEN"
[ -n "$TOKEN" ] && [ "$TOKEN" != null ] && pass "anonymous pull token obtained (not printed)" || { fail "no anonymous token"; exit 1; }
curl -fsS -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.oci.image.manifest.v1+json" "https://ghcr.io/v2/$REPO/manifests/$DIGEST" -o "$WORK/manifest.json" || { fail "manifest fetch"; exit 1; }
got="sha256:$(sha256sum "$WORK/manifest.json" | cut -d' ' -f1)"
[ "$got" = "$DIGEST" ] && pass "manifest sha256 equals the pinned digest ($got)" || { fail "manifest sha mismatch: got $got"; exit 1; }
echo "annotated version: $(jq -r '.annotations["org.opencontainers.image.version"]' "$WORK/manifest.json")"
[ "$(jq -r '.annotations["org.opencontainers.image.version"]' "$WORK/manifest.json")" = "$VERSION" ] && pass "the digest is chart version $VERSION" || fail "version annotation differs"
LAYER=$(jq -r '.layers[] | select(.mediaType | endswith("tar+gzip")) | .digest' "$WORK/manifest.json")
curl -fsSL -H "Authorization: Bearer $TOKEN" "https://ghcr.io/v2/$REPO/blobs/$LAYER" -o "$WORK/chart.tgz" || { fail "layer fetch"; exit 1; }
[ "sha256:$(sha256sum "$WORK/chart.tgz" | cut -d' ' -f1)" = "$LAYER" ] && pass "chart layer sha256 equals the manifest's layer digest" || { fail "layer sha mismatch"; exit 1; }

cat >"$WORK/values.yaml" <<'YAML'
opentelemetry-collector:
  mode: deployment
  priorityClassName: ""
  fullnameOverride: sandbox-collector
  presets:
    logsCollection: {enabled: false}
    hostMetrics: {enabled: false}
    kubeletMetrics: {enabled: false}
    kubernetesAttributes: {enabled: false}
  clusterRole: {create: false}
  extraEnvs: []
  config:
    krateoGateway:
      endpoint: krateo-otel-gateway.krateo-system.svc:4317
      runId: r1
      forwardOnly: true
YAML
# The same values without extraEnvs: does the chart need it?
grep -v 'extraEnvs' "$WORK/values.yaml" >"$WORK/values-no-extraenvs.yaml"

step "2c. Render checks (no cluster)"
helm template sandbox-collector "$WORK/chart.tgz" -n "$NS" -f "$WORK/values.yaml" >"$WORK/rendered.yaml" 2>"$WORK/render.err" && pass "chart renders with the requested values" || { fail "render: $(trim 600 <"$WORK/render.err")"; }
echo "rendered kinds: $(grep -E '^kind:' "$WORK/rendered.yaml" | sort | uniq -c | tr -s ' ' | tr '\n' ';')"
grep -E '^kind: (ClusterRole|ClusterRoleBinding|PriorityClass|Namespace|CustomResourceDefinition)' "$WORK/rendered.yaml" && fail "a cluster-scoped kind is rendered" || pass "no cluster-scoped kind is rendered"
out=$(helm template sandbox-collector "$WORK/chart.tgz" -n "$NS" -f "$WORK/values-no-extraenvs.yaml" 2>&1 >/dev/null); echo "without extraEnvs: $(trim 400 <<<"$out")"
out=$(helm template sandbox-collector "$WORK/chart.tgz" -n "$NS" -f "$WORK/values.yaml" --set opentelemetry-collector.presets.kubernetesAttributes.enabled=true --set opentelemetry-collector.clusterRole.create=true 2>&1 | grep -E '^kind: ClusterRole|Error' | head -3); echo "with kubernetesAttributes+clusterRole on (0.1.47): $out"

step "2d. helm install AS the namespaced SA (--kube-as-user)"
helm install sandbox-collector "$WORK/chart.tgz" -n "$NS" -f "$WORK/values.yaml" --kube-as-user "$AS" --wait --timeout 4m >"$WORK/install.log" 2>&1 \
  && pass "helm install succeeded as $AS" || { fail "helm install failed: $(tail -5 "$WORK/install.log")"; kubectl -n "$NS" get pods; kubectl -n "$NS" describe pods | tail -30; }
tail -3 "$WORK/install.log" | cut -c1-200
kubectl -n "$NS" get deploy,svc,sa,cm -o wide 2>&1 | head -20
[ "$(kubectl -n "$NS" get deploy sandbox-collector -o jsonpath='{.status.conditions[?(@.type=="Available")].status}')" = True ] && pass "Deployment sandbox-collector is Available (gateway absent: $(kubectl -n krateo-system get svc krateo-otel-gateway 2>&1 | head -c 60))" || { fail "Deployment not Available"; kubectl -n "$NS" logs deploy/sandbox-collector --tail=20; }
echo "collector log tail:"; kubectl -n "$NS" logs deploy/sandbox-collector --tail=6 2>&1 | cut -c1-260
echo "pod labels: $(kubectl -n "$NS" get pod -l app.kubernetes.io/instance=sandbox-collector -o json | jq -c '.items[0].metadata.labels')"

step "2e. Zero cluster-scoped objects carry the release's labels"
# Control first: the sweep must be able to find a cluster-scoped object by label.
sweep() {   # sweep <selector>: every cluster-scoped listable kind
  local k; while read -r k; do kubectl get "$k" -l "$1" -o name 2>/dev/null; done <"$WORK/cl-list.txt"
}
kubectl api-resources --namespaced=false --verbs=list -o name >"$WORK/cl-list.txt"
c=$(sweep 'kubernetes.io/bootstrapping=rbac-defaults' | wc -l); [ "$c" -gt 0 ] && pass "sweep control: finds $c cluster-scoped objects by a known label" || fail "sweep control found nothing; the sweep is blind"
echo "kinds swept: $(wc -l <"$WORK/cl-list.txt")"
for sel in 'app.kubernetes.io/instance=sandbox-collector' 'app.kubernetes.io/managed-by=Helm,app.kubernetes.io/instance=sandbox-collector' 'app.kubernetes.io/name=opentelemetry-collector'; do
  found=$(sweep "$sel"); [ -z "$found" ] && pass "no cluster-scoped object with labels [$sel]" || fail "cluster-scoped object(s) with [$sel]: $found"
done
echo "helm release manifest kinds: $(helm -n "$NS" get manifest sandbox-collector | grep -E '^kind:' | sort | uniq -c | tr -s ' ' | tr '\n' ';')"
echo "helm-annotated cluster objects (meta.helm.sh/release-name=sandbox-collector): $(for k in $(cat "$WORK/cl-list.txt"); do kubectl get "$k" -o json 2>/dev/null | jq -r --arg k "$k" '.items[]? | select(.metadata.annotations["meta.helm.sh/release-name"]=="sandbox-collector") | "\($k)/\(.metadata.name)"'; done | head -3)"

step "2f. Control: the identity override is real (a release that needs a ClusterRole is refused for the SA)"
out=$(helm install sandbox-collector-ctl "$WORK/chart.tgz" -n "$NS" -f "$WORK/values.yaml" --set opentelemetry-collector.presets.kubernetesAttributes.enabled=true --set opentelemetry-collector.clusterRole.create=true --set opentelemetry-collector.fullnameOverride=ctl-collector --kube-as-user "$AS" 2>&1); rc=$?
echo "$(trim 500 <<<"$out")"
[ "$rc" -ne 0 ] && grep -qi 'forbidden' <<<"$out" && pass "helm as the SA is Forbidden from creating the ClusterRole (so the success above was under the namespaced identity)" || fail "control install was not refused as forbidden (rc=$rc)"
echo "leftover cluster objects of the refused control: $(kubectl get clusterrole,clusterrolebinding -o name | grep -c sandbox-collector-ctl)"

summary
