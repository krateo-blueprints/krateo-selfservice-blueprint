#!/usr/bin/env bash
# What a person is asked at the OpenStack console's sign-in when an approved blueprint version sets its level, with a real Keycloak, on a throw-away kind cluster created
# and deleted inside this script (docs/openstack-sso.md, docs/gate-writer.md). Run by .github/workflows/console-sign-in-kind.yaml.
#
# What is real: Keycloak with its operator and database; the published krateo-keycloak-realm chart with the sign-in flow with levels; the published keycloak-config-kog, whose
# controllers write into Keycloak; this chart's own templates/parent-sso.yaml, installed with helm, so that its lookups, its order of steps and its deletions are the ones a
# customer gets. hack/console-sign-in.py signs two made-up people in over HTTP: one with a code app and one without.
# What is a stand-in: the ConfigMap blueprint-console-levels is written here in the name of the gate writer's account, under the gate-writer chart's own rule for it
# (hack/kind-console-levels.sh proves who writes it and when); only the sign-in's template of the
# chart is installed, by helm and not by the composition controller; the membership kind has no controller. Keystone and Horizon do not run: that they refuse a token below the
# level is proven in the child-sso-federation repository. This script ends at the token Keycloak issues for the console's client.
# Every password and code is generated here and stays in this cluster; none is printed.
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
postgres="${POSTGRES_IMAGE:-mirror.gcr.io/library/postgres:17-alpine@sha256:84962f84a57fd2e6333de040999ad81cb6497e10bbf428579955fec06c5db325}"
oasgen="${OASGEN_VERSION:-1.18.0}"; authn="${AUTHN_VERSION:-0.89.0}"; snowplow="${SNOWPLOW_VERSION:-1.12.96}"; eso="${ESO_VERSION:-2.15.0}"
keycloak="${KC_CHART_VERSION:-0.12.0}"; kog="${KOG_VERSION:-0.36.0}"; realm="${REALM_CHART_VERSION:-0.36.0}"
cluster="consignin-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"; out="${KEEP_OUT:-$work/out}"; mkdir -p "$out"
export HELM_CONFIG_HOME="$work/helm/config" HELM_CACHE_HOME="$work/helm/cache" HELM_DATA_HOME="$work/helm/data"
sys=krateo-system; kns=keycloak-system; ns=tenant-acme; client=child-acme.dev-os; flow=krateo-portal-stepup-levels; levels=blueprint-console-levels
public=https://keycloak.example.com; svc="http://keycloak-service.$kns.svc.cluster.local:8080"; port=18080; pf=""
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "PASS $*"; }
bad() { fail=$((fail+1)); echo "FAIL $*"; }
step() { printf '\n== %s (%s)\n' "$*" "$(date -u +%H:%M:%S)"; }
# the objects' conditions and the controllers' last lines; no object with a credential is read
diag() {
  K get pods -A 2>&1 | grep -v ' Running \| Completed ' | head -20
  K get keycloakclients.keycloak.ogen.krateo.io,keycloakclientflowbindings.keycloak.ogen.krateo.io,keycloakrealms.keycloak.ogen.krateo.io,keycloakusers.keycloak.ogen.krateo.io -A -o json 2>/dev/null \
    | jq -c '.items[] | {k: .kind, n: .metadata.name, gen: .metadata.generation, seen: .status.observedGeneration, gone: .metadata.deletionTimestamp, c: [.status.conditions[]? | {type, status, m: ((.message // "")[0:300])}]}' | head -20
}
row() { local t="$1"; shift; if "$@" > "$out/last.txt" 2>&1; then ok "$t"; else bad "$t"; tail -6 "$out/last.txt" | cut -c1-500 | sed 's/^/     /'; diag 2>&1 | sed 's/^/     /'; fi; }
die() { echo "FAIL (setup) $*"; [ -s "$kc" ] && diag; echo "== END pass=$pass fail=$((fail+1)) STOPPED"; exit 1; }
cleanup() { [ -n "$pf" ] && kill "$pf" 2>/dev/null; kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1; rm -rf "$work"; }
trap cleanup EXIT
poll() { local end=$((SECONDS + $1)); shift; until "$@" >/dev/null 2>&1; do [ "$SECONDS" -lt "$end" ] || { "$@"; return 1; }; sleep 3; done; }
inst() { local r="$1" c="$2" v="$3"; shift 3; H install "$r" "$c" --version "$v" "$@" > "$out/helm-$r.txt" 2>&1 || { tail -5 "$out/helm-$r.txt"; die "install $r $v"; }; echo "$r $v"; }

step "cluster, Keycloak"
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 180s >/dev/null 2>&1 || die kind
for n in $sys $kns $ns; do K create namespace "$n" >/dev/null || die "namespace $n"; done
P=oci://ghcr.io/krateo-platformops/charts; B=oci://ghcr.io/krateo-blueprints/charts
inst external-secrets oci://ghcr.io/external-secrets/charts/external-secrets "$eso" -n external-secrets --create-namespace --set installCRDs=true --wait --timeout 8m
openssl rand -hex 16 | tr -d '\n' | K -n $kns create secret generic keycloak-db --from-literal=username=keycloak --from-file=password=/dev/stdin >/dev/null || die "database account"
cat <<Y | K -n $kns apply -f - >/dev/null || die database
apiVersion: apps/v1
kind: Deployment
metadata: {name: keycloak-postgres}
spec:
  selector: {matchLabels: {app: keycloak-postgres}}
  template:
    metadata: {labels: {app: keycloak-postgres}}
    spec:
      securityContext: {runAsNonRoot: true, runAsUser: 70, runAsGroup: 70, fsGroup: 70, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: postgres
          image: $postgres
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          env:
            - {name: POSTGRES_USER, value: keycloak}
            - {name: POSTGRES_DB, value: keycloak}
            - {name: POSTGRES_PASSWORD, valueFrom: {secretKeyRef: {name: keycloak-db, key: password}}}
            - {name: PGDATA, value: /var/lib/postgresql/data/pgdata}
          ports: [{containerPort: 5432}]
          volumeMounts: [{name: data, mountPath: /var/lib/postgresql/data}, {name: run, mountPath: /var/run/postgresql}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: data, emptyDir: {}}, {name: run, emptyDir: {}}, {name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: keycloak-postgres}
spec: {selector: {app: keycloak-postgres}, ports: [{port: 5432}]}
Y
K -n $kns rollout status deploy/keycloak-postgres --timeout=300s >/dev/null || die database
inst keycloak-operator $B/keycloak-operator "$keycloak" -n $kns --set watchNamespaces=$kns --set startupProbe.failureThreshold=60
K -n $kns rollout status deploy/keycloak-operator --timeout=600s >/dev/null || die "Keycloak's operator"
inst keycloak $B/keycloak "$keycloak" -n $kns --set keycloak.hostname=$public --set keycloak.ingress.enabled=false \
  --set-json 'keycloak.additionalOptions=[{"name":"hostname-backchannel-dynamic","value":"true"}]' \
  --set db.provider=external --set db.host=keycloak-postgres --set db.secret.create=false --set db.secret.name=keycloak-db
poll 1200 K -n $kns wait --for=condition=Ready keycloaks.k8s.keycloak.org/keycloak --timeout=5s || die "Keycloak is not Ready"
K -n $kns get pod keycloak-0 -o jsonpath='{.spec.containers[0].image}{"\n"}'

step "the provider that writes into Keycloak"
openssl genrsa 2048 2>/dev/null | K -n $sys create secret generic authn-jwt-signing-key --from-file=private.pem=/dev/stdin >/dev/null || die "signing key"
inst authn-crds $P/authn-crds "$authn" -n $sys --wait
inst authn $P/authn "$authn" -n $sys
inst snowplow-crds $P/snowplow-crds "$snowplow" -n $sys --wait
inst snowplow $P/snowplow "$snowplow" -n $sys --set service.type=ClusterIP --set resources.limits.cpu=2 --set resources.limits.memory=2Gi --set resources.requests.cpu=250m --set resources.requests.memory=512Mi
cat > "$work/oasgen.yaml" <<Y
rdc:
  env: {URL_SNOWPLOW: "http://snowplow.$sys.svc.cluster.local:8081", URL_AUTHN: "http://authn.$sys.svc.cluster.local:8082"}
  volumes: [{name: authn-token, projected: {sources: [{serviceAccountToken: {audience: authn, expirationSeconds: 3600, path: token}}]}}]
  volumeMounts: [{name: authn-token, mountPath: /var/run/secrets/krateo.io/serviceaccount, readOnly: true}]
Y
inst oasgen-provider-crds $P/oasgen-provider-crds "$oasgen" -n $sys --wait
inst oasgen-provider $P/oasgen-provider "$oasgen" -n $sys -f "$work/oasgen.yaml" --wait --timeout 10m
# the provider accepts its kinds in its own namespace only, unless a setting opens more: here, as on a platform, the access requests' and the customers', known by the label that tenant-onboarding gives them
K label namespace $ns krateo.io/tenant=true >/dev/null || die "the customer's namespace"
inst keycloak-config-kog $B/keycloak-config-kog "$kog" -n $sys --set-json 'admission.namespaceSelector={"matchLabels":{"krateo.io/tenant":"true"}}' --set-json 'admission.allowedNamespaces=["krateo-access-requests"]' --set keycloak.baseUrl=$svc --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=$kns
poll 600 K -n $sys get secret keycloak-admin-token -o name || die "the provider has no account at Keycloak"
poll 900 K -n $sys wait --for=condition=Ready restdefinitions --all --timeout=5s || die "the provider's kinds are not Ready"

step "the realm, its flow with levels, two people"
cat > "$work/realm.yaml" <<Y
realm: {name: krateo, attributes: {acr.loa.map: '{"silver":1,"gold":2}'}}
configuration: {name: keycloak-admin}
emailActionsClient: {enabled: false}
oidcConfig: {enabled: false}
parentClient: {redirectUris: ["https://portal.example.com/auth?kind=oidc"]}
stepUpLadder: {enabled: true, realmFlow: true}
Y
inst realm $B/krateo-keycloak-realm "$realm" -n $sys -f "$work/realm.yaml"
kinds=""; for k in realms clients authenticationflows authenticationexecutions realmflowbindings clientflowbindings requiredactions groups; do kinds="$kinds${kinds:+,}keycloak$k.keycloak.ogen.krateo.io"; done
realm_ready() { K -n $sys get "$kinds" -l app.kubernetes.io/instance=realm -o json > "$work/realm.json" && jq -e '(.items | length) > 10 and all(.items[]; any(.status.conditions[]?; .type == "Ready" and .status == "True"))' "$work/realm.json"; }
poll 900 realm_ready || die "the realm is not Ready"
seed="$(openssl rand -hex 20)"
{ for u in with-app without-app; do printf '%s-password=%s\n' "$u" "$(openssl rand -hex 16)"; done; printf 'otp-seed=%s\notp-secret-data={"value":"%s"}\n' "$seed" "$seed"; } \
  | K -n $sys create secret generic console-people --from-env-file=/dev/stdin >/dev/null || die "the people's credentials"
unset seed
person() { # <name> [app]
  cat <<Y
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUser
metadata: {name: $1, namespace: $sys}
spec:
  configurationRef: {name: keycloak-admin, namespace: $sys}
  realm: krateo
  username: $1
  enabled: true
  emailVerified: true
  firstName: Console
  lastName: Test
  email: $1@example.test
  requiredActions: []
  credentials:
    - {type: password, temporary: false, valueSecretRef: {name: console-people, key: $1-password}}
Y
  [ -z "${2:-}" ] || cat <<Y
    - type: otp
      userLabel: app
      credentialData: '{"subType":"totp","digits":6,"period":30,"algorithm":"HmacSHA1"}'
      secretDataSecretRef: {name: console-people, key: otp-secret-data}
Y
}
person with-app app | K apply -f - >/dev/null && person without-app | K apply -f - >/dev/null || die people
poll 300 K -n $sys wait --for=condition=Ready keycloakusers.keycloak.ogen.krateo.io/with-app keycloakusers.keycloak.ogen.krateo.io/without-app --timeout=5s || die "the people are not Ready"
( trap 'kill "$c" 2>/dev/null; exit' TERM; while :; do kubectl --kubeconfig "$kc" -n $kns port-forward svc/keycloak-service $port:8080 >/dev/null 2>&1 & c=$!; wait "$c"; sleep 1; done ) & pf=$!
poll 60 curl -fsS "http://127.0.0.1:$port/realms/krateo/.well-known/openid-configuration" || die "Keycloak does not answer"

step "the customer's sign-in, from this chart"
K annotate namespace $ns krateo.io/tenant-account-id=00000000-0000-0000-0000-000000000001 krateo.io/tenant-account-issuer=$public/realms/krateo >/dev/null
cat <<'Y' | K apply -f - >/dev/null || die "the membership kind"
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
      schema: {openAPIV3Schema: {type: object, properties: {spec: {type: object, x-kubernetes-preserve-unknown-fields: true, properties: {username: {type: string}, group: {type: string}, expectedUserId: {type: string}}}}}}
Y
for c in chart child-platform-profile child-platform-profile-crd; do cp -R "$root/$c" "$work/$c"; sed "s/CHART_VERSION/0.0.0-ci/g" "$root/$c/Chart.yaml" > "$work/$c/Chart.yaml"; done
find "$work/chart/templates" -type f ! -name '_*.tpl' ! -name parent-sso.yaml -delete
H template crd "$work/child-platform-profile-crd" | K apply -f - >/dev/null || die "the profile's kind"
K wait --for=condition=Established crd/groupmemberships.identity.krateo.io --timeout=60s >/dev/null
poll 60 sh -c "helm template child-platform-profile '$work/child-platform-profile' -s templates/profile.yaml --set childKrateo.platformStatus.enabled=false --set childKrateo.ssoFederation.chart.version=0.5.9 \
  --set-string childKrateo.openstack.version=0.3.83 | kubectl --kubeconfig '$kc' apply -f -" || die profile
K -n $sys create configmap selfservice-platform \
  --from-literal=ingress-domain=cmp.example.test --from-literal=os-interface=internal --from-literal=underlay-mtu=1460 --from-literal=cluster-issuer=issuer \
  --from-literal=openstack-sso-tenants=acme.dev --from-literal=parent-sso-enabled=true --from-literal=parent-sso-step-up=true --from-literal=parent-sso-step-up-flow-alias=$flow \
  --from-literal=parent-sso-issuer=$public/realms/krateo --from-literal=parent-sso-realm=krateo --from-literal=parent-sso-client-configuration=keycloak-admin \
  --from-literal=parent-sso-group-configuration=keycloak-admin --from-literal=parent-sso-hook-url=$svc --from-literal=parent-sso-hook-realm=krateo \
  --from-literal=parent-sso-hook-client-id=identity-lifecycle --from-literal=parent-sso-hook-secret=identity-lifecycle-idp --from-literal=parent-sso-hook-secret-key=clientSecret \
  --from-literal=postgres-image="example.test/postgresql:17.0@sha256:$(printf '0%.0s' {1..64})" >/dev/null || die "the platform's keys"
platform() { K -n $sys patch configmap selfservice-platform --type=merge -p "{\"data\":{\"$1\":\"$2\"}}" >/dev/null || die "platform key $1"; }
# the rule that keeps everybody else from the levels, as the gate-writer chart renders it: without it the chart uses no approved level
cp -R "$root/gate-writer" "$work/gate-writer"; sed "s/CHART_VERSION/0.0.0-ci/g" "$root/gate-writer/Chart.yaml" > "$work/gate-writer/Chart.yaml"
H template gw "$work/gate-writer" -n gw -s templates/console-levels.yaml --set enabled=true --set consoleLevels.enabled=true > "$work/rule.yaml" || die "the rule for the levels"
writer=system:serviceaccount:gw:gate-writer
K create clusterrole levels-writer --verb=get,create,update,patch --resource=configmaps >/dev/null && K create clusterrolebinding levels-writer --clusterrole=levels-writer --serviceaccount=gw:gate-writer >/dev/null || die "the writer's right"
rule() { K apply -f "$work/rule.yaml" >/dev/null; }
approved() { # <applies> <mark>: what the gate writer would say about the approved version of the OpenStack blueprint
  K -n $sys create configmap $levels --dry-run=client -o json --from-literal=openstack="{\"clientId\":\"keystone\",\"mark\":\"$2\",\"version\":\"1.4.0\",\"digest\":\"sha256:d\",\"applies\":\"$1\",\"enforced\":\"pending\",\"why\":\"open\",\"checkedAt\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}" \
    | K --as "$writer" apply -f - >/dev/null || die "the levels"
}
render() { H upgrade --install dev "$work/chart" -n $ns --set instanceName=dev --set childAdmin.username=a --set childKrateo.openstackSso.enabled=true > "$out/render.txt" 2>&1; }
settled() { # the provider has written both of the customer's clients, and no binding is on its way out
  K -n $ns get keycloakclients.keycloak.ogen.krateo.io,keycloakclientflowbindings.keycloak.ogen.krateo.io -o json > "$work/objects.json" \
    && jq -e '([.items[] | select(.kind == "KeycloakClient")] | length) == 2 and all(.items[]; .metadata.deletionTimestamp == null and any(.status.conditions[]?; .type == "Ready" and .status == "True") and (.kind != "KeycloakClient" or (.status.observedGeneration // 0) >= .metadata.generation))' "$work/objects.json"; }
py() { KUBECONFIG="$kc" KC_URL="http://127.0.0.1:$port" REALM=krateo NS=$sys CONSOLE_NS=$ns CONSOLE=$client PORTAL=krateo-portal PORTAL_REDIRECT='https://portal.example.com/auth?kind=oidc' WORK="$work" \
  python3 -I -u "$root/hack/console-sign-in.py" "$@"; }
holds() { [ "$(py state)" = "$1" ] || { echo "Keycloak holds: $(py state)"; return 1; }; }       # what Keycloak itself says about the console's client
declared() { K -n $ns get keycloakclients.keycloak.ogen.krateo.io $client -o json | jq -r '.spec.attributes["minimum.acr.value"] // "-"'; }
bound() { K -n $ns get keycloakclientflowbindings.keycloak.ogen.krateo.io $client-stepup -o name; }
reach() { # <what Keycloak must hold>: render until it does, as the controller does; at most six times
  local i; for i in 1 2 3 4 5 6; do render || { tail -3 "$out/render.txt"; return 1; }; poll 180 settled || return 1; poll 30 holds "$1" && { echo "after $i renders"; return 0; }; done; return 1; }
people() { # <off|on|short>: the questions both people are asked
  py rows "$1" > "$out/rows.txt" 2>&1; local rc=$?; grep -E '^(PASS|FAIL|INFO)' "$out/rows.txt"
  pass=$((pass + $(grep -c '^PASS' "$out/rows.txt"))); fail=$((fail + $(grep -c '^FAIL' "$out/rows.txt")))
  [ "$rc" -le 1 ] && grep -q '^== rows done' "$out/rows.txt" || { bad "the sign-ins ($1) did not run to their end"; tail -3 "$out/rows.txt"; }
}
none="minimum=- flow=-"; both="minimum=gold flow=$flow"

step "1 no approved level: the password is enough"
row "the customer's clients are in Keycloak, the console's without a level" reach "$none"
[ "$fail" -eq 0 ] || die "the customer's sign-in does not stand: nothing below would say anything about a level"
people off
# the questions of step 2, asked now: they must find the difference, or they prove nothing there
py rows on > "$out/planted.txt" 2>&1
for l in person-without-app fewer-asked portal-session; do row "planted: without a level the row $l is red" grep -q "^FAIL $l:" "$out/planted.txt"; done

step "2 a version is approved that names the level"
approved yes gold
row "without the rule for the levels: a render" render; poll 180 settled
row "and nothing changes in Keycloak" holds "$none"
rule || die "the rule for the levels"; sleep 2; approved yes gold
render || { tail -3 "$out/render.txt"; bad "the first render"; }
row "first the minimum level, not yet the flow" sh -c '[ "$1" = gold ] && [ -z "$2" ]' _ "$(declared)" "$(bound 2>/dev/null)"
poll 180 settled; row "Keycloak holds the minimum level alone" poll 60 holds "minimum=gold flow=-"
row "then the flow with levels" reach "$both"
people on

step "3 the approved level cannot be read: nothing changes"
K -n $sys delete configmap $levels >/dev/null
row "a render without it" render; poll 180 settled
row "Keycloak holds the same" holds "$both"
people short

step "4 the step-up is switched off too early"
approved yes gold; platform parent-sso-step-up false
stops() { ! render && grep -q "take the level away first" "$out/render.txt"; }
row "the render stops and says what to do" stops
row "Keycloak holds the same" holds "$both"
platform parent-sso-step-up true
row "set back, the customer is rendered again" render; poll 180 settled

step "5 a later version is approved that names no level"
approved yes none
render || { tail -3 "$out/render.txt"; bad "the first render"; }
row "first the flow goes, the minimum level is still declared" sh -c '[ "$1" = gold ]' _ "$(declared)"
row "then the minimum level" reach "$none"
people off

step "6 the level again, and the way back by the platform's settings"
approved yes gold
row "the level is in force again" reach "$both"
platform openstack-console-requires-acr ""
row "the platform key set to empty: a render" render; poll 180 settled
row "Keycloak holds the same" holds "$both"
approved no gold
row "approvals apply no more: the level goes" reach "$none"
people off
platform parent-sso-step-up false
row "now the step-up can be switched off" render
poll 180 settled; row "and the console's client stays as it was" holds "$none"

echo; echo "== END pass=$pass fail=$fail"; [ "$fail" -eq 0 ]
