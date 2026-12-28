#!/usr/bin/env bash
# The git-provider-token chart as a COMPOSITION, not as plain helm: a null in `permissions` does not survive the API server.
#
# The trap: the docs once said "for the parent-only token set permissions.administration: null". With plain helm that deletes the chart's
# default. As a Composition the values travel through a custom resource whose schema types administration as a plain string; the API
# server DROPS a null for a field that is not nullable, the stored spec no longer has the key, and the chart's default `write` came back
# (plus organization_custom_properties: admin on the same token: more than the parent-only token needs).
#
# What this does, on a throw-away kind cluster it creates and deletes: builds a CRD from the chart's values.schema.json (the shape
# core-provider compiles; stand-in for core-provider's generator, said plainly: only the property types and enums matter here), applies it,
# creates custom resources the way the composition controller receives them, reads the STORED spec back, renders the chart with that spec
# as its values, and asserts on the rendered GithubAccessToken (the token request):
#   1. the null IS dropped by the API server (the premise: if this stopped being true the test says so);
#   2. a parent-only token whose CR says administration: null plus the organization permission renders NO administration;
#   3. a parent-only token with no permissions left after the drop is REFUSED, naming permissions, not given the defaults;
#   4. a parent-only token with every permission named renders exactly those;
#   5. with the tenant store on the render is the old one: administration write, metadata read.
# Checks 2 and 3 FAIL on the chart before the fix (that is the proof of the defect); all five pass after it.
#
# Needs kind, kubectl, helm, jq, python3 with PyYAML. Env: KIND_NODE_IMAGE (optional). Prints no credentials: placeholder identifiers only.
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
cluster="gptn-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
trap 'kind delete cluster --name "$cluster" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
export KUBECONFIG="$kc"
FAILS=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; FAILS=$((FAILS+1)); }
check() { if [ "$2" = "$3" ]; then ok "$1 ($2)"; else bad "$1: got '$2', want '$3'"; fi; }
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }

kind create cluster --name "$cluster" --kubeconfig "$kc" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 120s >/dev/null

# --- the chart, with its version placeholder filled in ----------------------------------------------------------------
cp -R "$here/git-provider-token" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"; rm -f "$work/chart/Chart.yaml.bak"

# --- the CRD: spec typed by the chart's schema --------------------------------------------------------------------------
python3 -I - "$work/chart/values.schema.json" "$work/crd.yaml" <<'PY'
import json, sys, yaml
def conv(n):
    if not isinstance(n, dict):
        return n
    n = {k: v for k, v in n.items() if k not in ("$schema",)}
    if n.get("additionalProperties") is False:
        del n["additionalProperties"]
    elif n.get("additionalProperties") is True:
        del n["additionalProperties"]; n["x-kubernetes-preserve-unknown-fields"] = True
    if "properties" in n:
        n["properties"] = {k: conv(v) for k, v in n["properties"].items()}
    if isinstance(n.get("items"), dict):
        n["items"] = conv(n["items"])
    return n
spec = conv(json.load(open(sys.argv[1])))
crd = {"apiVersion": "apiextensions.k8s.io/v1", "kind": "CustomResourceDefinition",
       "metadata": {"name": "tokenprobes.probe.example.test"},
       "spec": {"group": "probe.example.test", "scope": "Namespaced",
                "names": {"kind": "TokenProbe", "plural": "tokenprobes", "singular": "tokenprobe"},
                "versions": [{"name": "v1", "served": True, "storage": True,
                              "schema": {"openAPIV3Schema": {"type": "object", "properties": {"spec": spec}}}}]}}
yaml.safe_dump(crd, open(sys.argv[2], "w"))
PY
K apply -f "$work/crd.yaml" >/dev/null && K wait --for=condition=Established crd/tokenprobes.probe.example.test --timeout=60s >/dev/null && ok "CRD built from the chart's schema is established" || { bad "CRD"; exit 1; }

base='"privateKeyStore":{"name":"gsm-placeholder","remoteKey":"placeholder-key"},"github":{"appID":"1000","installID":"2000"},"tokenSecretName":"git-token","tokenStoreName":"git-token-store"'
# tokenStoreName is in every probe so that the chart before the fix, which required it, reaches the permissions; the unit tests cover its absence.
# probe <name> <spec fragment>: creates the CR as JSON (null stays null on the wire), returns the stored spec as a values file.
probe() {
  printf '{"apiVersion":"probe.example.test/v1","kind":"TokenProbe","metadata":{"name":"%s","namespace":"default"},"spec":{%s,%s}}' "$1" "$base" "$2" | K create -f - >/dev/null \
    || { bad "creating CR $1"; return 1; }
  K get tokenprobes.probe.example.test "$1" -o json | jq '.spec' > "$work/$1.values.json"
}
perms() { # values file -> rendered token request permissions as compact JSON, or "REFUSED: <message>"
  local out
  if out="$(helm template gpt "$work/chart" -n gpt -f "$1" --show-only templates/token.yaml 2>&1)"; then
    printf '%s' "$out" | python3 -I -c 'import sys,yaml,json
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind")=="GithubAccessToken": print(json.dumps(d["spec"].get("permissions"),sort_keys=True,separators=(",",":")))'
  else
    echo "REFUSED: $(printf '%s' "$out" | grep -m1 'Error' | cut -c1-240)"
  fi
}

# 2. parent-only token, administration: null + the organization permission, as the old docs said
probe parent-only '"tenantStore":{"enabled":false},"permissions":{"administration":null,"organization_custom_properties":"admin"}' || true
check "1. the API server dropped the null: stored permissions" "$(jq -c '.permissions' "$work/parent-only.values.json")" '{"organization_custom_properties":"admin"}'
check "2. parent-only token: rendered token request carries NO administration" "$(perms "$work/parent-only.values.json" | jq -c 'has("administration")' 2>/dev/null || echo REFUSED)" false
echo "     rendered permissions: $(perms "$work/parent-only.values.json")"

# 3. administration: null alone: nothing left after the drop
probe nothing-left '"tenantStore":{"enabled":false},"permissions":{"administration":null}' || true
r="$(perms "$work/nothing-left.values.json")"
case "$r" in REFUSED:*permissions*) ok "3. nothing left after the drop is refused, naming permissions: ${r#REFUSED: }";; *) bad "3. nothing left after the drop must be refused naming permissions, got: $r";; esac

# 4. every permission named
probe named '"tenantStore":{"enabled":false},"permissions":{"metadata":"read","organization_custom_properties":"admin"}' || true
check "4. parent-only token with every permission named renders exactly those" "$(perms "$work/named.values.json")" '{"metadata":"read","organization_custom_properties":"admin"}'

# 5. the tenant store on: unchanged
probe served '"tenantStore":{"enabled":true}' || true
check "5. token served to tenants: administration write, metadata read as before" "$(perms "$work/served.values.json")" '{"administration":"write","metadata":"read"}'

echo; [ "$FAILS" = 0 ] && echo "all checks passed" || echo "$FAILS FAILED"
exit "$FAILS"
