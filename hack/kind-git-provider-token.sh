#!/usr/bin/env bash
# Live check, on a throw-away kind cluster this script creates and deletes (trap), of how the git-provider-token chart delivers a
# short-lived token to tenant namespaces with External Secrets Operator (ESO), WITHOUT ever calling GitHub.
#
# What is real: the chart's rendered objects (the key ExternalSecret's Secret, the generator ExternalSecret, the reader ServiceAccount, Role and
# RoleBinding, the tenant-only ClusterSecretStore), ESO 2.14.0 (the version the platform pins for the child) with its CRDs and controllers, and
# Kubernetes RBAC.
# What is a stand-in, said plainly: GitHub (the chart's GithubAccessToken generator is replaced by ESO's `Fake` generator under the same name,
# and the generator ExternalSecret's generatorRef kind is switched to match; every other field is the chart's); Google Secret Manager (a
# store of the same name with ESO's `fake` provider, so the chart's key ExternalSecret writes a real key Secret to prove
# unreachable); and selfservice-krateo's `<cluster>-git-provider` ExternalSecret (a copy of its shape, asserted field by field in helm
# unittest, with a 5s refresh so the loop is short; production is 50m on the parent and 5m for the tenant's copy).
#
# Also: the chart is installed first as it was at OLD_REF and then updated: the Secrets that exist get git.krateo.io/credential and
# keep their values, and a tenant namespace that asks for an additional
# token is refused. The App's key is read from ESO's `fake` provider, standing in for Secret Manager.
# Asserts: (1) a tenant-labelled namespace gets the token Secret, key `token` only; (2) the token is refreshed when the generator output changes;
# (3) a namespace without krateo.io/tenant=true is refused by the store; (4) the store's ServiceAccount can get the one token Secret and cannot
# read the key Secret, list Secrets, or read anything in another namespace.
#
# Needs kind, kubectl, helm, jq, python3 with PyYAML. Env: KIND_NODE_IMAGE (optional).
set -euo pipefail
eso_ver=2.14.0
here="$(cd "$(dirname "$0")/.." && pwd)"
# The commit whose chart is installed first. Checked before anything is created: without it there is nothing to update from.
OLD_REF="${OLD_REF:-b987e068e1bd16c45c6847772296a835c7b9e892}"
git -C "$here" cat-file -e "$OLD_REF^{commit}" 2>/dev/null || { echo "FAIL: OLD_REF $OLD_REF is not a commit of this checkout (a shallow clone, or a wrong id): the update from the earlier chart can't be tested"; exit 1; }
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

# --- 2. the chart, rendered with placeholder identifiers: as it was at OLD_REF (before it labels its Secrets) and as it is here -----
mkdir -p "$work/old"; git -C "$here" archive -o "$work/old.tar" "$OLD_REF" git-provider-token; tar -x -C "$work/old" -f "$work/old.tar"
render() { # chart directory, output file, extra helm arguments
  local dir="$1" out="$2"; shift 2
  sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$dir/Chart.yaml"; rm -f "$dir/Chart.yaml.bak"
  helm template gpt "$dir" -n gpt \
    --set privateKeyStore.name=gsm-placeholder --set privateKeyStore.remoteKey=placeholder-key \
    --set-string github.appID=1000 --set-string github.installID=2000 \
    --set tokenSecretName=git-token --set tokenStoreName=git-token-store --set tokenRefreshInterval=5s "$@" > "$out.chart"
  python3 -I - "$out.chart" "$out" <<'PY'
import sys, yaml
out = []
for d in yaml.safe_load_all(open(sys.argv[1])):
    if not d:
        continue
    k, n = d["kind"], d["metadata"]["name"]
    if k == "GithubAccessToken":  # GitHub is never called: the Fake generator, same name
        d = {"apiVersion": d["apiVersion"], "kind": "Fake", "metadata": d["metadata"], "spec": {"data": {"token": "token-v1"}}}
    if k == "ExternalSecret" and n in ("git-token", "git-wide"):
        for src in d["spec"]["dataFrom"]:
            src["sourceRef"]["generatorRef"]["kind"] = "Fake"
    out.append(d)
yaml.safe_dump_all(out, open(sys.argv[2], "w"))
PY
}
cp -R "$here/git-provider-token" "$work/chart"
render "$work/old/git-provider-token" "$work/applied-old.yaml"
render "$work/chart" "$work/applied.yaml" --set-json 'additionalTokens=[{"secretName":"git-wide","permissions":{"contents":"write","metadata":"read"}}]'
K create namespace gpt >/dev/null
K create namespace tenant-a >/dev/null; K label namespace tenant-a krateo.io/tenant=true >/dev/null
K create namespace other >/dev/null
K apply -f - >/dev/null <<Y
apiVersion: external-secrets.io/v1
kind: ClusterSecretStore
metadata: {name: gsm-placeholder}
spec:
  provider:
    fake:
      data: [{key: placeholder-key, value: placeholder-not-a-key}]
Y
# ESO's webhook can lag the rollout by a few seconds: retry the first apply.
apply_chart() { # rendered file
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do K apply -f "$1" >/dev/null 2>&1 && break; [ "$i" = 10 ] && K apply -f "$1"; sleep 6; done
}
apply_chart "$work/applied-old.yaml"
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

# --- 3b. the update from the chart at OLD_REF: Secrets that exist already get the label, their values stay -------------------
marked() { K -n gpt get secret "$1" -o json | jq -r '.metadata.labels["git.krateo.io/credential"] // empty'; }
value() { K -n gpt get secret "$1" -o json | jq -r ".data.$2"; }
for s in git-token-app-key git-token; do check "before the update the Secret $s has no label" "$(marked "$s")" ""; done
uid_before="$(K -n gpt get secret git-token-app-key -o jsonpath='{.metadata.uid}')"
key_before="$(value git-token-app-key privateKey)"; token_before="$(value git-token token)"
apply_chart "$work/applied.yaml"
wait_for "the additional token Secret is minted" 40 K -n gpt get secret git-wide
wait_for "the key Secret that existed gets the label" 40 bash -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n gpt get secret git-token-app-key -o jsonpath='{.metadata.labels.git\.krateo\.io/credential}')\" = true ]"
wait_for "the token Secret that existed gets the label" 40 bash -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n gpt get secret git-token -o jsonpath='{.metadata.labels.git\.krateo\.io/credential}')\" = true ]"
check "the additional token Secret has the label" "$(marked git-wide)" true
check "the key Secret is the same object" "$(K -n gpt get secret git-token-app-key -o jsonpath='{.metadata.uid}')" "$uid_before"
check "the key Secret keeps its one key, privateKey" "$(K -n gpt get secret git-token-app-key -o json | jq -c '.data | keys')" '["privateKey"]'
check "the key's value is unchanged" "$(value git-token-app-key privateKey)" "$key_before"
check "the token's value is unchanged" "$(value git-token token)" "$token_before"
check "the tenant still has the token" "$(secret_token tenant-a acme-git-provider)" token-v1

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

# --- 5b. a tenant namespace asks the store for the additional token and is refused ----------------------------------
K apply -f - >/dev/null <<Y
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: {name: ask-wide, namespace: tenant-a}
spec:
  refreshInterval: 5s
  secretStoreRef: {kind: ClusterSecretStore, name: git-token-store}
  target: {name: ask-wide, creationPolicy: Owner}
  data:
    - secretKey: token
      remoteRef: {key: git-wide, property: token}
Y
sleep 30
check "(3b) the additional token does not reach the tenant namespace" "$(secret_token tenant-a ask-wide)" ""
check "(3b) no Secret is made for it" "$(K -n tenant-a get secret ask-wide --ignore-not-found -o name)" ""
check "(3b) its ExternalSecret is not Ready" "$(K -n tenant-a get externalsecret ask-wide -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" False
denied="$({ K -n tenant-a get events --field-selector involvedObject.name=ask-wide -o jsonpath='{range .items[*]}{.message}{"\n"}{end}'
  K -n external-secrets logs deploy/external-secrets --since=3m | grep -F ask-wide; } 2>&1 | grep -ci forbidden || true)"
[ "$denied" -gt 0 ] && ok "(3b) ESO gives Forbidden as the reason" || fail "(3b) no Forbidden from ESO for ask-wide: the refusal may be for another reason"

# --- 6. what the store's ServiceAccount can do -------------------------------------------------------------------------
sa=system:serviceaccount:gpt:git-token-reader
can() { K auth can-i "$@" --as="$sa" 2>/dev/null || true; }
check "(4) the store SA can get the token Secret" "$(can get secret/git-token -n gpt)" yes
check "(4) the store SA cannot get the private key Secret" "$(can get secret/git-token-app-key -n gpt)" no
check "(4) the store SA cannot get the additional token Secret" "$(can get secret/git-wide -n gpt)" no
check "(4) the store SA cannot list Secrets in its namespace" "$(can list secrets -n gpt)" no
check "(4) the store SA cannot get a Secret in a tenant namespace" "$(can get secret/acme-git-provider -n tenant-a)" no
check "(4) the store SA cannot get Secrets cluster-wide" "$(can get secrets -A)" no
if K --as="$sa" -n gpt get secret git-token-app-key >/dev/null 2>"$work/denied.txt"; then fail "(4) the store SA read the private key Secret"; fi
grep -q Forbidden "$work/denied.txt" && ok "(4) reading the private key Secret as the store SA is Forbidden"
echo "all git-provider-token checks passed"
