#!/usr/bin/env bash
# With parent-sso-membership-by-id "off" (the default) the chart renders exactly what the release before this change rendered, for an
# owner that has a membership, whether or not the namespace carries the account marks. Differential, on a DISPOSABLE kind cluster
# (lookup needs a cluster): the base ref's chart and this checkout's chart are both rendered with `helm template --dry-run=server --is-upgrade`
# against the same cluster state and the outputs must be byte-identical. Planted control: the same comparison with stage "add" must DIFFER,
# or the comparison proves nothing. The tenant-onboarding policy is compared too: its only removed line is the one namespace annotations line.
#   KUBECONFIG=<kind kubeconfig> BASE_REF=<git ref of the release before> hack/check-owner-membership-off-identical.sh
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"; [ -n "${BASE_DIR:-}" ] || : "${BASE_REF:?BASE_REF is the git ref of the chart before this change (or BASE_DIR, a tree of it)}"
case "$(kubectl config current-context)" in kind-*) ;; *) echo "refusing: not a kind cluster"; exit 2;; esac
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT; FAIL=0
stamp() { find "$1" -name Chart.yaml -exec sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' {} + ; find "$1" -name '*.bak' -delete; }
mkdir -p "$W/base"; if [ -n "${BASE_DIR:-}" ]; then cp -R "$BASE_DIR/." "$W/base/"; else git -C "$root" archive "$BASE_REF" | tar x -C "$W/base"; fi
mkdir -p "$W/new"; for d in chart child-platform-profile child-platform-profile-crd tenant-onboarding; do cp -R "$root/$d" "$W/new/$d"; done
stamp "$W/base"; stamp "$W/new"
helm template p "$W/new/child-platform-profile-crd" | kubectl apply -f - >/dev/null
for _ in $(seq 1 30); do kubectl get crd childplatformprofiles.selfservice.krateo.io >/dev/null 2>&1 && break; sleep 1; done
sleep 3; helm template p "$W/new/child-platform-profile" -s templates/profile.yaml | kubectl apply -f - >/dev/null
curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 20 https://raw.githubusercontent.com/krateo-platformops/identity-lifecycle/0.22.0/crds/identity.krateo.io_groupmemberships.yaml | kubectl apply -f - >/dev/null
kubectl wait --for=condition=Established crd/groupmemberships.identity.krateo.io --timeout=60s >/dev/null
kubectl create namespace krateo-system >/dev/null 2>&1 || true
sed "s|__POSTGRES_IMAGE__|$(cat "$(dirname "$0")/../chart/files/postgres-image.preview")|" <<'YAML' | kubectl apply -f - >/dev/null
apiVersion: v1
kind: ConfigMap
metadata: {name: selfservice-platform, namespace: krateo-system}
data:
  ingress-domain: cmp.example.test
  os-interface: internal
  underlay-mtu: "1460"
  postgres-image: "__POSTGRES_IMAGE__"
  cluster-issuer: issuer
  parent-sso-enabled: "true"
  parent-sso-step-up-flow-alias: krateo-portal-stepup
  parent-sso-issuer: https://keycloak.cmp.example.test/realms/krateo
  parent-sso-realm: krateo
  parent-sso-client-configuration: keycloak-admin
  parent-sso-group-configuration: keycloak-admin-groups
  parent-sso-hook-url: https://keycloak-admin.cmp.example.test
  parent-sso-hook-realm: krateo-hook
  parent-sso-hook-client-id: identity-lifecycle
  parent-sso-hook-secret: identity-lifecycle-idp
  parent-sso-hook-secret-key: clientSecret
---
apiVersion: v1
kind: Namespace
metadata: {name: tenant-acme}
---
apiVersion: identity.krateo.io/v1alpha1
kind: GroupMembership
metadata:
  name: child-acme.dev-member
  namespace: tenant-acme
  labels: {identity.krateo.io/user: acme}
spec:
  username: acme
  group: "child:acme.dev:member"
  identityProvider: {type: keycloak, realm: krateo-hook, baseURL: "https://keycloak-admin.cmp.example.test", clientID: identity-lifecycle, clientSecretRef: {name: identity-lifecycle-idp, namespace: krateo-system, key: clientSecret}}
YAML
render() { # render <chart dir> [extra helm args]
  local c="$1"; shift
  helm template dev "$c" -n tenant-acme --is-upgrade --dry-run=server --set instanceName=dev --set childAdmin.username=a -s templates/parent-sso.yaml "$@"
}
same() { # same <label> [extra helm args for the new chart]
  local l="$1"; shift
  render "$W/base/chart" > "$W/base.out" 2>"$W/base.err" || { echo "   FAIL $l: the base chart did not render: $(head -c 300 "$W/base.err")"; FAIL=$((FAIL+1)); return; }
  render "$W/new/chart" > "$W/new.out" 2>"$W/new.err" || { echo "   FAIL $l: this chart did not render: $(head -c 300 "$W/new.err")"; FAIL=$((FAIL+1)); return; }
  if [ ! -s "$W/base.out" ]; then echo "   FAIL $l: the base render is empty, nothing was compared"; FAIL=$((FAIL+1))
  elif cmp -s "$W/base.out" "$W/new.out"; then echo "   ok   $l: byte-identical ($(wc -c < "$W/base.out") bytes, $(grep -c '^kind: GroupMembership' "$W/new.out") GroupMembership)"
  else echo "   FAIL $l: the renders differ"; { diff "$W/base.out" "$W/new.out" || true; } | head -20; FAIL=$((FAIL+1)); fi; }
differs() { render "$W/base/chart" > "$W/base.out" 2>/dev/null || true; render "$W/new/chart" > "$W/new.out" 2>/dev/null || true
  if cmp -s "$W/base.out" "$W/new.out"; then echo "   FAIL planted control: $1 rendered the same, so the comparison proves nothing"; FAIL=$((FAIL+1)); else echo "   ok   planted control: $1 differs"; fi; }
echo "== stage off (the default), the owner has a membership, no marks on the namespace"; same "default"
kubectl annotate ns tenant-acme krateo.io/tenant-account-issuer=https://keycloak.cmp.example.test/realms/krateo krateo.io/tenant-account-id=0b0d7a52-3f1e-4c1c-9c55-6f7a8b9c0d1e >/dev/null
echo "== stage off, the marks are on the namespace"; same "marks on the namespace"
echo "== planted control: stage add must differ"
kubectl -n krateo-system patch configmap selfservice-platform --type merge -p '{"data":{"parent-sso-membership-by-id":"add"}}' >/dev/null
differs "stage add"
kubectl -n krateo-system patch configmap selfservice-platform --type merge -p '{"data":{"parent-sso-membership-by-id":null}}' >/dev/null
echo "== a NEW owner (no membership yet, the id is recorded; a new membership carries no label of ours): the base render and this one differ only in the lines named"
kubectl -n tenant-acme delete groupmembership child-acme.dev-member >/dev/null
changes() { # changes <label> <expected sorted diff lines, one per line>
  render "$W/base/chart" > "$W/base.out" 2>/dev/null; render "$W/new/chart" > "$W/new.out" 2>"$W/new.err" || { echo "   FAIL $1: this chart did not render: $(head -c 300 "$W/new.err")"; FAIL=$((FAIL+1)); return; }
  got="$({ diff "$W/base.out" "$W/new.out" || true; } | grep '^[<>]' | sed 's/^\([<>]\) */\1 /' | sort)"
  if [ "$got" = "$(printf '%s\n' "$2" | sort)" ]; then echo "   ok   $1"; else echo "   FAIL $1: the differences are not the expected ones:"; echo "$got"; FAIL=$((FAIL+1)); fi; }
ID=0b0d7a52-3f1e-4c1c-9c55-6f7a8b9c0d1e
kubectl annotate ns tenant-acme krateo.io/tenant-username=acme --overwrite >/dev/null
changes "recorded name equal to the owner's name: expectedUserId added, the label of ours left out" "> expectedUserId: \"$ID\"
< identity.krateo.io/user: \"acme\""
kubectl annotate ns tenant-acme krateo.io/tenant-username=owner-recorded --overwrite >/dev/null
changes "a recorded name that differs from the owner's name: expectedUserId added, username changed, the label of ours left out" "> expectedUserId: \"$ID\"
< username: \"acme\"
> username: \"owner-recorded\"
< identity.krateo.io/user: \"acme\""
echo "== the onboarding policy: the only removed line is the namespace annotations line"
helm template t "$W/base/tenant-onboarding" -s templates/policy.yaml > "$W/p-base.yaml"; helm template t "$W/new/tenant-onboarding" -s templates/policy.yaml > "$W/p-new.yaml"
removed="$({ diff "$W/p-base.yaml" "$W/p-new.yaml" || true; } | grep '^<' | sed 's/^< *//')"
want='"annotations": dyn({"krateo.io/tenant-username": variables.user})'
if [ "$removed" = "$want" ]; then echo "   ok   one line replaced, the rest only added"; else echo "   FAIL removed lines: $removed"; FAIL=$((FAIL+1)); fi
[ "$FAIL" = 0 ] && echo "ALL OK" || echo "FAILURES: $FAIL"; exit "$FAIL"
