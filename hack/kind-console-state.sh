#!/usr/bin/env bash
# The OpenStack console's state from one chart to the other, on a throw-away kind cluster created and deleted inside this script
# (docs/gate-writer.md, docs/child-composition-status.md). Run by .github/workflows/console-state-kind.yaml.
#
# What is real: the selfservice chart renders the tenant's Keycloak client and the console-state ConfigMap with its own lookups against this
# API server; the gate-writer chart installs the gate check, which runs as its own CronJob's Job with its own ServiceAccount and rights.
# What is a stand-in: there is no Keycloak and no provider. The Keycloak kinds are CRDs without a schema, and this script writes the status a
# provider would write. There is no composition controller: each "render" below is one run of `helm template --dry-run=server`, applied.
#
# Planted: the client missing, not ready, ready but not rendered again, changed and not confirmed at the new generation, changed on the live
# object with no render after it, the object with a value missing, a report without the two names, a report of another blueprint, the object
# missing, and no OpenStack sign-in (a listed customer and one that is not). Then the reports move to a namespace of their own, and the check's right with them, and the rule for who may write a report is
# switched on: only then does the check say ok. Until then a report at the right level is notVerified. hack/kind-console-writers.sh tests the rule itself.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
cluster="constate-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"
reports=krateo-console-reports; ns=tenant-acme; client=child-acme.dev-os; cm=tenant-acme-dev-console-state; gw=gate-writer
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
cleanup() {
  rc=$?
  if [ "$rc" -ne 0 ] && [ -s "$kc" ]; then
    echo "== state at failure"
    K -n krateo-system get configmaps -l krateo.io/purpose=console-state -o yaml 2>&1 | head -40 || true
    K -n "$gw" get jobs,pods 2>&1 | head || true
  fi
  kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"
}
trap cleanup EXIT
die() { echo "FAIL: $1"; exit 1; }
eq() { [ "$2" = "$3" ] && echo "PASS: $1" || die "$1: got '$2', want '$3'"; }

kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 180s >/dev/null
for n in krateo-system "$ns" krateo-blueprint-records; do K create namespace "$n" >/dev/null; done
# the owner's account, as onboarding records it at sign-in (made up): without it the chart writes no membership and stops
K annotate namespace "$ns" krateo.io/tenant-account-id=00000000-0000-0000-0000-000000000001 krateo.io/tenant-account-issuer=https://keycloak.cmp.example.test/realms/krateo >/dev/null

cp -R "$root/chart" "$work/chart"; cp -R "$root/child-platform-profile" "$work/profile"; cp -R "$root/child-platform-profile-crd" "$work/profile-crd"; cp -R "$root/gate-writer" "$work/gate-writer"
for f in "$work"/*/Chart.yaml; do sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' "$f"; rm "$f.bak"; done

crd() { # crd <group> <Kind> <plural>: a kind with no schema and a status subresource
  cat <<Y | K apply -f - >/dev/null
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: $3.$1}
spec:
  group: $1
  scope: Namespaced
  names: {kind: $2, plural: $3}
  versions:
    - name: v1
      served: true
      storage: true
      subresources: {status: {}}
      schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}
Y
}
crd keycloak.ogen.krateo.io KeycloakClient keycloakclients
crd keycloak.ogen.krateo.io KeycloakClientFlowBinding keycloakclientflowbindings
# the membership kind, with the fields the chart asks for before it writes one
cat <<'Y' | K apply -f - >/dev/null
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: groupmemberships.identity.krateo.io}
spec:
  group: identity.krateo.io
  scope: Namespaced
  names: {kind: GroupMembership, plural: groupmemberships}
  versions:
    - name: v1alpha1
      served: true
      storage: true
      schema: {openAPIV3Schema: {type: object, properties: {spec: {type: object, properties: {username: {type: string}, group: {type: string}, expectedUserId: {type: string}}}}}}
Y
H template crd "$work/profile-crd" | K apply -f - >/dev/null
K wait --for=condition=Established crd --all --timeout=60s >/dev/null
H template child-platform-profile "$work/profile" -s templates/profile.yaml --set childKrateo.platformStatus.enabled=false \
  --set childKrateo.ssoFederation.chart.version=0.5.4 --set-string childKrateo.openstack.version=0.3.83 | K apply -f - >/dev/null
K -n krateo-system create configmap selfservice-platform \
  --from-literal=ingress-domain=cmp.example.test --from-literal=os-interface=internal --from-literal=underlay-mtu=1460 --from-literal=cluster-issuer=issuer \
  --from-literal=openstack-sso-tenants=acme.dev --from-literal=openstack-console-requires-acr=gold \
  --from-literal=parent-sso-enabled=true --from-literal=parent-sso-step-up=true --from-literal=parent-sso-step-up-flow-alias=krateo-portal-stepup-levels \
  --from-literal=parent-sso-issuer=https://keycloak.cmp.example.test/realms/krateo --from-literal=parent-sso-realm=krateo \
  --from-literal=parent-sso-client-configuration=keycloak-admin --from-literal=parent-sso-group-configuration=keycloak-admin-groups \
  --from-literal=parent-sso-hook-url=https://keycloak-admin.cmp.example.test --from-literal=parent-sso-hook-realm=krateo-hook \
  --from-literal=parent-sso-hook-client-id=identity-lifecycle --from-literal=parent-sso-hook-secret=identity-lifecycle-idp \
  --from-literal=parent-sso-hook-secret-key=clientSecret \
  --from-literal=postgres-image="example.test/postgresql:17.0@sha256:$(printf '0%.0s' {1..64})" >/dev/null

# one render of the selfservice chart, against the live objects (`helm template` does not ask the server which kinds it serves, so they are named); `pick <Kind> <name>` takes one document out of it
render() { H template dev "$work/chart" -n "$ns" --dry-run=server --api-versions keycloak.ogen.krateo.io/v1/KeycloakClient \
    --api-versions keycloak.ogen.krateo.io/v1/KeycloakClientFlowBinding --set instanceName=dev --set childAdmin.username=a --set "childKrateo.openstackSso.enabled=${1:-true}" >"$work/render.yaml"; }
pick() { python3 -I -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind") == sys.argv[2] and d["metadata"]["name"] == sys.argv[3]]
print(yaml.safe_dump_all(docs), end="") if docs else None' "$work/render.yaml" "$1" "$2"; }
apply_one() { pick "$1" "$2" >"$work/one.yaml"; [ -s "$work/one.yaml" ] || die "the render has no $1 $2"; K apply -f "$work/one.yaml" >/dev/null; }
render_state() { render; apply_one ConfigMap "$cm"; }
strings() { K -n krateo-system get configmap "$cm" -o jsonpath='{.data.found}|{.data.written}|{.data.confirmed}'; }
generation() { K -n "$ns" get keycloakclients "$client" -o jsonpath='{.metadata.generation}'; }
provider_ready() { # provider_ready <observedGeneration> <True|False>
  K -n "$ns" patch keycloakclients "$client" --subresource=status --type=merge -p "{\"status\":{\"observedGeneration\":$1,\"conditions\":[{\"type\":\"Ready\",\"status\":\"$2\"}]}}" >/dev/null
}

# the check: its chart installed with the program off and the CronJob suspended; each call of `check` is one Job made from the CronJob
H install gw "$work/gate-writer" -n "$gw" --create-namespace --set check.enabled=true --set check.suspend=true --set check.image.repository=mirror.gcr.io/alpine/k8s >/dev/null
K -n krateo-blueprint-records create configmap blueprint-record-openstack --from-literal=approved.digest=sha256:x --from-literal=approved.gate= \
  --from-literal='approved.console={"clientId":"keystone","requiresAcr":"urn:krateo:loa:2"}' >/dev/null
n=0
check() { # sets `state` (the console line's state, empty when there is no line) and `counts` (consoleNotOk,consoleNotConfirmed) of the record openstack; `all` has every console line as record=state
  n=$((n+1)); K -n "$gw" create job --from=cronjob/gate-check "run-$n" >/dev/null
  for _ in $(seq 1 90); do [ -n "$(K -n "$gw" get job "run-$n" -o jsonpath='{.status.succeeded}{.status.failed}')" ] && break; sleep 2; done
  K -n "$gw" logs "job/run-$n" >"$work/check.log"
  grep -q '"krateo.gate.run"' "$work/check.log" || die "run $n printed no run line: $(head -c 600 "$work/check.log")"
  state="$(jq -r 'select(.event? == "krateo.gate.console" and .record == "openstack") | .state' <"$work/check.log")"
  all="$(jq -r 'select(.event? == "krateo.gate.console") | "\(.record // "-")=\(.state)"' <"$work/check.log" | sort | tr '\n' ' ')"
  counts="$(jq -r 'select(.event? == "krateo.gate.run") | "\(.consoleNotOk),\(.consoleNotConfirmed)"' <"$work/check.log")"
}
expect() { check; eq "$1: the object" "$(strings)" "$2"; eq "$1: the check" "$state" "$3"; eq "$1: not ok, not confirmed" "$counts" "$4"; }

# 1 the first render: the client does not exist yet
render_state
expect "no client yet" "none||" clientMissing 1,0
# 2 the client the chart renders, created; the provider has said nothing
apply_one KeycloakClient "$client"
eq "the rendered client carries the label the state is found by" "$(K -n "$ns" get keycloakclients "$client" -o jsonpath='{.metadata.labels.krateo\.io/console-client}')" keystone
eq "the report names its blueprint and its console" "$(K -n krateo-system get configmap "$cm" -o jsonpath='{.data.blueprint}/{.data.console}')" openstack/keystone
render_state
expect "marked, no status" "yes|gold|not confirmed" notConfirmed 0,1
provider_ready "$(generation)" False; render_state
expect "marked, Ready False" "yes|gold|not confirmed" notConfirmed 0,1
# 3 ready, but the customer has not been rendered again: the object is the older one and must not read as done
provider_ready "$(generation)" True
expect "ready, not rendered again" "yes|gold|not confirmed" notConfirmed 0,1
render_state
expect "ready and rendered" "yes|gold|gold" notVerified 0,0
# a client that still carries the label's former value is found too
K -n "$ns" label keycloakclients "$client" krateo.io/console-client=horizon --overwrite >/dev/null; render_state
expect "the label's former value" "yes|gold|gold" notVerified 0,0
apply_one KeycloakClient "$client"
# another blueprint's approved mark for a console of the same name: this customer's report is not its report
K -n krateo-blueprint-records create configmap blueprint-record-web --from-literal=approved.digest=sha256:x --from-literal=approved.gate= \
  --from-literal='approved.console={"clientId":"keystone","requiresAcr":"urn:krateo:loa:2"}' >/dev/null
check; eq "a report counts for its own blueprint only" "$all" "openstack=notVerified web=unknownConsole "
K -n krateo-blueprint-records delete configmap blueprint-record-web >/dev/null
# and a report of another blueprint alone says nothing about openstack
K -n krateo-system patch configmap "$cm" --type=merge -p '{"data":{"blueprint":"web"}}' >/dev/null
check; eq "another blueprint's report does not count for openstack" "$all" "openstack=unknownConsole "
# a report without the two names, as an earlier version wrote it
K -n krateo-system patch configmap "$cm" --type=json -p '[{"op":"remove","path":"/data/blueprint"},{"op":"remove","path":"/data/console"}]' >/dev/null
check; eq "a report without the names is out of date and never ok" "$all" "-=reportOutdated openstack=unknownConsole "; eq "a report without the names: not ok, not confirmed" "$counts" 0,1
render_state; check; eq "the next render puts it right" "$all" "openstack=notVerified "
# 4 the live client changes (a new generation the provider has not observed)
old="$(generation)"
K -n "$ns" patch keycloakclients "$client" --type=merge -p '{"spec":{"attributes":{"minimum.acr.value":"silver"}}}' >/dev/null
[ "$(generation)" -gt "$old" ] || die "the change made no new generation"
# the object says what the last render saw
expect "changed on the live object, not rendered again (as of the last render)" "yes|gold|gold" notVerified 0,0
render_state
expect "rendered with a status of the older generation" "yes|silver|not confirmed" levelDiffers 1,0
# 5 the object with a value missing, then missing as a whole
K -n krateo-system patch configmap "$cm" --type=json -p '[{"op":"remove","path":"/data/found"}]' >/dev/null
check; eq "a value missing from the object is unreadable, never ok" "$state" unreadable; eq "a value missing: not ok, not confirmed" "$counts" 0,1
K -n krateo-system delete configmap "$cm" >/dev/null
check; eq "no report is unknownConsole, never ok" "$state" unknownConsole
# 5b the reports in a namespace of their own: the chart creates it, the platform key points the reports at it, then the check follows
K -n krateo-system patch configmap selfservice-platform --type=merge -p "{\"data\":{\"console-reports-namespace\":\"$reports\"}}" >/dev/null
if (render) 2>"$work/missing.txt"; then die "the render went on without the namespace of the reports"; fi
grep -q "console-reports-namespace names a namespace that does not exist; create it with gate-writer consoleReports.create first" "$work/missing.txt" && echo "PASS: the key before the namespace: the render says what to do first" || die "stopped for another reason: $(tail -c 600 "$work/missing.txt")"
H upgrade gw "$work/gate-writer" -n "$gw" --reuse-values --set consoleReports.create=true >/dev/null
eq "the namespace of the reports exists and is kept" "$(K get namespace "$reports" -o jsonpath='{.metadata.annotations.helm\.sh/resource-policy}')" keep
# the live client is at the approved level and confirmed again
K -n "$ns" patch keycloakclients "$client" --type=merge -p '{"spec":{"attributes":{"minimum.acr.value":"gold"}}}' >/dev/null; provider_ready "$(generation)" True
render_state
eq "the report is in the new namespace" "$(K -n "$reports" get configmap "$cm" -o jsonpath='{.data.blueprint}/{.data.console}/{.data.found}/{.data.confirmed}')" openstack/keystone/yes/gold
eq "and not in the old one" "$(K -n krateo-system get configmap "$cm" --ignore-not-found -o name)" ""
check; eq "the check still looks at the old namespace: never ok" "$state" unknownConsole
H upgrade gw "$work/gate-writer" -n "$gw" --reuse-values --set check.consoleNamespace="$reports" >/dev/null
check; eq "the check reads the reports in the new namespace, and nothing vouches for them yet" "$state" notVerified
# the rule for who may write a report; a report from before the rule stays notVerified, one written a minute after it is ok
writer=system:serviceaccount:krateo-system:selfservicekrateoes-v0-2-175
K create clusterrole test-writer --verb=get,list,create,update,patch,delete --resource=configmaps >/dev/null
K create clusterrolebinding test-writer --clusterrole=test-writer --serviceaccount=krateo-system:selfservicekrateoes-v0-2-175 >/dev/null
H upgrade gw "$work/gate-writer" -n "$gw" --reuse-values \
  --set-json 'consoleReports.writers=[{"blueprint":"openstack","consoles":["keystone"],"namespace":"krateo-system","plural":"selfservicekrateoes"}]' >/dev/null
check; eq "a report from before the rule is not verified" "$state" notVerified
sleep 65
K -n "$reports" delete configmap "$cm" >/dev/null; pick ConfigMap "$cm" >"$work/one.yaml"
K apply -f "$work/one.yaml" >"$work/refused.txt" 2>&1 && die "an account that is not listed wrote a report" || true
grep -q 'only the controllers listed in the gate-writer chart' "$work/refused.txt" && echo "PASS: an account that is not listed is refused with the sentence of the rule" || die "refused for another reason: $(cat "$work/refused.txt")"
K --as "$writer" apply -f "$work/one.yaml" >/dev/null
check; eq "written by the listed controller under the rule: ok" "$state" ok
K delete validatingadmissionpolicybinding krateo-console-reports-writers >/dev/null
check; eq "the rule's binding is gone: not verified, never ok" "$state" notVerified
# 6 no OpenStack sign-in. A customer the platform key openstack-sso-tenants lists says so: its console is unused, which is not a report that is missing
render false; apply_one ConfigMap "$cm"
eq "listed, sign-in off: the report says unused" "$(K -n "$reports" get configmap "$cm" -o jsonpath='{.data.blueprint}/{.data.console}/{.data.clientId}|{.data.found}|{.data.written}|{.data.confirmed}')" "openstack/keystone/|unused||"
check; eq "listed, sign-in off: the check says unused, never ok" "$state" unused; eq "listed, sign-in off: no fault" "$counts" 0,0
# a customer that is not listed: no object is rendered
K -n krateo-system patch configmap selfservice-platform --type=merge -p '{"data":{"openstack-sso-tenants":"other.one"}}' >/dev/null
render false
[ -z "$(pick ConfigMap "$cm")" ] && echo "PASS: no console-state object for a customer that is not listed and has no OpenStack sign-in" || die "an object is rendered for a customer that is not listed and has no OpenStack sign-in"
# 7 the rights the check ran with
sa="system:serviceaccount:$gw:gate-check"
eq "the check may read the console reports" "$(K auth can-i list configmaps -n "$reports" --as "$sa" || true)" yes
for v in "list configmaps -n krateo-system" "get configmaps -n krateo-system" "create configmaps -n $reports" "update configmaps -n $reports" "create configmaps -n krateo-system" "update configmaps -n krateo-system" "get secrets -n krateo-system" "get keycloakclients.keycloak.ogen.krateo.io -n $ns" "list configmaps -n $ns"; do
  # shellcheck disable=SC2086
  eq "the check may not $v" "$(K auth can-i $v --as "$sa" || true)" no
done
# a planted failing expectation: with PLANT=1 the script must end red
[ "${PLANT:-}" != 1 ] || eq "planted control" one two
echo "ALL PASS"
