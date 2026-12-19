#!/usr/bin/env bash
# Prove the hostPath floor against a real kube-apiserver (>= 1.30, where ValidatingAdmissionPolicy
# is GA). helm-unittest cannot run CEL, so this is the policy-level test.
#
# It installs nothing: the policy and binding must already be applied (for example
#   helm template tenant-admission ./tenant-admission | kubectl apply -f -   after stamping the version).
# It creates two throwaway namespaces, one carrying the tenant label and one not, and checks:
#   - a pod with a hostPath volume is refused in the tenant namespace, with the message;
#   - the same pod is admitted (server-side dry run) in the unlabelled namespace (control);
#   - a pod with an emptyDir volume is admitted in the tenant namespace;
#   - a Deployment whose template has a hostPath is created, but gets no pod and shows a
#     FailedCreate event carrying the message;
#   - a pod that already holds a hostPath (made before its namespace was labelled) cannot be updated.
# Everything it creates is deleted on exit.
#
# Usage: tenant-admission/hack/hostpath-proof.sh --kubeconfig <file> [--context <ctx>]
set -euo pipefail
KUBECONFIG_PATH=""; CTX=""
while [ $# -gt 0 ]; do
  case "$1" in
    --kubeconfig) KUBECONFIG_PATH="${2:-}"; shift 2 ;;
    --context) CTX="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$KUBECONFIG_PATH" ] || { echo "--kubeconfig is required" >&2; exit 2; }
export KUBECONFIG="$KUBECONFIG_PATH"
[ "$(kubectl config get-contexts -o name | wc -l | tr -d ' ')" = "1" ] || { echo "the kubeconfig must hold exactly one context" >&2; exit 1; }
K=(kubectl --request-timeout=60s); [ -z "$CTX" ] || K+=(--context "$CTX")
T=hp-proof-tenant; U=hp-proof-plain; P=hp-proof-late
MSG="hostPath volumes are not allowed in tenant namespaces"
fail=0
ok(){ echo "PASS $*"; }
bad(){ echo "FAIL $*"; fail=1; }
cleanup(){ "${K[@]}" delete ns "$T" "$U" "$P" --ignore-not-found --wait=true >/dev/null 2>&1 || true; }
trap cleanup EXIT

"${K[@]}" create ns "$T" >/dev/null; "${K[@]}" label ns "$T" krateo.io/tenant=true >/dev/null
"${K[@]}" create ns "$U" >/dev/null

pod(){ # name volume-json
cat <<Y
apiVersion: v1
kind: Pod
metadata: {name: $1}
spec:
  containers: [{name: c, image: registry.k8s.io/pause:3.10.2@sha256:f548e0e8e3dc1896ca956272154dde3314e8cc4fde0a57577ee9fa1c63f5baf4, volumeMounts: [{name: v, mountPath: /v}]}]
  volumes: [$2]
Y
}
HP='{name: v, hostPath: {path: /var/log}}'
ED='{name: v, emptyDir: {}}'

out=$(pod bad "$HP" | "${K[@]}" -n "$T" apply --dry-run=server -f - 2>&1 || true)
if grep -qF "$MSG" <<<"$out"; then ok "hostPath pod refused in the tenant namespace: $(grep -oF "$MSG (volume v)" <<<"$out" | head -1)"; else bad "hostPath pod in tenant ns: $out"; fi

out=$(pod bad "$HP" | "${K[@]}" -n "$U" apply --dry-run=server -f - 2>&1 || true)
if grep -q "created" <<<"$out" && ! grep -qF "$MSG" <<<"$out"; then ok "same pod admitted in the unlabelled namespace (control)"; else bad "control: $out"; fi

out=$(pod good "$ED" | "${K[@]}" -n "$T" apply --dry-run=server -f - 2>&1 || true)
if grep -q "created" <<<"$out"; then ok "normal pod admitted in the tenant namespace"; else bad "normal pod: $out"; fi

"${K[@]}" -n "$T" apply -f - >/dev/null <<Y
apiVersion: apps/v1
kind: Deployment
metadata: {name: hp-deploy}
spec:
  replicas: 1
  selector: {matchLabels: {app: hp}}
  template:
    metadata: {labels: {app: hp}}
    spec:
      containers: [{name: c, image: registry.k8s.io/pause:3.10.2@sha256:f548e0e8e3dc1896ca956272154dde3314e8cc4fde0a57577ee9fa1c63f5baf4, volumeMounts: [{name: v, mountPath: /v}]}]
      volumes: [$HP]
Y
seen=""
for _ in $(seq 1 30); do
  seen=$("${K[@]}" -n "$T" get events --field-selector reason=FailedCreate -o jsonpath='{range .items[*]}{.message}{"\n"}{end}' 2>/dev/null | grep -F "$MSG" | head -1 || true)
  [ -z "$seen" ] || break; sleep 2
done
n=$("${K[@]}" -n "$T" get pods --no-headers 2>/dev/null | wc -l | tr -d ' ')
if [ -n "$seen" ] && [ "$n" = "0" ]; then ok "Deployment accepted, its pods refused (0 pods), FailedCreate: ${seen:0:160}"; else bad "deployment: pods=$n event='$seen'"; fi

# UPDATE: a hostPath pod that exists before the namespace is labelled, then a label change on it.
"${K[@]}" create ns "$P" >/dev/null
pod late "$HP" | "${K[@]}" -n "$P" apply -f - >/dev/null
"${K[@]}" label ns "$P" krateo.io/tenant=true >/dev/null
sleep 3
out=$("${K[@]}" -n "$P" label pod late touched=1 2>&1 || true)
if grep -qF "$MSG" <<<"$out"; then ok "UPDATE of a pod that holds a hostPath is refused"; else bad "update: $out"; fi

[ "$fail" = "0" ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
