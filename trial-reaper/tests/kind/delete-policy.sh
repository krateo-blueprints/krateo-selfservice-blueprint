#!/usr/bin/env bash
# Live test of the reaper's delete policy (templates/delete-policy.yaml) on a throw-away kind cluster. Run by
# .github/workflows/trial-reaper-delete-policy.yaml. The cluster lives and dies inside this script (create, test, delete by exact name, trap);
# it writes only its own kubeconfig. It never reads a Secret's content: every Secret it makes is empty, and only the API's answer to a delete is read.
# The deletes are made AS the reaper's ServiceAccount (impersonation by the cluster admin of the throw-away cluster), so RBAC and admission are both real.
# Needs kind, kubectl, helm, docker. Env: KIND_NODE_IMAGE (default pinned by digest).
set -euo pipefail
here="$(cd "$(dirname "$0")/../.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
cluster="deletepol-e2e-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
NS=krateo-system
cleanup() { rc=$?; kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; exit "$rc"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
AS=(--as="system:serviceaccount:$NS:trial-reaper")
fail() { echo "FAIL: $*"; exit 1; }
pass() { echo "PASS: $*"; }
# mk NAME [LABEL=VAL] [GROUPS]: an empty Secret with the identity metadata authn writes
mk() { K -n "$NS" create secret generic "$1" >/dev/null
       [ -z "${2:-}" ] || K -n "$NS" label secret "$1" "$2" >/dev/null
       [ -z "${3:-}" ] || K -n "$NS" annotate secret "$1" "authn.krateo.io/groups=$3" >/dev/null; }
exists() { K -n "$NS" get secret "$1" >/dev/null 2>&1; }
HUMAN=authn.krateo.io/principal=human
allowed() { # allowed NAME: the reaper deletes it
  K -n "$NS" delete secret "$1" "${AS[@]}" >"$work/out" 2>&1 || { cat "$work/out"; fail "the reaper could not delete $1, which the policy allows"; }
  ! exists "$1" || fail "$1 is still there after an allowed delete"; }
refused() { # refused NAME: the reaper's delete is refused by the policy, the Secret stays
  if K -n "$NS" delete secret "$1" "${AS[@]}" >"$work/out" 2>&1; then fail "the reaper deleted $1, which the policy must refuse"; fi
  grep -q "ValidatingAdmissionPolicy 'trial-reaper-delete'" "$work/out" || { cat "$work/out"; fail "the delete of $1 was refused, but not by the policy"; }
  exists "$1" || fail "$1 is gone after a refused delete"; }

cp -R "$here" "$work/reaper"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/reaper/Chart.yaml"
docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
K create namespace "$NS" >/dev/null
K apply -f - >/dev/null <<'YAML'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: selfservicekrateoes.composition.krateo.io}
spec:
  group: composition.krateo.io
  names: {kind: SelfserviceKrateo, plural: selfservicekrateoes, singular: selfservicekrateo}
  scope: Namespaced
  versions: [{name: v1, served: true, storage: true, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}]
YAML
H install trial-reaper "$work/reaper" -n "$NS" -f "$work/reaper/ci/render-values.yaml" --set reloginPolicy.enabled=false --set creditSync.enabled=false >/dev/null
# the policy is evaluated once its type check has run: wait until a delete of a name it refuses is refused by it
i=0; while :; do
  mk canary 2>/dev/null || true
  out="$(K -n "$NS" delete secret canary "${AS[@]}" 2>&1 || true)"
  case "$out" in *"ValidatingAdmissionPolicy 'trial-reaper-delete'"*) break ;; esac
  K -n "$NS" delete secret canary --ignore-not-found >/dev/null
  i=$((i+1)); [ "$i" -lt 60 ] || fail "the policy did not become active in 2 minutes: $out"; sleep 2
done
K -n "$NS" delete secret canary --ignore-not-found >/dev/null
pass "the policy is bound: a delete of an unrelated Secret by the reaper is refused with the policy's message"

echo "== the reaper may delete a tenant's key and a person's session"
mk acme-llm-client-key; mk acme-llm-client-key-b
mk alice-clientconfig "$HUMAN" "dev"; mk alice-clientconfig-stepup "$HUMAN" $'dev\nops'
for n in acme-llm-client-key acme-llm-client-key-b alice-clientconfig alice-clientconfig-stepup; do allowed "$n"; done
pass "a tenant's two client keys and a person's session and step-up Secrets are deleted"

echo "== the reaper may not delete an administrator's, a machine's, an unmarked or any other Secret"
mk root-clientconfig "$HUMAN" "admins"
mk root-clientconfig-stepup "$HUMAN" $'dev\nadmins'
mk slash-clientconfig "$HUMAN" "/admins"                   # the full group path, as on a cluster whose identity source sends "/admins"
mk slash2-clientconfig "$HUMAN" $'dev\n/admins'
mk slash2-clientconfig-stepup "$HUMAN" $'/admins\ndev'
mk robot-clientconfig authn.krateo.io/principal=service "dev"
mk bare-clientconfig "" "dev"
mk unlabelled-clientconfig
mk other-secret; mk acme-llm-client-key-c; mk platform-credentials
for n in root-clientconfig root-clientconfig-stepup slash-clientconfig slash2-clientconfig slash2-clientconfig-stepup robot-clientconfig bare-clientconfig unlabelled-clientconfig other-secret acme-llm-client-key-c platform-credentials; do refused "$n"; done
pass "an administrator's session (alone or among other groups, as \"admins\" and as \"/admins\"), a machine's, an unlabelled one and three other names are all refused, and all are still there"

echo "== control: the policy binds the reaper only"
K -n "$NS" delete secret root-clientconfig other-secret >/dev/null || fail "the cluster admin was refused"
pass "the cluster admin deletes the same kinds of Secret"

echo "== planted: without the binding the same delete goes through"
K delete validatingadmissionpolicybinding trial-reaper-delete >/dev/null
i=0; until K -n "$NS" delete secret platform-credentials "${AS[@]}" >/dev/null 2>&1; do i=$((i+1)); [ "$i" -lt 30 ] || fail "with the binding removed the reaper's delete was still refused: the refusals above are not the policy's doing alone"; sleep 2; done
pass "with the binding removed the reaper's delete of platform-credentials succeeds: the refusals come from the bound policy"
echo "all passed"
