#!/usr/bin/env bash
# The token Role of the three charts that make a store with an account of its own besides git-provider-token: the log shipper (chart/),
# git-connection and restore-check. On a throw-away kind cluster this script creates and deletes, with External Secrets where the platform
# installer puts it (release external-secrets in krateo-system) at ESO_CHART_VERSION (default 2.15.0), chart value rbac.serviceAccountTokenCreate
# FALSE. Each chart is rendered with `helm template --dry-run=server`, so its lookups read this cluster, and only the objects of its store are
# applied. What the stores read, and the right to read it where another chart gives it, is made by hand here.
#   1  per chart: the store is Ready and a CHANGED value arrives through it
#   2  per chart, its token RoleBinding deleted: the store is not Ready, for want of that account's token (the control for 1)
#   3  per chart, the RoleBinding applied again: Ready again
# What is not real: no shipper, no customer organization and no restore runs. The customer connection is one that is already recorded.
# Made-up values only; nothing but sha256 prefixes and conditions is printed. PLANT=role leaves out the log shipper's RoleBinding in step 1: the
# script must then end red. Needs kind, kubectl, helm 3, jq, openssl. Env: KIND_NODE_IMAGE, ESO_CHART_VERSION, PLANT (all optional).
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
ESO_VERSION=${ESO_CHART_VERSION:-2.15.0}
NAME="stac-$$"; W="$(mktemp -d)"; export KUBECONFIG="$W/kubeconfig"; P=krateo-system
N=0; FAILS=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
cleanup() { rc=$?; kind delete cluster --name "$NAME" >/dev/null 2>&1; rm -rf "${W:?}"; echo; echo "$N checks, $FAILS failed"; [ "$FAILS" = 0 ] || rc=1; echo "END rc=$rc"; exit "$rc"; }
trap cleanup EXIT
must() { local l="$1"; shift; if "$@" > "$W/must.out" 2>&1; then pass "$l"; else fail "$l: $(tail -4 "$W/must.out" | cut -c1-500)"; exit 1; fi; }
waitFor() { local t=$1; shift; local end=$((SECONDS+t)); while [ $SECONDS -lt $end ]; do "$@" && return 0; sleep 2; done; return 1; }
sum() { sha256sum | cut -c1-16; }

kind create cluster --name "$NAME" --kubeconfig "$KUBECONFIG" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 180s > "$W/kind.log" 2>&1 \
  || { tail -15 "$W/kind.log"; fail "kind"; exit 1; }
must "External Secrets $ESO_VERSION, general setting off" helm upgrade --install external-secrets oci://ghcr.io/external-secrets/charts/external-secrets --version "$ESO_VERSION" \
  -n "$P" --create-namespace --set rbac.serviceAccountTokenCreate=false --wait --timeout 8m

# ---- the platform the renders read
for c in chart git-connection restore-check; do cp -R "$here/$c" "$W/$c"; sed 's/CHART_VERSION/0.0.0-ci/' "$here/$c/Chart.yaml" > "$W/$c/Chart.yaml"; done
# External Secrets' own CRDs are the real ones of this cluster: of the stand-ins only the others are applied
for f in "$here"/chart/ci/crds/*.yaml; do b=$(basename "$f" .yaml)
  kubectl create --dry-run=client -o json -f "$f" 2>"$W/crds.err" | jq -s '{apiVersion:"v1",kind:"List",items:[.[]|if .kind=="List" then .items[] else . end|select(.spec.group|test("external-secrets")|not)]}' > "$W/crds-$b.json"
  must "stand-in CRDs of $b" kubectl apply --server-side -f "$W/crds-$b.json"; done
crd() { # crd <Kind> <plural>: a stand-in of github.krateo.io the lookups and the render need
  jq -n --arg k "$1" --arg p "$2" '{apiVersion:"apiextensions.k8s.io/v1",kind:"CustomResourceDefinition",metadata:{name:($p+".github.krateo.io")},spec:{group:"github.krateo.io",scope:"Namespaced",
    names:{kind:$k,plural:$p,singular:($k|ascii_downcase)},versions:[{name:"v2022-11-28",served:true,storage:true,schema:{openAPIV3Schema:{type:"object","x-kubernetes-preserve-unknown-fields":true}}}]}}' | kubectl apply -f -; }
must "stand-in CustomProperty" crd CustomProperty customproperties
must "stand-in OrgInfo" crd OrgInfo orginfos
served() { kubectl get childplatformprofiles,customproperties.github.krateo.io,orginfos.github.krateo.io -A >/dev/null 2>&1; }
waitFor 60 served || { fail "the stand-in kinds are not served"; exit 1; }
must "the platform's objects" kubectl apply --server-side --force-conflicts -f "$here/chart/ci/profile-objects.yaml"
must "the log shipper is on" kubectl -n "$P" patch configmap selfservice-platform --type merge -p '{"data":{"tenant-log-shipper":"true"}}'
for n in krateo-tenant-logs tenant-acme platform-secrets; do must "namespace $n" kubectl create namespace "$n"; done

# ---- the three renders
render() { local o=$1; shift; helm template "$@" > "$W/$o.yaml"; }
must "render: the log shipper" render shipper dev "$W/chart" -n tenant-acme --dry-run=server --set instanceName=dev --set childAdmin.username=a -s templates/log-shipper.yaml
recorded() { local uid; uid=$(kubectl get namespace tenant-acme -o jsonpath='{.metadata.uid}') && [ -n "$uid" ] || return 1
  kubectl -n "$P" create configmap git-connection-platform --from-literal=appID=77 --from-literal=keySecretName=conn-app-key || return 1
  kubectl -n "$P" create configmap "git-connection-record-tenant-acme-${uid:0:8}" --from-literal=appID=77 --from-literal=organization=acme-org --from-literal=organizationID=500 \
    --from-literal=installationID=900 --from-literal=challenge=krateo-connect-abcdefgh12 --from-literal=namespaceUID="$uid" || return 1
  # a recorded connection keeps the store it has: this one stands for it, and is replaced by the rendered one below
  printf 'apiVersion: external-secrets.io/v1\nkind: ClusterSecretStore\nmetadata: {name: git-connection-tenant-acme}\nspec: {provider: {fake: {data: [{key: a, value: b}]}}}\n' | kubectl apply -f -; }
must "the customer's connection is recorded" recorded
must "render: git-connection" render connection c1 "$W/git-connection" -n "$P" --dry-run=server --set customerNamespace=tenant-acme --set github.organization=acme-org \
  --set-string github.installationID=900 --set github.challenge=krateo-connect-abcdefgh12 -s templates/connection.yaml
must "the stand-in store is gone" kubectl delete clustersecretstore git-connection-tenant-acme
must "render: restore-check" render restore rc "$W/restore-check" -n restore-check-system -f "$W/restore-check/ci/render-values.yaml" --set scratchStore.enabled=true \
  --set scratchStore.remoteNamespace=platform-secrets -s templates/namespace.yaml -s templates/secretstore.yaml
# only what belongs to the stores: accounts, rights and the stores themselves, and restore-check's own namespace first
for f in shipper connection restore; do
  python3 -I -c 'import json,sys,yaml
keep = ("Namespace", "ServiceAccount", "Role", "RoleBinding", "SecretStore", "ClusterSecretStore")
ds = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d["kind"] in keep]
json.dump({"apiVersion": "v1", "kind": "List", "items": sorted(ds, key=lambda d: d["kind"] != "Namespace")}, sys.stdout)' "$W/$f.yaml" > "$W/$f.json"
  if [ "$(jq '[.items[]|select(.kind=="Role" and .rules[0].resources==["serviceaccounts/token"])]|length' "$W/$f.json")" = 1 ]; then pass "$f: one token Role in the render"
  else fail "$f: not one token Role in the render"; fi; done

# ---- one line per chart: key, store kind, store, account, its namespace, source namespace, source Secret, where the copy goes
R=$(jq -r '.items[]|select(.kind=="SecretStore")|.metadata.name' "$W/shipper.json")
H=$(jq -r '.items[]|select(.kind=="Role" and .rules[0].resources==["secrets"])|.rules[0].resourceNames[0]' "$W/shipper.json")
[ -n "$R" ] && [ -n "$H" ] || { fail "the log shipper's store and source were not found in its render"; exit 1; }
cat > "$W/rows" <<T
shipper SecretStore $R $R krateo-tenant-logs tenant-acme $H krateo-tenant-logs
connection ClusterSecretStore git-connection-tenant-acme git-connection-tenant-acme $P $P git-connection-tenant-acme-token tenant-acme
restore SecretStore reader-store reader-store restore-check-scratch platform-secrets example-reader restore-check-scratch
T
declare -A WANT
newvalue() { # newvalue <key> <namespace> <secret>: the source gets a new made-up value
  local v; v=$(openssl rand -hex 16); WANT[$1]=$(printf '%s' "$v" | sum); printf '%s' "$v" > "$W/v"
  jq -n --rawfile t "$W/v" --arg n "$3" --arg s "$2" '{apiVersion:"v1",kind:"Secret",metadata:{name:$n,namespace:$s},stringData:{token:$t}}' | kubectl apply -f - >/dev/null; }
cond() { kubectl -n "$2" get "$1" "$3" -o json 2>/dev/null | jq -r '[.status.conditions[]?|select(.type=="Ready")|.status]|first // "none"'; }
is() { [ "$(cond "$1" "$2" "$3")" = "$4" ]; }
arrived() { [ "$(kubectl -n "$2" get secret "copy-$1" -o json 2>/dev/null | jq -r '.data.token // ""' | base64 -d | sum)" = "${WANT[$1]}" ]; }
noctl() { [ -z "$(kubectl -n "$P" get pods -l app.kubernetes.io/name=external-secrets,app.kubernetes.io/instance=external-secrets -o name)" ]; }
recheck() { # every store is judged again from nothing, by a controller that starts now
  local kind store ns
  kubectl -n "$P" scale deployment external-secrets --replicas=0 >/dev/null; waitFor 90 noctl || { fail "the controller did not stop"; exit 1; }
  while read -r _ kind store _ ns _ _ _ <&3; do kubectl -n "$ns" patch "$kind" "$store" --subresource=status --type=merge -p '{"status":{"conditions":null}}' >/dev/null
    is "$kind" "$ns" "$store" none || { fail "the conditions of $store were not cleared"; exit 1; }; done 3< "$W/rows"
  kubectl -n "$P" scale deployment external-secrets --replicas=1 >/dev/null
  kubectl -n "$P" rollout status deployment external-secrets --timeout=180s >/dev/null 2>&1 || { fail "the controller did not start"; exit 1; }; }
good() { local key kind store ns sns secret to
  while read -r key kind store _ ns sns secret to <&3; do
    if waitFor 120 is "$kind" "$ns" "$store" True; then pass "$1: $key: the store is Ready"; else fail "$1: $key: the store is not Ready ($(cond "$kind" "$ns" "$store"))"; fi
    newvalue "$key" "$sns" "$secret"
    if waitFor 120 arrived "$key" "$to"; then pass "$1: $key: the changed value arrives"; else fail "$1: $key: the changed value does not arrive"; fi; done 3< "$W/rows"; }

for f in shipper connection restore; do must "apply: $f" waitFor 60 kubectl apply -f "$W/$f.json"; done
# the right to read the restore store's source is krateo-secret-stores' (secretReaders)
must "the restore store's reader Role" kubectl -n platform-secrets create role example-reader --verb=get --resource=secrets --resource-name=example-reader
must "the restore store's reader RoleBinding" kubectl -n platform-secrets create rolebinding example-reader --role=example-reader --serviceaccount=restore-check-scratch:reader-store
while read -r key kind store _ _ sns secret to <&3; do newvalue "$key" "$sns" "$secret"
  printf 'apiVersion: external-secrets.io/v1\nkind: ExternalSecret\nmetadata: {name: copy-%s, namespace: %s}\nspec:\n  refreshInterval: 5s\n  secretStoreRef: {kind: %s, name: %s}\n  target: {name: copy-%s}\n  data: [{secretKey: token, remoteRef: {key: %s, property: token}}]\n' \
    "$key" "$to" "$kind" "$store" "$key" "$secret" > "$W/es.yaml"; must "the copy of $key" waitFor 60 kubectl apply -f "$W/es.yaml"; done 3< "$W/rows"
may=$(kubectl auth can-i create serviceaccounts/default --subresource=token -n "$P" --as="system:serviceaccount:$P:external-secrets" 2>/dev/null)
if [ "$may" = no ]; then pass "the controller has no general right"; else fail "the controller still has a general right ($may)"; fi

echo; echo "== 1. with the token Roles"
[ "${PLANT:-}" = role ] && { kubectl -n krateo-tenant-logs delete rolebinding "$R-token" >/dev/null; echo "PLANTED: the log shipper's RoleBinding deleted"; }
recheck; good 1
[ "${PLANT:-}" = role ] && exit 0   # cleanup turns this into 1 when a check failed

echo; echo "== 2. without them (control)"
while read -r key _ _ sa ns _ _ _ <&3; do must "2: $key: RoleBinding $sa-token deleted" kubectl -n "$ns" delete rolebinding "$sa-token"; done 3< "$W/rows"
recheck
while read -r key kind store sa ns _ _ _ <&3; do
  if waitFor 120 is "$kind" "$ns" "$store" False; then pass "2: $key: the store is not Ready"; else fail "2: $key: the store should not be Ready ($(cond "$kind" "$ns" "$store"))"; fi
  kubectl -n "$P" logs deployment/external-secrets 2>/dev/null | tr -d '\\' > "$W/ctl.log"
  if grep -F 'serviceaccounts "'"$sa"'" is forbidden' "$W/ctl.log" > /dev/null; then pass "2: $key: the reason is the token of $sa"; else fail "2: $key: the controller names no refused token of $sa"; fi; done 3< "$W/rows"

echo; echo "== 3. the token Roles again"
for f in shipper connection restore; do must "3: apply: $f" kubectl apply -f "$W/$f.json"; done
recheck; good 3
