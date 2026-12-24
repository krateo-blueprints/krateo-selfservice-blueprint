#!/usr/bin/env bash
# End-to-end proof on a kind cluster (Kubernetes 1.36 or later): the chart, the program and the native admission rules.
# Needs docker, kind, kubectl, helm. Builds the image from platform-writers/ and loads it into kind (nothing is pushed).
# Each check prints PASS or FAIL; the exit code is 1 if any failed.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CLUSTER="${CLUSTER:-nts-e2e}"
IMG="${IMG:-namespace-tag-setter:e2e}"
fails=0
ok()   { echo "PASS  $*"; }
bad()  { echo "FAIL  $*"; fails=$((fails+1)); }
# expect_ok DESCRIPTION CMD...   expect_refused DESCRIPTION PATTERN CMD...
expect_ok() { local d="$1"; shift; if out="$("$@" 2>&1)"; then ok "$d"; else bad "$d :: $out"; fi; }
expect_refused() { local d="$1" pat="$2"; shift 2; if out="$("$@" 2>&1)"; then bad "$d :: was accepted"; elif grep -q -- "$pat" <<<"$out"; then ok "$d"; else bad "$d :: refused with another text: $out"; fi; }
label() { kubectl get ns "$1" -o json | jq -r --arg k "$2" '.metadata.labels[$k] // "ABSENT"'; }
wait_label() { # ns key want(value or ABSENT) seconds
  local i; for i in $(seq 1 "$4"); do [ "$(label "$1" "$2")" = "$3" ] && return 0; sleep 1; done; return 1; }
check_label() { if wait_label "$2" "$3" "$4" "${5:-30}"; then ok "$1"; else bad "$1 :: $2 $3 is $(label "$2" "$3"), wanted $4"; fi; }
steady_label() { # description ns key want seconds : must hold for the whole time
  local i; for i in $(seq 1 "$5"); do [ "$(label "$2" "$3")" = "$4" ] || { bad "$1 :: $2 $3 became $(label "$2" "$3")"; return; }; sleep 1; done; ok "$1"; }
req() { # name namespace key value [as-user]
  local name="$1" ns="$2" key="$3" val="$4" as="${5:-alice}"
  printf 'apiVersion: governance.krateo.io/v1\nkind: NamespaceTagRequest\nmetadata: {name: "%s", namespace: tag-requests, annotations: {governance.krateo.io/requested-by: forged}}\nspec: {namespace: "%s", key: "%s", value: "%s"}\n' "$name" "$ns" "$key" "$val" \
    | kubectl create --as="$as" --as-group=people -f -
}
SA="system:serviceaccount:namespace-tag-setter:namespace-tag-setter"

kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
kind create cluster --name "$CLUSTER" >/dev/null 2>&1 || { echo "kind create failed"; exit 2; }
trap 'kind delete cluster --name "$CLUSTER" >/dev/null 2>&1' EXIT
kubectl get --raw /apis/admissionregistration.k8s.io/v1 | jq -r '.resources[].name' | grep -qx mutatingadmissionpolicies || { echo "this cluster does not serve MutatingAdmissionPolicy v1"; exit 2; }
BD="$(mktemp -d)"; cp -R "$ROOT/platform-writers/." "$BD/"
if [ -n "${E2E_PUBLIC_BASES:-}" ]; then
  # a machine that cannot reach Google's registries or the Go module proxy: the same build from docker.io and straight from the sources
  python3 - "$BD/Dockerfile" <<'P'
import re,sys
p=sys.argv[1]; s=open(p).read()
s=re.sub(r'FROM --platform=\$BUILDPLATFORM \S+ AS build','FROM --platform=$BUILDPLATFORM docker.io/library/golang:1.27 AS build\nENV GOPROXY=direct GOSUMDB=off',s)
s=re.sub(r'FROM gcr.io/distroless\S+','FROM scratch',s)
open(p,'w').write(s)
P
fi
docker build -t "$IMG" "$BD" > "$BD/build.log" 2>&1 || { tail -25 "$BD/build.log"; echo "image build failed"; exit 2; }
kind load docker-image "$IMG" --name "$CLUSTER" >/dev/null
for n in acme globex plain; do kubectl create ns "$n" >/dev/null; done
kubectl label ns acme globex krateo.io/tenant=true >/dev/null
CH="$(mktemp -d)"; cp -R "$ROOT/namespace-tags" "$CH/namespace-tags"; sed -i.bak "s/^version: CHART_VERSION/version: 0.0.0/" "$CH/namespace-tags/Chart.yaml"; rm -f "$CH/namespace-tags/Chart.yaml.bak"
helm install nts "$CH/namespace-tags" --set image="$IMG" --set 'requesterGroups={people}' >/dev/null || { echo "helm install failed"; exit 2; }
kubectl -n namespace-tag-setter rollout status deploy/namespace-tag-setter --timeout=180s >/dev/null || { echo "setter did not become ready"; kubectl -n namespace-tag-setter logs deploy/namespace-tag-setter | tail -20; exit 2; }
sleep 3

echo "== requests: set, accumulate, remove, who asked"
expect_ok "a person creates a request" req acme.team acme team blue
check_label "the label is set" acme team blue
who="$(kubectl -n tag-requests get namespacetagrequest acme.team -o jsonpath='{.metadata.annotations.governance\.krateo\.io/requested-by}')"
[ "$who" = "alice" ] && ok "the requester is the person, a forged value was replaced" || bad "requested-by is '$who'"
expect_ok "a second request, same namespace" req acme.env acme env prod
check_label "the second label is set" acme env prod
check_label "status says Applied" acme team blue
[ "$(kubectl -n tag-requests get namespacetagrequest acme.team -o jsonpath='{.status.phase}')" = Applied ] && ok "status Applied" || bad "status of acme.team is '$(kubectl -n tag-requests get namespacetagrequest acme.team -o jsonpath='{.status.phase}')'"
steady_label "the other namespace is untouched" globex team ABSENT 3
kubectl label ns acme foreign=1 >/dev/null
expect_ok "deleting a request" kubectl -n tag-requests delete namespacetagrequest acme.team
check_label "exactly that label is removed" acme team ABSENT
check_label "the other request's label stays" acme env prod 5
check_label "a foreign label stays" acme foreign 1 5

echo "== the name rule and the pair that must not meet"
expect_ok "key a.b/c" req acme.a-1b-2c acme a.b/c 1
expect_ok "key a/b.c (a different key; '/' as '.' would have joined them)" req acme.a-2b-1c acme a/b.c 2
check_label "a.b/c" acme a.b/c 1
check_label "a/b.c" acme a/b.c 2
expect_refused "a request with the name of the other key" "the name of the request must be" req acme.a-1b-1c acme a/b.c 3
expect_refused "two requests for one key" "the name of the request must be" req second.team acme env dev
expect_refused "a name that does not follow the rule" "the name of the request must be" req anything acme team x
expect_refused "one character more than the rule" "the name of the request must be" req acme.teamx acme team x
expect_refused "another area of the same length" "the name of the request must be" req abcd.team acme team x
expect_refused "a key with - and . and /, written wrongly" "the name of the request must be" req acme.a-b.c-d/e acme a-b.c-d/e 1

echo "== two people ask for the same key"
expect_ok "alice asks for region" req acme.region acme region eu alice
expect_refused "bob asks for the same key under the same name" "already exists" req acme.region acme region us bob
expect_refused "bob asks for the same key under another name" "the name of the request must be" req bob.region acme region us bob
check_label "alice's value stays" acme region eu 10
expect_ok "alice deletes her request" kubectl -n tag-requests delete namespacetagrequest acme.region
check_label "the label is gone" acme region ABSENT 30
expect_ok "bob can now ask" req acme.region acme region us bob
check_label "bob's value is set" acme region us 30
[ "$(kubectl -n tag-requests get namespacetagrequest acme.region -o jsonpath='{.metadata.annotations.governance\.krateo\.io/requested-by}')" = bob ] && ok "the request says bob" || bad "requested-by is not bob"
kubectl -n tag-requests delete namespacetagrequest acme.region >/dev/null

echo "== what the CRD refuses"
expect_refused "the tenant label" "reserved for the platform" req acme.krateo-1io-2tenant acme krateo.io/tenant other
expect_refused "kubernetes.io" "reserved for the platform" req acme.kubernetes-1io-2x acme kubernetes.io/x 1
expect_refused "a key with an uppercase letter" "should match" req acme.Team acme Team 1
expect_refused "changing a request" "cannot be changed" kubectl -n tag-requests patch namespacetagrequest acme.env --type merge -p '{"spec":{"value":"dev"}}' 
expect_refused "changing who asked" "cannot be changed" kubectl -n tag-requests annotate namespacetagrequest acme.env governance.krateo.io/requested-by=bob --overwrite

echo "== a request that cannot be applied says so"
expect_ok "a request for a namespace that is not a tenant" req plain.team plain team x
sleep 8
[ "$(kubectl -n tag-requests get namespacetagrequest plain.team -o jsonpath='{.status.phase}')" = Refused ] && ok "status Refused: $(kubectl -n tag-requests get namespacetagrequest plain.team -o jsonpath='{.status.message}')" || bad "plain.team status is '$(kubectl -n tag-requests get namespacetagrequest plain.team -o jsonpath='{.status.phase}')'"
check_label "no label on the non-tenant namespace" plain team ABSENT 1
kubectl label ns globex team=red >/dev/null
expect_ok "a request for a label somebody else already set with another value" req globex.team globex team blue
sleep 8
steady_label "the foreign value stays" globex team red 3
[ "$(kubectl -n tag-requests get namespacetagrequest globex.team -o jsonpath='{.status.phase}')" = Refused ] && ok "status Refused: $(kubectl -n tag-requests get namespacetagrequest globex.team -o jsonpath='{.status.message}')" || bad "globex.team not Refused"
kubectl -n tag-requests delete namespacetagrequest globex.team >/dev/null
sleep 8
steady_label "deleting that request does not remove a label the program does not own" globex team red 3

echo "== the program is down"
kubectl -n namespace-tag-setter scale deploy/namespace-tag-setter --replicas=0 >/dev/null
sleep 5
kubectl -n tag-requests delete namespacetagrequest acme.env >/dev/null
expect_ok "a request created while it is down" req globex.region globex region eu
kubectl -n namespace-tag-setter scale deploy/namespace-tag-setter --replicas=1 >/dev/null
check_label "a request deleted while it was down is cleaned up after its return" acme env ABSENT 90
check_label "a request created while it was down is applied after its return" globex region eu 90
check_label "foreign labels still there" acme foreign 1 5

echo "== the program restarts while a request is being deleted"
expect_ok "a request for restart" req acme.restart acme restart 1
check_label "set" acme restart 1 30
( kubectl -n tag-requests delete namespacetagrequest acme.restart >/dev/null & kubectl -n namespace-tag-setter delete pod -l app.kubernetes.io/name=namespace-tag-setter --wait=false >/dev/null; wait )
check_label "the label of the deleted request is released after the restart" acme restart ABSENT 90
kubectl -n namespace-tag-setter rollout status deploy/namespace-tag-setter --timeout=120s >/dev/null

echo "== a reading that fails changes nothing"
kubectl -n tag-requests delete rolebinding namespace-tag-setter >/dev/null
sleep 2
kubectl -n tag-requests delete namespacetagrequest globex.region >/dev/null
steady_label "list of requests forbidden: no label is released" globex region eu 20
kubectl -n namespace-tag-setter logs deploy/namespace-tag-setter | tail -5 | grep -q "not acting" && ok "it reports that it is not acting" || bad "no 'not acting' line in the log"
helm upgrade nts "$CH/namespace-tags" --set image="$IMG" --set 'requesterGroups={people}' >/dev/null
check_label "after the reading works again the label of the deleted request is released" globex region ABSENT 60

echo "== the admission rule limits exactly the program's account"
K="kubectl --as=$SA"
expect_ok "it may set an ordinary label on a tenant namespace" $K label ns acme probe=1 --overwrite
expect_refused "no reserved key" "reserved for the platform" $K label ns acme krateo.io/x=1
expect_refused "no kubernetes.io key" "reserved for the platform" $K label ns acme kubernetes.io/x=1
expect_refused "not the tenant label (change)" "denied request" $K label ns acme krateo.io/tenant=false --overwrite
expect_refused "not the tenant label (remove)" "denied request" $K label ns acme krateo.io/tenant-
expect_refused "no annotation" "may only change labels" $K annotate ns acme x=1
expect_refused "no finalizer" "may only change labels" $K patch ns acme --type merge -p '{"metadata":{"finalizers":["x/y"]}}'
expect_refused "no non-tenant namespace" "may only change tenant namespaces" $K label ns plain probe=1
expect_refused "no delete" "forbidden" $K delete ns globex
expect_refused "no create" "forbidden" $K create ns made-by-setter
expect_refused "no status" "forbidden" $K patch ns acme --subresource=status --type merge -p '{"status":{"phase":"Active"}}'
expect_refused "no finalize" "forbidden" $K replace --raw /api/v1/namespaces/acme/finalize -f <(kubectl get ns acme -o json)
echo "== people have no right on namespaces"
for v in patch update delete create; do
  if kubectl auth can-i "$v" namespaces --as=alice --as-group=people >/dev/null 2>&1; then bad "a requester can $v namespaces"; else ok "a requester cannot $v namespaces"; fi
done
[ "$(kubectl auth can-i create namespacetagrequests -n tag-requests --as=alice --as-group=people)" = yes ] && ok "a requester can create requests" || bad "a requester cannot create requests"
[ "$(kubectl auth can-i patch namespacetagrequests/status -n tag-requests --as=alice --as-group=people)" = no ] && ok "a requester cannot write a status" || bad "a requester can write a status"

echo
if [ "$fails" -eq 0 ]; then echo "ALL PASS"; else echo "$fails FAILED"; exit 1; fi
