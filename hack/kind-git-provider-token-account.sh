#!/usr/bin/env bash
# The git-provider-token chart's token Role for its store's own account, on a throw-away kind cluster this script creates and deletes, with
# External Secrets where the platform installer puts it (release external-secrets in krateo-system) at ESO_CHART_VERSION (default 2.15.0).
# The chart is installed with Helm, from a published version (PREVIOUS) to this one and back. As in kind-git-provider-token.sh GitHub is never
# called: a post-renderer replaces the GithubAccessToken generator with External Secrets' `Fake` one of the same name, and the store the App's key
# is read from is one of External Secrets' `fake` provider. A second store, made by hand, has an account without a token Role.
# "general setting" is External Secrets' chart value rbac.serviceAccountTokenCreate.
#   0  PREVIOUS, general setting on: both stores are Ready, the token reaches the tenant namespace
#   1  this chart, general setting on: the Role and its RoleBinding; both stores Ready, a changed token arrives
#   2  general setting off: the chart's store is Ready and a changed token arrives; the other store is not Ready, its copy stays as it was
#   3  back to PREVIOUS, general setting off: no Role, so the chart's store is not Ready (the control for step 2); this chart again: Ready
#   4  general setting on: both Ready, a changed token arrives
#   5  back to PREVIOUS, general setting on: the Role is gone, both stores Ready; the copies are the same objects as in step 0
# Before every reading the controller is stopped, the stores' conditions are cleared and it is started again, so no older result is read.
# Made-up values only; nothing but sha256 prefixes and conditions is printed. PLANT=role deletes the RoleBinding before step 2 is read: the
# script must then end red.
# Needs kind, kubectl, helm 3, jq, openssl, python3 with PyYAML. Env: KIND_NODE_IMAGE, ESO_CHART_VERSION, PREVIOUS, PLANT (all optional).
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
ESO_VERSION=${ESO_CHART_VERSION:-2.15.0}
PREVIOUS=${PREVIOUS:-0.2.178}
NAME="gpta-$$"; W="$(mktemp -d)"; export KUBECONFIG="$W/kubeconfig"
ESO_NS=krateo-system; CTL="system:serviceaccount:$ESO_NS:external-secrets"; ROLE=git-token-reader-token
N=0; FAILS=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (want '$3', got '$2')"; fi; }
cleanup() { rc=$?; kind delete cluster --name "$NAME" >/dev/null 2>&1; rm -rf "$W"; echo; echo "$N checks, $FAILS failed"; [ "$FAILS" = 0 ] || rc=1; echo "END rc=$rc"; exit "$rc"; }
trap cleanup EXIT
waitFor() { local t=$1; shift; local end=$((SECONDS+t)); while [ $SECONDS -lt $end ]; do "$@" && return 0; sleep 2; done; return 1; }
sum() { sha256sum | cut -c1-16; }
newtoken() { # the generator's output and the hand-made store's source get a new made-up value
  local v; v=$(openssl rand -hex 16); WANT=$(printf '%s' "$v" | sum)
  printf '%s' "$v" > "$W/token"
  kubectl -n gpt get fake git-token-generator -o name >/dev/null 2>&1 && jq -nc --rawfile t "$W/token" '{spec:{data:{token:$t}}}' > "$W/patch.json" && kubectl -n gpt patch fake git-token-generator --type merge --patch-file "$W/patch.json" >/dev/null
  jq -n --rawfile t "$W/token" '{apiVersion:"v1",kind:"Secret",metadata:{name:"other-source",namespace:"gpt"},stringData:{token:$t}}' | kubectl apply -f - >/dev/null; }
copy() { kubectl -n tenant-a get secret "copy-$1" -o json 2>/dev/null | jq -r '.data.token // ""' | base64 -d | sum; }
copyuid() { kubectl -n tenant-a get secret "copy-$1" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
cond() { kubectl get clustersecretstore "$1" -o json 2>/dev/null | jq -r '[.status.conditions[]?|select(.type=="Ready")|.status]|first // "none"'; }
is() { [ "$(cond "$1")" = "$2" ]; }
arrived() { [ "$(copy "$1")" = "$WANT" ]; }
mayToken() { kubectl auth can-i create "serviceaccounts/$1" --subresource=token -n gpt --as="$CTL" 2>/dev/null; }
tokenroles() { kubectl -n gpt get role,rolebinding -o json | jq -c '[.items[]|select(.metadata.name|endswith("-token"))|.kind+"/"+.metadata.name]|sort'; }
eso() { # eso <true|false>: the general setting
  helm upgrade --install external-secrets oci://ghcr.io/external-secrets/charts/external-secrets --version "$ESO_VERSION" -n "$ESO_NS" --create-namespace \
    --set rbac.serviceAccountTokenCreate="$1" --wait --timeout 8m > "$W/eso.log" 2>&1 && pass "External Secrets $ESO_VERSION, general setting $1" || { fail "External Secrets $ESO_VERSION, general setting $1: $(tail -3 "$W/eso.log")"; exit 1; }; }
cat > "$W/fake-github.sh" <<'P'
#!/usr/bin/env bash
exec python3 -I -c '
import sys, yaml
out = []
token = open(sys.argv[1]).read()
for d in yaml.safe_load_all(sys.stdin):
    if not d:
        continue
    if d["kind"] == "GithubAccessToken":
        d = {"apiVersion": d["apiVersion"], "kind": "Fake", "metadata": d["metadata"], "spec": {"data": {"token": token}}}
    if d["kind"] == "ExternalSecret":
        for s in d["spec"].get("dataFrom") or []:
            s["sourceRef"]["generatorRef"]["kind"] = "Fake"
    out.append(d)
yaml.safe_dump_all(out, sys.stdout)' "$TOKEN_FILE"
P
chmod +x "$W/fake-github.sh"; export TOKEN_FILE="$W/token"
chart() { # chart <dir> <label>; retried, because External Secrets' webhook can lag its rollout by a few seconds
  local i; for i in 1 2 3 4 5 6; do helm upgrade --install gpt "$1" -n gpt --post-renderer "$W/fake-github.sh" \
      --set privateKeyStore.name=key-store --set privateKeyStore.remoteKey=placeholder-key --set-string github.appID=1000 --set-string github.installID=2000 \
      --set tokenSecretName=git-token --set tokenStoreName=git-token-store --set tokenRefreshInterval=5s > "$W/helm.log" 2>&1 && { pass "$2"; return; }; sleep 8; done
  fail "$2: $(tail -3 "$W/helm.log")"; exit 1; }
noctl() { [ -z "$(kubectl -n "$ESO_NS" get pods -l app.kubernetes.io/name=external-secrets,app.kubernetes.io/instance=external-secrets -o name)" ]; }
recheck() { # both stores are judged again from nothing, by a controller that starts now
  local s
  kubectl -n "$ESO_NS" scale deployment external-secrets --replicas=0 >/dev/null; waitFor 90 noctl || { fail "the controller did not stop"; exit 1; }
  for s in git-token-store other-store; do kubectl patch clustersecretstore "$s" --subresource=status --type=merge -p '{"status":{"conditions":null}}' >/dev/null
    [ "$(cond "$s")" = none ] || { fail "the conditions of $s were not cleared"; exit 1; }; done
  kubectl -n "$ESO_NS" scale deployment external-secrets --replicas=1 >/dev/null
  kubectl -n "$ESO_NS" rollout status deployment external-secrets --timeout=180s >/dev/null 2>&1 || { fail "the controller did not start"; exit 1; }; }
good() { # good <step> <store>...: Ready, and a token changed NOW arrives
  local step=$1 s; shift
  for s in "$@"; do waitFor 120 is "$s" True && pass "$step: store $s is Ready" || fail "$step: store $s is not Ready ($(cond "$s"))"; done
  newtoken
  for s in "$@"; do waitFor 120 arrived "$s" && pass "$step: the changed token arrives through $s" || fail "$step: the changed token does not arrive through $s"; done; }
bad() { # bad <step> <store> <account>: not Ready, for want of a token for exactly this account, and the copy stays
  local step=$1 s=$2 before; before=$(copy "$s")
  waitFor 120 is "$s" False && pass "$step: store $s is not Ready" || fail "$step: store $s should not be Ready ($(cond "$s"))"
  kubectl -n "$ESO_NS" logs deployment/external-secrets 2>/dev/null | tr -d '\\' > "$W/ctl.log"
  if grep -F 'serviceaccounts "'"$3"'" is forbidden' "$W/ctl.log" > /dev/null; then pass "$step: the reason is the token of $3"
  else fail "$step: the controller names no refused token of $3: $(grep -F "$s" "$W/ctl.log" | tail -1 | cut -c1-300)"; fi
  newtoken; sleep 25
  check "$step: the copy of $s stays as it was" "$(copy "$s")" "$before"; }

kind create cluster --name "$NAME" --kubeconfig "$KUBECONFIG" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 180s > "$W/kind.log" 2>&1 \
  || { tail -15 "$W/kind.log"; fail "kind"; exit 1; }
helm pull oci://ghcr.io/krateo-blueprints/charts/git-provider-token --version "$PREVIOUS" --untar -d "$W/previous" > "$W/pull.log" 2>&1 \
  && pass "the published chart $PREVIOUS is here" || { fail "pull $PREVIOUS: $(tail -2 "$W/pull.log")"; exit 1; }
OLD="$W/previous/git-provider-token"
grep -R "serviceaccounts/token" "$OLD/templates" > /dev/null && { fail "PREVIOUS $PREVIOUS already renders the token Role: name an older version"; exit 1; }
cp -R "$here/git-provider-token" "$W/this"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$W/this/Chart.yaml"; rm -f "$W/this/Chart.yaml.bak"
eso true
kubectl create namespace gpt >/dev/null; kubectl create namespace tenant-a >/dev/null; kubectl label namespace tenant-a krateo.io/tenant=true >/dev/null
newtoken
kubectl -n gpt create serviceaccount other-reader >/dev/null
kubectl -n gpt create role other-reader --verb=get --resource=secrets --resource-name=other-source >/dev/null
kubectl -n gpt create rolebinding other-reader --role=other-reader --serviceaccount=gpt:other-reader >/dev/null
stores() { kubectl apply -f - >/dev/null 2>"$W/apply.err" <<'Y'
apiVersion: external-secrets.io/v1
kind: ClusterSecretStore
metadata: {name: key-store}
spec:
  provider: {fake: {data: [{key: placeholder-key, value: placeholder-not-a-key}]}}
---
apiVersion: external-secrets.io/v1
kind: ClusterSecretStore
metadata: {name: other-store}
spec:
  conditions: [{namespaces: [tenant-a]}]
  provider:
    kubernetes:
      remoteNamespace: gpt
      server: {caProvider: {type: ConfigMap, name: kube-root-ca.crt, key: ca.crt, namespace: gpt}}
      auth: {serviceAccount: {name: other-reader, namespace: gpt}}
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: {name: copy-git-token-store, namespace: tenant-a}
spec:
  refreshInterval: 5s
  secretStoreRef: {kind: ClusterSecretStore, name: git-token-store}
  target: {name: copy-git-token-store}
  data: [{secretKey: token, remoteRef: {key: git-token, property: token}}]
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: {name: copy-other-store, namespace: tenant-a}
spec:
  refreshInterval: 5s
  secretStoreRef: {kind: ClusterSecretStore, name: other-store}
  target: {name: copy-other-store}
  data: [{secretKey: token, remoteRef: {key: other-source, property: token}}]
Y
}
waitFor 90 stores && pass "the stores and copies made by hand are applied" || { fail "the stores made by hand: $(tail -2 "$W/apply.err")"; exit 1; }

echo; echo "== 0. the published chart $PREVIOUS, general setting on"
chart "$OLD" "0: chart $PREVIOUS installed"
check "0: no token Role" "$(tokenroles)" '[]'
good 0 git-token-store other-store
U1=$(copyuid git-token-store); U2=$(copyuid other-store)

echo; echo "== 1. this chart, general setting on"
chart "$W/this" "1: upgraded to this chart"
check "1: one Role and one RoleBinding" "$(tokenroles)" "[\"Role/$ROLE\",\"RoleBinding/$ROLE\"]"
check "1: the Role allows a token of the reader account and nothing else" "$(kubectl -n gpt get role "$ROLE" -o json | jq -cS .rules)" '[{"apiGroups":[""],"resourceNames":["git-token-reader"],"resources":["serviceaccounts/token"],"verbs":["create"]}]'
check "1: it is bound to External Secrets' controller alone" "$(kubectl -n gpt get rolebinding "$ROLE" -o json | jq -cS .subjects)" '[{"kind":"ServiceAccount","name":"external-secrets","namespace":"krateo-system"}]'
recheck
good 1 git-token-store other-store

echo; echo "== 2. this chart, general setting off"
check "2: with the setting on the controller may ask for other-reader's token (so the next answers mean something)" "$(mayToken other-reader)" yes
eso false
check "2: the controller may ask for the reader account's token" "$(mayToken git-token-reader)" yes
check "2: not for other-reader's" "$(mayToken other-reader)" no
check "2: not for another account of the same namespace" "$(mayToken default)" no
[ "${PLANT:-}" = role ] && { kubectl -n gpt delete rolebinding "$ROLE" >/dev/null; echo "PLANTED: RoleBinding $ROLE deleted"; }
recheck
good 2 git-token-store
bad 2 other-store other-reader
[ "${PLANT:-}" = role ] && exit 0   # cleanup turns this into 1 when a check failed

echo; echo "== 3. without the Role, general setting off (control), and this chart again"
chart "$OLD" "3: back to chart $PREVIOUS"
check "3: the Role is gone" "$(tokenroles)" '[]'
recheck
bad 3 git-token-store git-token-reader
chart "$W/this" "3: this chart again"
recheck
good "3 (this chart again)" git-token-store

echo; echo "== 4. general setting on again"
eso true
recheck
good 4 git-token-store other-store

echo; echo "== 5. back to the published chart, general setting on"
chart "$OLD" "5: back to chart $PREVIOUS"
check "5: the Role is gone" "$(tokenroles)" '[]'
recheck
good 5 git-token-store other-store
check "5: the tenant's copy is the same object as in step 0" "$(copyuid git-token-store)" "$U1"
check "5: the other copy too" "$(copyuid other-store)" "$U2"
