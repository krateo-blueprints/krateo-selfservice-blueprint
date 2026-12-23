#!/usr/bin/env bash
# Live check, on a throw-away kind cluster this script creates and deletes (trap), of how the git-provider-token chart delivers a
# short-lived token to tenant namespaces with External Secrets Operator (ESO), WITHOUT ever calling GitHub.
#
# What is real: the chart's rendered objects (the key ExternalSecret's Secret, the generator ExternalSecret, the reader ServiceAccount, Role and
# RoleBinding, the tenant-only ClusterSecretStore), ESO 2.14.0 (the version the platform pins for the child) with its CRDs and controllers, and
# Kubernetes RBAC.
# What is a stand-in, said plainly: GitHub (the chart's GithubAccessToken generator is replaced by ESO's `Fake` generator under the same name,
# and the generator ExternalSecret's generatorRef kind is switched to match; every other field is the chart's); Google Secret Manager (the
# chart's key ExternalSecret is dropped and a placeholder Secret of the same name stands in, so there is a real key Secret to prove
# unreachable); and selfservice-krateo's `<cluster>-git-provider` ExternalSecret (a copy of its shape, asserted field by field in helm
# unittest, with a 5s refresh so the loop is short; production is 50m on the parent and 5m for the tenant's copy).
#
# Asserts: (1) a tenant-labelled namespace gets the token Secret, key `token` only; (2) the token is refreshed when the generator output changes;
# (3) a namespace without krateo.io/tenant=true is refused by the store; (4) the store's ServiceAccount can get the one token Secret and cannot
# read the key Secret, list Secrets, or read anything in another namespace.
#
# Needs kind, kubectl, helm, jq, python3 with PyYAML. Env: KIND_NODE_IMAGE (optional).
set -euo pipefail
eso_ver=2.14.0
here="$(cd "$(dirname "$0")/.." && pwd)"
cluster="gpt-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
trap 'kind delete cluster --name "$cluster" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
export KUBECONFIG="$kc"
fail() { echo "FAIL: $*"; echo "--- diagnostics"; K get externalsecrets -A 2>&1 | cut -c1-200 || true; K get clustersecretstore -o wide 2>&1 | cut -c1-200 || true; K -n external-secrets logs deploy/external-secrets --tail=20 2>&1 | cut -c1-300 || true; exit 1; }
ok() { echo "ok   $*"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1: got '$2', want '$3'"; fi; }
wait_for() { # description, tries, command...
  local d="$1" n="$2"; shift 2
  for _ in $(seq 1 "$n"); do "$@" >/dev/null 2>&1 && { ok "$d"; return 0; }; sleep 3; done
  fail "$d (timed out)"
}

kind create cluster --name "$cluster" --kubeconfig "$kc" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 120s >/dev/null
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
secret_token() { K -n "$1" get secret "$2" -o json 2>/dev/null | jq -r '.data.token // empty | @base64d'; }

# --- 1. ESO, as the platform pins it ----------------------------------------------------------------------------
helm upgrade --install external-secrets oci://ghcr.io/external-secrets/charts/external-secrets --version "$eso_ver" \
  -n external-secrets --create-namespace --wait --timeout 8m >/dev/null
ok "ESO $eso_ver is up"

# --- 2. the chart, rendered with placeholder identifiers --------------------------------------------------------------
cp -R "$here/git-provider-token" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"; rm -f "$work/chart/Chart.yaml.bak"
helm template gpt "$work/chart" -n gpt \
  --set privateKeyStore.name=gsm-placeholder --set privateKeyStore.remoteKey=placeholder-key \
  --set-string github.appID=1000 --set-string github.installID=2000 \
  --set tokenSecretName=git-token --set tokenStoreName=git-token-store --set tokenRefreshInterval=5s > "$work/chart.yaml"
python3 -I - "$work" <<'PY'
import sys, yaml
w = sys.argv[1]
out = []
for d in yaml.safe_load_all(open(f"{w}/chart.yaml")):
    if not d:
        continue
    k, n = d["kind"], d["metadata"]["name"]
    if k == "ExternalSecret" and n == "git-token-app-key":
        continue  # Secret Manager is not here: a placeholder Secret of the same name stands in (below)
    if k == "GithubAccessToken":  # GitHub is never called: the Fake generator, same name
        d = {"apiVersion": d["apiVersion"], "kind": "Fake", "metadata": d["metadata"], "spec": {"data": {"token": "token-v1"}}}
    if k == "ExternalSecret" and n == "git-token":
        for src in d["spec"]["dataFrom"]:
            src["sourceRef"]["generatorRef"]["kind"] = "Fake"
    out.append(d)
yaml.safe_dump_all(out, open(f"{w}/applied.yaml", "w"))
PY
K create namespace gpt >/dev/null
K create namespace tenant-a >/dev/null; K label namespace tenant-a krateo.io/tenant=true >/dev/null
K create namespace other >/dev/null
K -n gpt create secret generic git-token-app-key --from-literal=privateKey=placeholder-not-a-key >/dev/null
# ESO's webhook can lag the rollout by a few seconds: retry the first apply.
for i in 1 2 3 4 5 6 7 8 9 10; do K apply -f "$work/applied.yaml" >/dev/null 2>&1 && break; [ "$i" = 10 ] && K apply -f "$work/applied.yaml"; sleep 6; done
wait_for "the chart's generator ExternalSecret minted the token Secret" 40 bash -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n gpt get secret git-token -o jsonpath='{.data.token}' | base64 -d)\" = token-v1 ]"
wait_for "the tenant-only ClusterSecretStore is Ready" 40 bash -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster get clustersecretstore git-token-store -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]"

# --- 3. the tenant side: selfservice-krateo's host ExternalSecret (shape copied; 5s refresh in place of 5m) ---------------
tenant_es() { # namespace
  K apply -f - >/dev/null <<Y
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: {name: acme-git-provider, namespace: $1}
spec:
  refreshInterval: 5s
  secretStoreRef: {kind: ClusterSecretStore, name: git-token-store}
  target: {name: acme-git-provider, creationPolicy: Owner}
  data:
    - secretKey: token
      remoteRef: {key: git-token, property: token}
Y
}
tenant_es tenant-a
wait_for "(1) the tenant-labelled namespace gets the token Secret" 40 bash -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n tenant-a get secret acme-git-provider -o jsonpath='{.data.token}' | base64 -d)\" = token-v1 ]"
check "the tenant Secret carries the key token and nothing else" "$(K -n tenant-a get secret acme-git-provider -o json | jq -c '.data | keys')" '["token"]'
check "the private key Secret is not in the tenant namespace" "$(K -n tenant-a get secrets -o json | jq -r '[.items[].metadata.name] | map(select(test("app-key"))) | length')" 0

# --- 4. refresh: the generator output changes, the minted Secret and the tenant copy follow -----------------------------------
K -n gpt patch fake git-token-generator --type merge -p '{"spec":{"data":{"token":"token-v2"}}}' >/dev/null
wait_for "(2) the minted token is re-minted" 40 bash -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n gpt get secret git-token -o jsonpath='{.data.token}' | base64 -d)\" = token-v2 ]"
wait_for "(2) and the tenant copy follows" 40 bash -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n tenant-a get secret acme-git-provider -o jsonpath='{.data.token}' | base64 -d)\" = token-v2 ]"

# --- 5. a namespace that is not a tenant is refused ----------------------------------------------------------------
tenant_es other
sleep 30
check "(3) the non-tenant namespace gets no Secret" "$(secret_token other acme-git-provider)" ""
check "(3) its ExternalSecret is not Ready" "$(K -n other get externalsecret acme-git-provider -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" False
echo "     refusal: $(K -n other get externalsecret acme-git-provider -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}' | cut -c1-200)"
# a label added later is what admits it: the label is the gate, not the namespace name
K label namespace other krateo.io/tenant=true >/dev/null
wait_for "(3) and the same namespace is served once it is labelled a tenant" 40 bash -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n other get secret acme-git-provider -o jsonpath='{.data.token}' | base64 -d)\" = token-v2 ]"

# --- 6. what the store's ServiceAccount can do -------------------------------------------------------------------------
sa=system:serviceaccount:gpt:git-token-reader
can() { K auth can-i "$@" --as="$sa" 2>/dev/null || true; }
check "(4) the store SA can get the token Secret" "$(can get secret/git-token -n gpt)" yes
check "(4) the store SA cannot get the private key Secret" "$(can get secret/git-token-app-key -n gpt)" no
check "(4) the store SA cannot list Secrets in its namespace" "$(can list secrets -n gpt)" no
check "(4) the store SA cannot get a Secret in a tenant namespace" "$(can get secret/acme-git-provider -n tenant-a)" no
check "(4) the store SA cannot get Secrets cluster-wide" "$(can get secrets -A)" no
if K --as="$sa" -n gpt get secret git-token-app-key >/dev/null 2>"$work/denied.txt"; then fail "(4) the store SA read the private key Secret"; fi
grep -q Forbidden "$work/denied.txt" && ok "(4) reading the private key Secret as the store SA is Forbidden"
echo "all git-provider-token checks passed"
