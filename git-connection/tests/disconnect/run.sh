#!/usr/bin/env bash
# T12 on two real clusters (kind): the parent and one customer platform, open stand-in definitions, no real service.
# Needs docker, kind, kubectl, helm. Every step prints PASS or FAIL; the last line counts.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
NODE_IMAGE=${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}
PYTHON_IMAGE=mirror.gcr.io/library/python:3.13-alpine@sha256:2dafa4c95926379dcc636436837cce19e084c7c42cf65f141e011529febca06e
FAILS=0; W=$(mktemp -d); trap 'kind delete cluster --name t12-parent >/dev/null 2>&1; kind delete cluster --name t12-platform >/dev/null 2>&1; rm -rf "$W"; docker rm -f t12-web >/dev/null 2>&1' EXIT
kind create cluster --name t12-parent --image "$NODE_IMAGE" --kubeconfig "$W/parent" --wait 180s >/dev/null 2>&1 || { echo "FAIL parent cluster"; exit 1; }
kind create cluster --name t12-platform --image "$NODE_IMAGE" --kubeconfig "$W/platform" --wait 180s >/dev/null 2>&1 || { echo "FAIL platform cluster"; exit 1; }
p() { kubectl --kubeconfig "$W/parent" "$@"; }
c() { kubectl --kubeconfig "$W/platform" "$@"; }
pass() { echo "PASS $1"; }; fail() { echo "FAIL $1: ${2:-}"; FAILS=$((FAILS + 1)); }
out=$(sh tests/no-request-timeout.sh files 2>&1) && pass "no script limits kubectl with its own time option" || fail "no script limits kubectl with its own time option" "$out"

crd() { # group plural Kind [version]
  cat <<Y
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: $2.$1}
spec:
  group: $1
  scope: Namespaced
  names: {kind: $3, plural: $2, singular: $(tr '[:upper:]' '[:lower:]' <<<"$3")}
  versions:
    - {name: ${4:-v1}, served: true, storage: true, subresources: {status: {}}, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}
---
Y
}
{ crd github.krateo.io repositories Repository; crd composition.krateo.io gitconnections GitConnection; crd composition.krateo.io selfservicekrateoes SelfserviceKrateo; } | p apply -f - >/dev/null
crd github.krateo.io repositories Repository | c apply -f - >/dev/null
# what a recorded connection renders, as open stand-ins: nothing serves them
{ crd generators.external-secrets.io githubaccesstokens GithubAccessToken v1alpha1; crd external-secrets.io externalsecrets ExternalSecret
  crd github.krateo.io custompropertyconfigurations CustomPropertyConfiguration v1alpha1; crd github.krateo.io orginfoconfigurations OrgInfoConfiguration v1alpha1
  crd github.krateo.io customproperties CustomProperty v2022-11-28; crd github.krateo.io orginfos OrgInfo v2022-11-28; } | p apply -f - >/dev/null
p wait --for=condition=Established crd --all --timeout=90s >/dev/null; c wait --for=condition=Established crd --all --timeout=90s >/dev/null
p create ns krateo-system >/dev/null; p create ns tenant-a >/dev/null

# the read access of the platform, as the platform's parent publishes it
c create ns krateo-system >/dev/null; c -n krateo-system create sa reader >/dev/null
c create clusterrole reader --verb=get,list --resource=repositories.github.krateo.io >/dev/null
c create clusterrolebinding reader --clusterrole=reader --serviceaccount=krateo-system:reader >/dev/null
IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' t12-platform-control-plane)
kubectl --kubeconfig "$W/platform" config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' > "$W/ca"
printf 'apiVersion: v1\nkind: Config\ncurrent-context: r\nclusters: [{name: c, cluster: {server: "https://%s:6443", certificate-authority-data: "%s"}}]\nusers: [{name: u, user: {token: "%s"}}]\ncontexts: [{name: r, context: {cluster: c, user: u}}]\n' \
  "$IP" "$(cat "$W/ca")" "$(c -n krateo-system create token reader --duration=2h)" > "$W/reader"
p -n tenant-a create secret generic a-child-access --from-file=kubeconfig="$W/reader" >/dev/null
platform() { # $1: the name of the read access Secret, empty = publishes none
  printf 'apiVersion: composition.krateo.io/v1\nkind: SelfserviceKrateo\nmetadata: {name: a, namespace: tenant-a}\nspec: {}\n' | p apply -f - >/dev/null
  if [ -n "$1" ]; then p -n tenant-a patch selfservicekrateoes a --subresource=status --type=merge -p "{\"status\":{\"childAccess\":{\"secretRef\":{\"name\":\"$1\"}}}}" >/dev/null
  else p -n tenant-a patch selfservicekrateoes a --subresource=status --type=merge -p '{"status":{"childAccess":null}}' >/dev/null; fi
}
platform a-child-access
connection() { printf 'apiVersion: composition.krateo.io/v1\nkind: GitConnection\nmetadata: {name: c1, namespace: krateo-system}\nspec: {disconnect: %s}\n' "$1" | p apply -f - >/dev/null; }
repo() { # cluster-function namespace name keep
  local ann=""; [ "$4" = keep ] && ann=', annotations: {krateo.io/deletion-policy: orphan}'
  printf 'apiVersion: github.krateo.io/v1\nkind: Repository\nmetadata: {name: %s, namespace: %s%s}\nspec: {}\n' "$3" "$2" "$ann" | $1 apply -f - >/dev/null
}
connection false

cp -R . "$W/chart"; sed -i 's/CHART_VERSION/0.0.0/g' "$W/chart/Chart.yaml"
render() { helm --kubeconfig "$W/parent" upgrade --install c1 "$W/chart" -n krateo-system --set customerNamespace=tenant-a --set disconnect=true \
  --set global.compositionName=c1 --set 'disconnectCheck.schedule=0 0 1 1 *' >"$W/helm.log" 2>&1; }
p -n krateo-system create configmap git-connection-platform --from-literal=appID=1 --from-literal=keySecretName=app-key >/dev/null
render || { fail install "$(tail -3 "$W/helm.log")"; echo "SUMMARY fails=$FAILS"; exit 1; }
state() { p -n krateo-system get cm git-connection-tenant-a -o jsonpath='{.data.state}|{.data.reason}'; }
[[ "$(state)" != Disconnecting* ]] && pass "no record: not shown as disconnecting" || fail "no record: not shown as disconnecting" "$(state)"
# a recorded connection, as an earlier release of this chart would have left it
uid=$(p get ns tenant-a -o jsonpath='{.metadata.uid}')
p apply -f - >/dev/null <<Y
apiVersion: v1
kind: ConfigMap
metadata:
  name: git-connection-record-tenant-a-${uid:0:8}
  namespace: krateo-system
  labels: {app.kubernetes.io/managed-by: Helm}
  annotations: {meta.helm.sh/release-name: c1, meta.helm.sh/release-namespace: krateo-system, helm.sh/resource-policy: keep}
data: {appID: "1", organization: acme-org, organizationID: "77", challenge: krateo-connect-abcdefgh12, installationID: "900", namespaceUID: "$uid"}
Y
render || fail "render with a record" "$(tail -3 "$W/helm.log")"
[ "$(state)" = "Disconnecting|Waiting for the check." ] && pass "recorded and asked: Disconnecting, waiting" || fail "recorded and asked: Disconnecting, waiting" "$(state)"
# the platform's rule, as the tenant-admission chart of this repository renders it; without its switch it renders nothing
cp -R ../tenant-admission "$W/admission"; sed -i 's/CHART_VERSION/0.0.0/g' "$W/admission/Chart.yaml"
[ -z "$(helm template a "$W/admission" --set gitConnections.enabled=false | grep git-connection-disconnect)" ] && pass "the rule is off by default" || fail "the rule is off by default"
helm template a "$W/admission" --set gitConnections.enabled=true --show-only templates/git-connections.yaml > "$W/rule.yaml" && grep -q git-connection-disconnect "$W/rule.yaml" && p apply -f "$W/rule.yaml" >/dev/null || { fail "the rule could not be installed"; echo "SUMMARY fails=$FAILS"; exit 1; }
sleep 15

out=$(p -n krateo-system delete gitconnections c1 2>&1) && fail "hand delete refused (not asked to disconnect)" "$out" || pass "hand delete refused (not asked to disconnect)"
connection true
out=$(p -n krateo-system delete gitconnections c1 2>&1) && fail "hand delete refused (asked to disconnect)" "$out" || pass "hand delete refused (asked to disconnect)"
p get gitconnections c1 -n krateo-system >/dev/null 2>&1 || { fail "connection still there after refused deletes"; connection true; }
# the account of a customer with a long name, as the chart names it (dry runs: the rule judges the name only)
long_ns=tenant-a-longer-customer-name-one
long_sa=$(helm template c9 "$W/chart" -n krateo-system --set customerNamespace=$long_ns --set disconnect=true --set global.compositionName=c9 --show-only templates/disconnect-check.yaml | sed -n '/^kind: ServiceAccount/,/^---/s/^  name: //p' | head -1)
as() { p -n krateo-system delete gitconnections c1 --dry-run=server --as="system:serviceaccount:krateo-system:$1" --as-group=system:masters 2>&1; }
out=$(as "$long_sa") && [ -n "$long_sa" ] && pass "long customer name: its check may remove the connection ($long_sa)" || fail "long customer name: its check may remove the connection" "$long_sa: $out"
cut_sa=$(printf 'git-connection-%s-disconnect' "$long_ns" | cut -c1-52)
out=$(as "$cut_sa") && fail "planted: a name whose ending is cut off is refused" "$out" || { grep -q "not deleted by hand" <<<"$out" && pass "planted: a name whose ending is cut off is refused" || fail "planted: a name whose ending is cut off is refused" "$out"; }

N=0
left() { echo "Repository objects $1 still use this connection $2. To keep a repository on GitHub, set the annotation krateo.io/deletion-policy: orphan on its object. To give it up, delete the object: the repository on GitHub is deleted too."; }
going() { echo "Repository objects $1 are being deleted, but the deletion has not finished $2. The status of each says why. If GitHub no longer answers for one, set the annotation krateo.io/deletion-policy: orphan on it: the object then goes, and the repository stays on GitHub and has to be deleted there."; }
AGAIN="This is checked again by itself."; ADMIN="Only an administrator of the main platform can do this."; INSIDE="inside the customer's platform"
PARENT_LEFT="$(left "on the main platform" "(1): tenant-a/mine") $ADMIN $AGAIN"
INSIDE_LEFT="$(left "$INSIDE" "(1): default/theirs") $AGAIN"
CLEAR="Nothing still uses the connection. It is being removed."
NOREAD="A platform of this customer can't be read."
check() { # label, expected state, the whole expected reason
  N=$((N + 1)); p -n krateo-system create job "t$N" --from=cronjob/git-connection-tenant-a-disconnect >/dev/null
  p -n krateo-system wait --for=condition=Complete "job/t$N" --timeout=300s >/dev/null 2>&1 || { fail "$1" "job did not complete: $(p -n krateo-system logs "job/t$N" 2>&1 | tail -3)"; return; }
  local got reason; got=$(p -n krateo-system get cm git-connection-disconnect-c1 -o jsonpath='{.data.state}'); reason=$(p -n krateo-system get cm git-connection-disconnect-c1 -o jsonpath='{.data.reason}')
  local there=yes; p -n krateo-system get gitconnections c1 >/dev/null 2>&1 || there=no
  local want_there=yes; [ "$2" = clear ] && want_there=no
  if [ "$got" = "$2" ] && [ "$there" = "$want_there" ] && [ "$reason" = "$3" ]; then pass "$1"; else fail "$1" "state=$got connection=$there reason=$reason"; fi
}
repo p tenant-a mine no;           check "object without keep on the parent blocks" blocked "$PARENT_LEFT"
repo p tenant-a mine keep; repo c default theirs no
check "object without keep inside the platform blocks" blocked "$INSIDE_LEFT"
render; [[ "$(state)" == "Disconnecting|"*"(1): default/theirs."* ]] && pass "the status carries the check's reason" || fail "the status carries the check's reason" "$(state)"
repo c default theirs keep
c delete clusterrole reader >/dev/null; c create clusterrole reader --verb=get,list --resource=namespaces >/dev/null
check "reader without the right to list repositories blocks, and says so" blocked "The check has no right to list the repositories inside the customer's platform. The platform's read access must be given that right."
c delete clusterrole reader >/dev/null; c create clusterrole reader --verb=get,list --resource=repositories.github.krateo.io >/dev/null
platform a-child-access; render
p -n tenant-a create secret generic bad-access --from-literal=kubeconfig="$(sed 's/token: "[^"]*"/token: "not-a-token"/' "$W/reader")" >/dev/null
platform "";                       check "platform without read access blocks" blocked "A platform of this customer publishes no read access, so it can't be read."
platform missing-secret;           check "read access Secret that cannot be read blocks" blocked "The read access of a platform can't be read."
platform bad-access; render;   check "platform that refuses the sign-in blocks" blocked "$NOREAD"
platform a-child-access; render
# the check outside the cluster, as its own account, so that the run can step in between its reading and its removal
printf '#!/bin/sh\ncase "$*" in *"delete gitconnections"*) [ -z "${BETWEEN:-}" ] || sh "$BETWEEN" ;; esac\nexec %s "$@"\n' "$(command -v kubectl)" > "$W/kubectl"; chmod +x "$W/kubectl"
cp "$W/parent" "$W/as-check"; kubectl --kubeconfig "$W/as-check" config set-credentials check --token="$(p -n krateo-system create token git-connection-tenant-a-disconnect --duration=1h)" >/dev/null
kubectl --kubeconfig "$W/as-check" config set-context --current --user=check >/dev/null
direct() { # script; BETWEEN from the caller
  PATH="$W:$PATH" KUBECONFIG="$W/as-check" NS=krateo-system RELEASE=c1 COMPOSITION=c1 CUSTOMER_NS=tenant-a KINDS=repositories.github.krateo.io TMPDIR="$W" sh "$1"
}
plant() { # sed expression, output file
  sed "$1" files/disconnect-check.sh > "$2"; ! cmp -s files/disconnect-check.sh "$2" || fail "planted fault applies" "$2 is the unchanged script"
}
# (planted fault) a check that counts nothing: the row "an object without keep blocks" must then fail
plant 's/!= "orphan"/== "no such mark"/' "$W/faulty.sh"
repo p tenant-a mine no
cp "$W/faulty.sh" "$W/run.sh"; direct "$W/run.sh" >/dev/null 2>&1
if p -n krateo-system get gitconnections c1 >/dev/null 2>&1; then echo "planted fault was NOT noticed"; fail "planted fault is red" "the faulty check kept the connection"
else echo "FAIL (planted, expected) object without keep on the parent blocks: the faulty check removed the connection"; pass "planted fault is red"; fi
connection true; direct files/disconnect-check.sh >/dev/null 2>&1
p -n krateo-system get gitconnections c1 >/dev/null 2>&1 && pass "same object, real check: the connection stays" || fail "same object, real check: the connection stays"
repo p tenant-a mine keep
check "only kept objects left: the check removes the connection" clear "$CLEAR"
# the platform really read through its own access, and empty
connection true; p -n tenant-a delete repositories mine >/dev/null; c -n default delete repositories theirs >/dev/null
check "platform read and empty: the connection is removed" clear "$CLEAR"
connection true; repo c default theirs no
check "one object in the platform: the connection stays" blocked "$INSIDE_LEFT"
p -n krateo-system logs "job/t$N" > "$W/pod.log" 2>&1
grep -q "^blocked, see the result" "$W/pod.log" && ! grep -q "default/theirs" "$W/pod.log" && pass "the pod's log does not name the object" || fail "the pod's log does not name the object" "$(head -3 "$W/pod.log")"
c -n default delete repositories theirs >/dev/null
# more than five: five names and the number of the others
for i in 1 2 3 4 5 6 7; do repo c default "many$i" no; done
check "seven objects: five names, and two more" blocked "$(left "$INSIDE" "(7): default/many1, default/many2, default/many3, default/many4, default/many5 and 2 more") $AGAIN"
c -n default delete repositories --all >/dev/null
# the longest name there can be: cut, and the result and the rendered state stay readable
long=$(printf 'x%.0s' $(seq 253)); repo c default "$long" no; want="$(left "$INSIDE" "(1): default/$(printf 'x%.0s' $(seq 112))...") $AGAIN"
[ "$(c -n default get repositories -o json | jq -r '.items[0].metadata.name | length')" = 253 ] || fail "the longest name" "the object is not there"
check "the longest name: cut after 120 characters" blocked "$want"
render; [ "$(state)" = "Disconnecting|$want" ] && pass "the longest name: the state is whole" || fail "the longest name: the state is whole" "$(state)"
c -n default delete repositories --all >/dev/null
# two customers, each with an object on the main platform: neither text names the other's
p create ns tenant-b >/dev/null; repo p tenant-a mine no; repo p tenant-b other no
printf 'apiVersion: composition.krateo.io/v1\nkind: GitConnection\nmetadata: {name: c2, namespace: krateo-system}\nspec: {disconnect: true}\n' | p apply -f - >/dev/null
helm --kubeconfig "$W/parent" upgrade --install c2 "$W/chart" -n krateo-system --set customerNamespace=tenant-b --set disconnect=true \
  --set global.compositionName=c2 --set 'disconnectCheck.schedule=0 0 1 1 *' >"$W/helm2.log" 2>&1 || fail "the second customer" "$(tail -3 "$W/helm2.log")"
check "two customers: the first one's text names only its own object" blocked "$PARENT_LEFT"
p -n krateo-system create job second --from=cronjob/git-connection-tenant-b-disconnect >/dev/null; p -n krateo-system wait --for=condition=Complete job/second --timeout=300s >/dev/null 2>&1
got=$(p -n krateo-system get cm git-connection-disconnect-c2 -o jsonpath='{.data.reason}')
[ "$got" = "$(left "on the main platform" "(1): tenant-b/other") $ADMIN $AGAIN" ] && pass "two customers: the second one's text names only its own object" || fail "two customers: the second one's text names only its own object" "$got"
# (planted fault) a check that asks for every namespace: its own account may not, so no name comes out
plant 's/remaining "$kind" "" -n "$CUSTOMER_NS"/remaining "$kind" "" -A/' "$W/faulty-wide.sh"; direct "$W/faulty-wide.sh" >/dev/null 2>&1
got=$(p -n krateo-system get cm git-connection-disconnect-c1 -o jsonpath='{.data.reason}')
[ "$got" = "The check has no right to list the repository objects on the main platform." ] && pass "planted: a check that asks for every namespace gets no answer" || fail "planted: a check that asks for every namespace gets no answer" "$got"
p -n tenant-a delete repositories mine >/dev/null; p -n tenant-b delete repositories other >/dev/null
# an object that hangs in deletion (a finalizer nobody takes away here), beside one that is not being deleted
repo c default stuck no; c -n default patch repositories stuck --type=merge -p '{"metadata":{"finalizers":["example.test/hold"]}}' >/dev/null; c -n default delete repositories stuck --wait=false >/dev/null
repo c default theirs no
check "one left and one hanging in deletion: each with its own way out" blocked "$(left "$INSIDE" "(1): default/theirs") $(going "$INSIDE" "(1): default/stuck") $AGAIN"
c -n default delete repositories theirs >/dev/null
check "only one hanging in deletion: blocks" blocked "$(going "$INSIDE" "(1): default/stuck") $AGAIN"
plant 's/select(.going) | .name/select(false) | .name/' "$W/faulty-going.sh"
direct "$W/faulty-going.sh" >/dev/null 2>&1
if p -n krateo-system get gitconnections c1 >/dev/null 2>&1; then fail "planted: hanging objects not counted is red" "the faulty check kept the connection"
else echo "FAIL (planted, expected) only one hanging in deletion: the faulty check removed the connection"; pass "planted: hanging objects not counted is red"; connection true; fi
c -n default annotate repositories stuck krateo.io/deletion-policy=orphan >/dev/null || fail "the mark on a hanging object" "could not be set"
[ -n "$(c -n default get repositories stuck -o jsonpath='{.metadata.deletionTimestamp}')" ] || fail "the hanging object" "it is not there any more, the next row shows nothing"
check "the mark set on a hanging object: the check removes the connection" clear "$CLEAR"
c -n default patch repositories stuck --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null
connection true
# the same question with and without the option, in the pod
both='r="kubectl -n tenant-a get repositories.github.krateo.io"; $r >/dev/null 2>&1; a=$?; $r --request-timeout=30s >/dev/null 2>&1; echo "without=$a with=$?"'
p -n krateo-system create job timeout --from=cronjob/git-connection-tenant-a-disconnect --dry-run=client -o json \
  | jq --arg s "$both" '.spec.template.spec.containers[0].command=["sh","-c",$s]' | p apply -f - >/dev/null
p -n krateo-system wait --for=condition=Complete job/timeout --timeout=300s >/dev/null 2>&1
got=$(p -n krateo-system logs job/timeout)
[ "$got" = "without=0 with=1" ] && pass "in the pod, the time limit alone loses the pod's login: $got" || fail "the time limit and the pod's login" "$got"
# the list inside a platform without -A (planted fault): an object outside the default namespace is then not seen
c create ns apps >/dev/null; repo c apps theirs no
direct files/disconnect-check.sh >/dev/null 2>&1
[ "$(p -n krateo-system get cm git-connection-disconnect-c1 -o jsonpath='{.data.reason}')" = "$(left "$INSIDE" "(1): apps/theirs") $AGAIN" ] && p -n krateo-system get gitconnections c1 >/dev/null 2>&1 \
  && pass "same object in another namespace, real check: the connection stays" || fail "same object in another namespace, real check: the connection stays"
plant 's/remaining "$kind" "$TMP\/platform-$i" -A/remaining "$kind" "$TMP\/platform-$i"/' "$W/faulty-scope.sh"
direct "$W/faulty-scope.sh" >/dev/null 2>&1
if p -n krateo-system get gitconnections c1 >/dev/null 2>&1; then fail "planted narrow list is red" "the faulty check kept the connection"
else echo "FAIL (planted, expected) same object in another namespace: the faulty check removed the connection"; pass "planted narrow list is red"; connection true; fi
c -n apps delete repositories theirs >/dev/null
# the platform's address answered by something that is no API server: 404 to everything, or a 200 with some page
cat > "$W/web.py" <<'P'
import http.server, threading
def serve(port, code):
    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(code); self.send_header("Content-Type", "text/html"); self.end_headers()
            self.wfile.write(b"<html>nothing here</html>")
    return http.server.ThreadingHTTPServer(("", port), H)
threading.Thread(target=serve(8404, 404).serve_forever, daemon=True).start()
serve(8200, 200).serve_forever()
P
docker run -d --rm --name t12-web --network kind -v "$W/web.py:/web.py:ro" "$PYTHON_IMAGE" python /web.py >/dev/null || fail "web server" "did not start"
WEB=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' t12-web); sleep 5
for port in 8404 8200; do
  printf 'apiVersion: v1\nkind: Config\ncurrent-context: r\nclusters: [{name: c, cluster: {server: "http://%s:%s"}}]\nusers: [{name: u, user: {token: "x"}}]\ncontexts: [{name: r, context: {cluster: c, user: u}}]\n' "$WEB" "$port" \
    | p -n tenant-a create secret generic "web-$port" --from-file=kubeconfig=/dev/stdin >/dev/null
done
connection true
platform web-8200; render; check "platform address answering 200 with another page blocks" blocked "$NOREAD"
platform web-8404; render; check "platform address answering 404 to everything blocks" blocked "$NOREAD"
# a 404 taken for "not served" again (planted fault): the row above must then fail
plant 's/get --raw \/apis 2>"$TMP\/err") || { why; return 2; }/get --raw \/apis 2>"$TMP\/err") || { grep -q "^Error from server (NotFound)" "$TMP\/err" \&\& return 1; why; return 2; }/' \
  "$W/faulty-404.sh"
direct "$W/faulty-404.sh" >/dev/null 2>&1
if p -n krateo-system get gitconnections c1 >/dev/null 2>&1; then fail "planted 404 as not served is red" "the faulty check kept the connection"
else echo "FAIL (planted, expected) platform address answering 404 to everything blocks: the faulty check removed the connection"; pass "planted 404 as not served is red"; connection true; fi
docker rm -f t12-web >/dev/null 2>&1
platform a-child-access; render
# another API group that nothing answers, on both clusters
unrelated() { printf 'apiVersion: apiregistration.k8s.io/v1\nkind: APIService\nmetadata: {name: v1.unrelated.example.org}\nspec: {group: unrelated.example.org, version: v1, insecureSkipTLSVerify: true, groupPriorityMinimum: 100, versionPriority: 100, service: {name: none, namespace: default}}\n'; }
unrelated | p apply -f - >/dev/null; unrelated | c apply -f - >/dev/null; sleep 30
check "an unrelated API group does not answer: the connection is still removed" clear "$CLEAR"
unrelated | p delete -f - >/dev/null; unrelated | c delete -f - >/dev/null
# the platform does not serve the kind at all: nothing of it can be left there
connection true; c delete crd repositories.github.krateo.io >/dev/null
check "platform without the repository kind: the connection is removed" clear "$CLEAR"
# (b) an object that appears after the reading and before the removal
connection true
printf '%s\n' "printf 'apiVersion: github.krateo.io/v1\\nkind: Repository\\nmetadata: {name: late, namespace: tenant-a}\\nspec: {}\\n' | kubectl --kubeconfig '$W/parent' apply -f - >/dev/null" > "$W/between.sh"
BETWEEN="$W/between.sh" direct files/disconnect-check.sh > "$W/late.log" 2>&1
late=$(p -n tenant-a get repositories late -o name 2>/dev/null); gone=no; p -n krateo-system get gitconnections c1 >/dev/null 2>&1 || gone=yes
echo "MEASURED object created between check and removal: connection removed=$gone, object still there=${late:-no}"
[ "$gone" = yes ] && [ -n "$late" ] && pass "measured: a late object is not noticed, the connection is removed" || fail "late object" "removed=$gone object=$late $(tail -2 "$W/late.log")"
p -n tenant-a delete repositories late >/dev/null
# control: without the binding the same hand delete goes through, so the refusals above were the rule's
connection false; p delete validatingadmissionpolicybinding git-connection-disconnect >/dev/null; sleep 15
p -n krateo-system delete gitconnections c1 >/dev/null 2>&1 && pass "control: without the rule a hand delete goes through" || fail "control: without the rule a hand delete goes through"
echo "SUMMARY fails=$FAILS"; [ "$FAILS" -eq 0 ]
