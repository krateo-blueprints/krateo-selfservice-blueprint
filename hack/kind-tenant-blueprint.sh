#!/usr/bin/env bash
# Live test of the Tenant blueprint (tenant/, docs/tenant-blueprint.md) on a throw-away machine: kind, a real vcluster (loft chart 0.37.9) and inside it
# the published core-provider, Kyverno and tenant-onboarding of this checkout. Two teams; a blueprint given to one is created by its member and refused by
# the API server to the other's. No sign-in and no Secret is read but the vcluster's own kubeconfig: every person is a made-up name, used through
# impersonation, and sign-ins are written as placeholder session Secrets. Needs docker, kind, kubectl, helm, python3, curl. Run it on a disposable
# machine or in CI, never on a person's laptop. Every row prints PASS or FAIL; a failed row makes the script end red.
# Env: PLANT=1 grants the second team the first team's blueprint behind the Tenant's back before the refusal rows: the run must end red.
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
busybox="mirror.gcr.io/library/busybox:1.38.0@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5"
cpv="${CORE_PROVIDER_VERSION:-2.13.194}"; vcv=0.37.9; cluster=tenant-bp
work="$(mktemp -d)"; kc="$work/host.kubeconfig"; vkc="$work/inner.kubeconfig"; srv="$work/charts"; mkdir -p "$srv"
export HELM_CONFIG_HOME="$work/h/c" HELM_CACHE_HOME="$work/h/ca" HELM_DATA_HOME="$work/h/d"
httppid=""; pfpid=""
cleanup() { [ -n "$httppid" ] && kill "$httppid" 2>/dev/null; [ -n "$pfpid" ] && kill "$pfpid" 2>/dev/null; kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
pass=0; fail=0; T0=$(date +%s)
# The list of rows is this script's own text: every line that makes a row must have made one by the end. Lines marked "(helper)" only serve other lines.
row_helpers=" ok bad refused allowed formok formrefused "
declare -A rows_seen=()
mark() { local i=1; while [[ "$row_helpers" == *" ${FUNCNAME[i]:-main} "* ]]; do i=$((i+1)); done; rows_seen[${BASH_LINENO[i-1]}]=1; }  # (helper)
row_lines() { grep -nE '(^|&& |\|\| |then |\) |; |\| )(ok "|(refused|allowed|formok|formrefused) ")' "$1" | grep -vE '# \(helper\)$|^[0-9]+: *#' | cut -d: -f1; }  # (helper)
rows_missing() { local n; row_lines "$1" | while read -r n; do [ -n "${rows_seen[$n]:-}" ] || echo "$n: $(sed -n "${n}p" "$1" | cut -c1-150)"; done; }  # (helper)
rows_check() { # every row ran, and the check itself sees a row that did not
  local first missing n; n="$(row_lines "$1" | wc -l | tr -d ' ')"; first="$(row_lines "$1" | head -1)"; missing="$(rows_missing "$1")"
  echo "rows: $((pass+fail)) made, by $n row lines of this script"
  [ -z "$missing" ] || { fail=$((fail+1)); echo "FAIL rows that never ran:"; echo "$missing"; }
  unset "rows_seen[${first:-0}]"; [ -n "$first" ] && [ -n "$(rows_missing "$1")" ] || { fail=$((fail+1)); echo "FAIL the row check does not see a missing row"; }
}
ok()   { mark; pass=$((pass+1)); echo "PASS [$(( $(date +%s)-T0 ))s] $*"; }  # (helper)
bad()  { mark; fail=$((fail+1)); echo "FAIL [$(( $(date +%s)-T0 ))s] $*"; }  # (helper)
diag() { # why something did not become ready: Kyverno inside the vcluster, what it became on the host, the node's room, the syncer
  echo "--- inside the vcluster: pods"; K get pods -A -o wide 2>&1 | cut -c1-220
  echo "--- inside: events of kyverno"; K -n kyverno get events --sort-by=.lastTimestamp 2>&1 | tail -30 | cut -c1-320
  for p in $(K -n kyverno get pods -o name 2>/dev/null); do echo "--- log $p"; K -n kyverno logs "$p" --all-containers --tail=15 2>&1 | cut -c1-320; done
  echo "--- inside: other events"; K get events -A --field-selector=type=Warning --sort-by=.lastTimestamp 2>&1 | tail -15 | cut -c1-320
  echo "--- host: synced pods, quotas, warnings"; HK -n child get pods -o wide 2>&1 | cut -c1-220; HK -n child get resourcequota,limitrange 2>&1
  HK -n child get events --sort-by=.lastTimestamp 2>&1 | grep -E 'Warning|Failed|Pull' | tail -25 | cut -c1-320
  echo "--- node: allocatable, requested, free"; HK describe nodes 2>&1 | sed -n '/^Allocatable/,/^System Info/p;/^Allocated resources/,/^Events/p'; nproc; free -m
  echo "--- vcluster syncer log"; HK -n child logs child-0 -c syncer --tail=40 2>&1 | cut -c1-320; }
die()  { echo "FAIL (setup) $*"; diag; exit 1; }
step() { echo; echo "== $* =="; }
poll() { local end=$((SECONDS + $1)); shift; while ! "$@" >/dev/null 2>&1; do [ "$SECONDS" -lt "$end" ] || return 1; sleep 3; done; }
H() { helm --kubeconfig "$kc" "$@"; }
HK() { kubectl --kubeconfig "$kc" "$@"; }
K() { kubectl --kubeconfig "$vkc" "$@"; }
VH() { helm --kubeconfig "$vkc" "$@"; }

step "cluster, vcluster $vcv, and inside it core-provider $cpv, Kyverno and tenant-onboarding"
# three nodes: each reports all the machine's CPUs, so the requests of everything here fit a small machine
printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes: [{role: control-plane}, {role: worker}, {role: worker}]\n' > "$work/kind.yaml"
kind create cluster --name "$cluster" --config "$work/kind.yaml" --kubeconfig "$kc" --image "$node_image" --wait 180s >/dev/null 2>&1 || die kind
H upgrade --install child vcluster --repo https://charts.loft.sh --version "$vcv" -n child --create-namespace --wait --timeout 8m >/dev/null || die vcluster
HK -n child get secret vc-child -o jsonpath='{.data.config}' | base64 -d | sed 's#server: .*#server: https://127.0.0.1:18443#' > "$vkc"
( while true; do kubectl --kubeconfig "$kc" -n child port-forward svc/child 18443:443 >/dev/null 2>&1; sleep 1; done ) & pfpid=$!
poll 120 K get namespace default || die "the vcluster does not answer"
VH upgrade --install core-provider-crds oci://ghcr.io/krateo-platformops/charts/core-provider-crds --version "$cpv" -n krateo-system --create-namespace --wait --timeout 5m >/dev/null || die core-provider-crds
VH upgrade --install core-provider oci://ghcr.io/krateo-platformops/charts/core-provider --version "$cpv" -n krateo-system --set cdcRBACPolicy.actions=Deny --wait --timeout 8m >/dev/null || die core-provider
# the images from ghcr.io; no cleanup controller (the onboarding policy does not use it)
VH upgrade --install kyverno kyverno --repo https://kyverno.github.io/kyverno --version 3.9.2 -n kyverno --create-namespace --set admissionController.replicas=1 \
  --set global.image.registry=ghcr.io --set cleanupController.enabled=false --wait --timeout 10m > "$work/kyverno.log" 2>&1 || { tail -5 "$work/kyverno.log"; die kyverno; }
echo "kyverno installed"
bash "$root/hack/wait-kyverno-ready.sh" kubectl --kubeconfig "$vkc" || die "kyverno does not serve"
TG="child:up.up:tenant"
mkchart() { cp -R "$1" "$2"; find "$2" -name Chart.yaml -exec sed -i 's/CHART_VERSION/0.0.1/g' {} +; rm -rf "$2/tests" "$2/hack"; }
mkchart "$root/tenant-onboarding" "$work/onb"
for _ in $(seq 1 12); do VH upgrade --install tenant-onboarding "$work/onb" -n krateo-system --set-json "tenantGroups=[\"$TG\"]" --wait --timeout 5m > "$work/onb.log" 2>&1 && break; sleep 10; done
poll 300 sh -c "[ \"\$(kubectl --kubeconfig $vkc get generatingpolicies.policies.kyverno.io krateo-tenant-onboarding -o jsonpath='{.status.conditionStatus.ready}')\" = true ]" && echo "tenant onboarding ready" || { tail -20 "$work/onb.log"; die "tenant-onboarding not ready"; }

step "blueprints: the Tenant of this checkout, three small ones for teams (webshop, notepad, scrap) and one that is not offered (ledger)"
small() { # <name> <template file content>
  local d="$work/src/$1"; mkdir -p "$d/templates"
  printf 'apiVersion: v2\nname: %s\ndescription: test blueprint\ntype: application\nversion: 0.0.1\n' "$1" > "$d/Chart.yaml"
  printf 'replicas: 1\n' > "$d/values.yaml"
  printf '{"$schema":"http://json-schema.org/draft-07/schema#","type":"object","properties":{"global":{"type":"object"},"replicas":{"type":"integer","default":1}}}\n' > "$d/values.schema.json"
  printf '%s\n' "$2" > "$d/templates/all.yaml"
  helm package "$d" -d "$srv" >/dev/null
}
small webshop "apiVersion: apps/v1
kind: Deployment
metadata: {name: {{ .Release.Name }}}
spec:
  replicas: {{ .Values.replicas }}
  selector: {matchLabels: {app: {{ .Release.Name }}}}
  template:
    metadata: {labels: {app: {{ .Release.Name }}}}
    spec:
      terminationGracePeriodSeconds: 0
      containers: [{name: c, image: \"$busybox\", command: [sleep, \"36000\"], resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {cpu: 50m, memory: 32Mi}}}]"
sed 's/^version: .*/version: 0.0.2/' "$work/src/webshop/Chart.yaml" > "$work/v2" && cp "$work/v2" "$work/src/webshop/Chart.yaml" && helm package "$work/src/webshop" -d "$srv" >/dev/null || die "webshop 0.0.2"
small notepad 'apiVersion: v1
kind: ConfigMap
metadata: {name: {{ .Release.Name }}-note}'
small scrap 'apiVersion: v1
kind: ConfigMap
metadata: {name: {{ .Release.Name }}-scrap}'
small ledger 'apiVersion: v1
kind: ConfigMap
metadata: {name: {{ .Release.Name }}-ledger}'
mkchart "$root/tenant" "$work/tenantchart"; helm package "$work/tenantchart" -d "$srv" >/dev/null
gw="$(docker network inspect kind -f '{{range .IPAM.Config}}{{.Gateway}} {{end}}' | tr ' ' '\n' | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -1)"; [ -n "$gw" ] || die "no gateway"
( cd "$srv" && exec python3 -m http.server 8099 --bind 0.0.0.0 </dev/null >"$work/http.log" 2>&1 ) & httppid=$!
poll 20 curl -fsI "http://$gw:8099/" || die "chart server"
K create namespace krateo-catalog >/dev/null || die "the catalogue namespace"
catns() { case "$1" in webshop|notepad|scrap) echo krateo-catalog;; *) echo krateo-system;; esac; }
for n in webshop notepad scrap ledger; do
  printf 'apiVersion: core.krateo.io/v1alpha1\nkind: CompositionDefinition\nmetadata: {name: %s, namespace: %s}\nspec:\n  chart: {url: "http://%s:8099/%s-0.0.1.tgz", version: 0.0.1}\n' "$n" "$(catns "$n")" "$gw" "$n" | K apply -f - >/dev/null || die "definition $n"
done
# the Tenant is registered with the chart's own definition; only the chart's address is this run's
sed -e "s#url: oci://.*#url: http://$gw:8099/tenant-0.0.1.tgz#" -e "s/CHART_VERSION/0.0.1/" "$root/tenant/compositiondefinition.yaml" | K apply -f - >/dev/null || die "definition tenant"
for n in tenant webshop notepad scrap ledger; do
  K -n "$(catns "$n")" wait compositiondefinitions.core.krateo.io "$n" --for=condition=Ready --timeout=600s >/dev/null || { K -n "$(catns "$n")" get compositiondefinitions.core.krateo.io "$n" -o yaml | tail -30; die "definition $n not Ready"; }
done
ok "the five definitions are Ready"

claim='["oidc","https://issuer.example/realms/x","00000000-0000-0000-0000-000000000001"]'
signin() { # <user>: the session Secret as authn writes it, placeholder data
  K apply -f - >/dev/null <<EOT
apiVersion: v1
kind: Secret
metadata:
  name: $1-clientconfig
  namespace: krateo-system
  labels: {authn.krateo.io/principal: human, authn.krateo.io/username-label: $1}
  annotations:
    authn.krateo.io/username: $1
    authn.krateo.io/claim: '$claim'
    authn.krateo.io/groups: '$TG'
type: Opaque
stringData: {kubeconfig: placeholder-not-a-credential}
EOT
}
signin ann; signin bob
poll 240 K get namespace tenant-ann tenant-bob || die "ann and bob were not onboarded"
ok "ann and bob have signed in: each has a personal namespace written by tenant onboarding"

APIV=composition.krateo.io/v0-0-1
tenant() { # <object name> <team> <members json> <services json> [quota json]
  printf '{"apiVersion":"%s","kind":"Tenant","metadata":{"name":"%s","namespace":"krateo-system"},"spec":{"team":"%s","members":%s,"services":%s%s}}' "$APIV" "$1" "$2" "$3" "$4" "${5:+,\"quota\":$5}"
}
app() { # <Kind> <name> <namespace> [replicas]
  printf '{"apiVersion":"%s","kind":"%s","metadata":{"name":"%s","namespace":"%s"},"spec":{"replicas":%s}}' "$APIV" "$1" "$2" "$3" "${4:-1}"
}
as() { local u=$1; shift; K --as="$u" --as-group="$TG" --as-group=system:authenticated "$@"; }
allowed() { # <label> <user> <Kind> <name> <ns> [replicas]
  local out; out="$(app "$3" "$4" "$5" "${6:-1}" | as "$2" create -f - 2>&1)" && ok "$1" || bad "$1: $out"  # (helper)
}
refused() { # <label> <user> <Kind> <plural> <ns>
  local out; if out="$(app "$3" "no-$RANDOM" "$5" | as "$2" create -f - 2>&1)"; then bad "$1: it was ACCEPTED"; return; fi
  case "$out" in *'(Forbidden)'*"cannot create resource \"$4\""*) ok "$1 (refused by the API server: cannot create resource \"$4\")";; *) bad "$1: refused for another reason: $out";; esac  # (helper)
}
subjects() { K -n "team-$1" get rolebinding team-member -o jsonpath='{.subjects[*].name}' 2>/dev/null; }
is_subjects() { [ "$(subjects "$1")" = "$2" ]; }
ready() { K -n krateo-system wait tenants.composition.krateo.io "$1" --for=condition=Ready --timeout=300s >/dev/null; }
cdiag() { K -n krateo-system get tenants.composition.krateo.io "$1" -o yaml | sed -n '/^status:/,$p' | head -40; }

step "what the API server refuses in the form, each beside an accepted twin (server dry run)"
formrefused() { # <label> <text that must be in the refusal> <json>
  local out; if out="$(echo "$3" | K create --dry-run=server -f - 2>&1)"; then bad "$1: accepted"; return; fi
  case "$out" in *"$2"*) ok "$1";; *) bad "$1: refused for another reason: $out";; esac  # (helper)
}
formok() { local out; out="$(echo "$2" | K create --dry-run=server -f - 2>&1)" && ok "$1" || bad "$1: $out"; }  # (helper)
adminsonly="This service can only be ordered by the platform's administrators."
formok "control: a team with one service is accepted" "$(tenant c1 red '[{"name":"ann"}]' '["webshops"]')"
formok "empty lists for members and services are accepted" "$(tenant c2 red '[]' '[]')"
formrefused "the platform's own kind as a service" "$adminsonly" "$(tenant c3 red '[]' '["selfservicekrateoes"]')"
formrefused "a wildcard as a service" "services" "$(tenant c4 red '[]' '["*"]')"
formrefused "the Tenant itself as a service" "$adminsonly" "$(tenant c5 red '[]' '["tenants"]')"
formrefused "the platform's installer as a service" "$adminsonly" "$(tenant c7 red '[]' '["installers"]')"
formrefused "a service on the list of kinds no team is given, beside one that is allowed" "$adminsonly" "$(tenant c8 red '[]' '["webshops","openstacks"]')"
formrefused "a reserved team name (x-...)" "reserved by the platform" "$(tenant c6 x-ray '[]' '[]')"

step "two teams: red (ann, dee who has not signed in, and a made-up cy) gets webshop; blue (bob) gets notepad"
tenant red red '[{"name":"ann"},{"name":"dee"},{"name":"cy"}]' '["webshops"]' '{"pods":1}' | K apply -f - >/dev/null || die "team red"
tenant blue blue '[{"name":"bob"}]' '["notepads"]' | K apply -f - >/dev/null || die "team blue"
ready red || { cdiag red; die "team red not Ready"; }; ready blue || { cdiag blue; die "team blue not Ready"; }
poll 120 is_subjects red ann && ok "red binds ann only (dee and cy have not signed in)" || bad "red subjects: '$(subjects red)'"
[ "$(K -n team-red get configmap team-members -o jsonpath='{.data.waitingForFirstSignIn}' | tr '\n' ,)" = "cy,dee" ] && ok "red shows cy and dee as waiting for first sign-in" || bad "waitingForFirstSignIn: $(K -n team-red get configmap team-members -o jsonpath='{.data}')"
uid="$(K -n krateo-system get tenants.composition.krateo.io red -o jsonpath='{.metadata.uid}')"
report="$(K -n krateo-system get configmaps -l "krateo.io/composition-id=$uid,krateo.io/composition-report=team" -o jsonpath='{.items[*].data.state}|{.items[*].data.notHeld}')"
[ -n "$uid" ] && [ "$report" = "incomplete|waiting for first sign-in: 2 people" ] && ok "red's report counts two people waiting and names nobody" || bad "red's report: '$report'"
poll 120 is_subjects blue bob && ok "blue binds bob" || bad "blue subjects: '$(subjects blue)'"
marks="$(K -n team-red get rolebinding team-member -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}/{.metadata.annotations.meta\.helm\.sh/release-name}')"
case "$marks" in Helm/?*) ok "the team's binding carries Helm's own marks ($marks)";; *) bad "marks on the binding: '$marks'";; esac
if [ "${PLANT:-}" = 1 ]; then
  echo "PLANTED FAULT: bob is given webshops in team-blue behind the Tenant's back"
  K -n team-blue create role planted --verb=create --resource=webshops.composition.krateo.io >/dev/null; K -n team-blue create rolebinding planted --role=planted --user=bob >/dev/null
fi

step "which namespaces a person finds: one access review per namespace, the question the portal's lists ask"
signin carl; poll 240 K get namespace tenant-carl || die "carl was not onboarded"
found() { # <user> <verb>: every namespace where the person may <verb> one of the two kinds
  local ns k out=""
  for ns in $(K get namespaces -o jsonpath='{.items[*].metadata.name}'); do
    for k in webshops notepads; do
      [ "$(as "$1" auth can-i "$2" "$k.composition.krateo.io" -n "$ns" 2>/dev/null)" = yes ] && { out="$out$ns "; break; }
    done
  done
  echo "${out% }"
}
got="create: ann=[$(found ann create)] bob=[$(found bob create)] carl=[$(found carl create)]; list: ann=[$(found ann list)] bob=[$(found bob list)] carl=[$(found carl list)]"
echo "  $got"
[ "$got" = "create: ann=[team-red] bob=[team-blue] carl=[]; list: ann=[team-red tenant-ann] bob=[team-blue tenant-bob] carl=[tenant-carl]" ] && ok "each member finds their own team (and personal) namespace and no other person's or team's; a person with no team finds no team" || bad "namespaces found: $got"
nsref() { local out; out="$(as ann get "$@" 2>&1)" && return 1; case "$out" in *'(Forbidden)'*'resource "namespaces"'*) echo "  $out";; *) echo "  other: $out"; return 1;; esac; }
K get namespace team-red team-blue >/dev/null && nsref namespaces && nsref namespace team-blue && nsref namespace team-red && ok "a member can't list or read Namespace objects, their own included (control: an administrator reads both teams')" || bad "a member's rights on Namespace objects are not as expected"

for n in shop team-green; do # a name an administrator may have written somewhere before the namespace exists
  out="$(as ann create namespace "$n" 2>&1)" && bad "a member created the namespace $n" || { case "$out" in *'(Forbidden)'*'cannot create resource "namespaces"'*) ok "a member can't create a namespace, $n: refused by the API server";; *) bad "namespace $n: refused for another reason: $out";; esac; }
done
K create namespace shop --dry-run=server -o name >/dev/null && ok "control: an administrator may" || bad "control: an administrator can't create a namespace either"

step "what the Tenant's operator may do: the operator hands on the kinds with the rights it has by design, none added for this"
sa="$(K -n krateo-system get serviceaccounts -o name | grep -E '/(tenants-v0-0-1$|cdc-pool-)' | head -1)"; sa="${sa#serviceaccount/}"
[ -n "$sa" ] && ok "the Tenant operator runs as $sa" || bad "no operator ServiceAccount found"
K get clusterrolebindings,rolebindings -A -o json | python3 -I -c 'import sys,json
for i in json.load(sys.stdin)["items"]:
    if any(s.get("kind")=="ServiceAccount" and s.get("name")==sys.argv[1] for s in i.get("subjects") or []): print(i["kind"], i["metadata"].get("namespace","-"), i["metadata"]["name"], i["roleRef"]["kind"], i["roleRef"]["name"])' "$sa" > "$work/sa.txt"; cat "$work/sa.txt"
while read -r _ ns _ kind name; do n=(); [ "$kind" = Role ] && n=(-n "$ns"); K "${n[@]}" get "${kind,,}" "$name" -o json | python3 -I -c 'import sys,json
o=json.load(sys.stdin)
for r in o.get("rules") or []: print("  ", o["metadata"]["name"], ",".join(r.get("apiGroups",[])) or "core", ",".join(r.get("resources",[])), ",".join(r.get("verbs",[])), ",".join(r.get("resourceNames",[])))'; done < "$work/sa.txt" | tee "$work/sa.rules"
[ -s "$work/sa.rules" ] || bad "no rules read"
can() { K auth can-i "$@" --as="system:serviceaccount:krateo-system:$sa" 2>/dev/null | head -1; }
[ "$(can create roles.rbac.authorization.k8s.io -n default)" = yes ] && ok "control: it may create Roles" || bad "can-i control"
for q in "escalate roles.rbac.authorization.k8s.io" "bind roles.rbac.authorization.k8s.io" "get secrets -n kube-system" "create clusterroles.apiextensions.k8s.io"; do
  # shellcheck disable=SC2086
  r="$(can $q)"; echo "  can-i $q: ${r:-no answer}"; done
# Deny is on: the operator's own identity is refused a role that grants escalate, and allowed the same role without it
asc() { K --as="system:serviceaccount:krateo-system:$sa" --as-group=system:serviceaccounts --as-group=system:authenticated "$@"; }
out="$(asc create role probe -n default --verb=escalate --resource=roles.rbac.authorization.k8s.io --dry-run=server 2>&1)" && bad "the policy admits a role with escalate" || case "$out" in *ValidatingAdmissionPolicy*cdc-rbac*) echo "$out"; ok "control: the policy (Deny) refuses the operator a role with escalate (it judges the WRITING of roles and bindings only; it says nothing about reading Secrets)";; *) bad "refused for another reason: $out";; esac
asc create role probe -n default --verb=get --resource=roles.rbac.authorization.k8s.io --dry-run=server >/dev/null 2>&1 && ok "control: the same role without escalate is admitted" || bad "the plain role is refused too"
[ "$(can '*' '*')" = no ] && ok "it is not an administrator of everything" || bad "the operator may do everything"

step "a team with nobody: accepted, no binding, and it says so"
tenant empty empty '[]' '["webshops"]' | K apply -f - >/dev/null || bad "team empty"
ready empty || cdiag empty
[ "$(K -n team-empty get role team-member -o name 2>/dev/null)" = role.rbac.authorization.k8s.io/team-member ] && ! K -n team-empty get rolebinding team-member >/dev/null 2>&1 && ok "the Role team-member, no binding for it" || bad "empty team: $(K -n team-empty get role,rolebinding -o name)"

step "the blueprint enabled for red only"
allowed "ann (red) creates a webshop in team-red, asking for 3 replicas" ann Webshop shop team-red 3
refused "bob (blue) is refused a webshop in his own team" bob Webshop webshops team-blue
allowed "control: bob creates a notepad in team-blue" bob Notepad pad team-blue
refused "ann is refused in team-blue" ann Notepad notepads team-blue
refused "bob is refused in team-red" bob Webshop webshops team-red
refused "ann is refused the blueprint red was not given (notepad)" ann Notepad notepads team-red
refused "ann is refused a webshop in her personal namespace" ann Webshop webshops tenant-ann
refused "dee, listed but never signed in, is refused" dee Webshop webshops team-red
poll 300 K -n team-red get deployment -l app --no-headers || true
K -n team-red wait webshops.composition.krateo.io shop --for=condition=Ready --timeout=300s >/dev/null 2>&1 || echo "note: the webshop is not Ready (its quota allows 1 of 3 pods)"

step "only blueprints of krateo-catalog can be given"
[ "$(can list compositiondefinitions.core.krateo.io -n krateo-catalog)" = yes ] && [ "$(can create compositiondefinitions.core.krateo.io -n krateo-catalog)" = no ] && ok "the Tenant's operator may read the definitions of krateo-catalog and may not create one" || bad "rights on definitions: list $(can list compositiondefinitions.core.krateo.io -n krateo-catalog), create $(can create compositiondefinitions.core.krateo.io -n krateo-catalog)"
notoffered() { [ "$(K -n team-plain get configmap team-members -o jsonpath='{.data.notOffered}' | tr '\n' ,)" = "$1" ]; }
tenant plain plain '[{"name":"ann"}]' '["ledgers","notepads","scraps"]' | K apply -f - >/dev/null || bad "team plain"
poll 600 is_subjects plain ann && ready plain && notoffered ledgers && ok "a name registered elsewhere is shown as not offered; the team is Ready with the rest of its form" || { bad "plain: $(K -n team-plain get configmap team-members -o jsonpath='{.data}')"; cdiag plain; }
refused "ann is refused a ledger in team-plain" ann Ledger ledgers team-plain
allowed "control: ann creates a notepad in team-plain" ann Notepad pad team-plain
allowed "control: ann creates a scrap in team-plain" ann Scrap one team-plain
K -n krateo-catalog delete compositiondefinitions.core.krateo.io scrap --timeout=300s >/dev/null || bad "definition scrap not deleted"
poll 900 notoffered ledgers,scraps && ready plain && [ "$(K -n team-plain get role team-member -o jsonpath='{.rules[0].resources}')" = '["notepads"]' ] && ok "a blueprint that leaves krateo-catalog is named as not offered; the team stays Ready" || { bad "after scrap left: $(K -n team-plain get configmap team-members -o jsonpath='{.data}')"; cdiag plain; }
allowed "and ann goes on with what is still offered" ann Notepad pad-after team-plain
K -n team-plain create service loadbalancer lb --tcp=80 >"$work/lb.txt" 2>&1 && bad "a load balancer was accepted" || case "$(cat "$work/lb.txt")" in *"exceeded quota: team"*loadbalancers*) ok "no load balancer: exceeded quota";; *) bad "load balancer: $(cat "$work/lb.txt")";; esac
K -n team-plain create service nodeport np --tcp=80 >"$work/np.txt" 2>&1 && bad "a node port was accepted" || case "$(cat "$work/np.txt")" in *"exceeded quota: team"*nodeports*) ok "no node port: exceeded quota";; *) bad "node port: $(cat "$work/np.txt")";; esac
printf '{"apiVersion":"v1","kind":"PersistentVolumeClaim","metadata":{"name":"big","namespace":"team-plain"},"spec":{"accessModes":["ReadWriteOnce"],"resources":{"requests":{"storage":"21Gi"}}}}' | K create -f - >"$work/pvc.txt" 2>&1 && bad "21 Gi of storage were accepted" || case "$(cat "$work/pvc.txt")" in *"exceeded quota: team"*requests.storage*) ok "no more storage than the quota: exceeded quota";; *) bad "storage: $(cat "$work/pvc.txt")";; esac
K -n team-plain create service clusterip plain --tcp=80 >/dev/null && ok "control: an ordinary Service is accepted" || bad "an ordinary Service was refused"
printf '{"apiVersion":"v1","kind":"Namespace","metadata":{"name":"tenant-ann-old","labels":{"identity.krateo.io/access":"none"},"annotations":{"krateo.io/tenant-username":"ann"}}}' | K create -f - >/dev/null || bad "the closed namespace"
poll 900 is_subjects plain "" && [ "$(K -n team-plain get configmap team-members -o jsonpath='{.data.accessClosed}')" = ann ] && ok "one closed namespace of a person closes the name, although another one is open and the form still holds a wrong service name" || bad "plain subjects: '$(subjects plain)'"
K delete namespace tenant-ann-old --wait=true --timeout=300s >/dev/null; poll 900 is_subjects red ann || bad "ann did not come back in red"
K -n krateo-system delete tenants.composition.krateo.io plain --timeout=400s >/dev/null || bad "team plain not deleted"

step "quota: red allows 1 pod"
pods() { K -n "team-$1" get pods --no-headers 2>/dev/null | wc -l | tr -d ' '; }
poll 300 sh -c "[ \"\$(kubectl --kubeconfig $vkc -n team-red get pods --no-headers 2>/dev/null | wc -l | tr -d ' ')\" = 1 ]" && ok "one pod runs in team-red" || bad "pods in team-red: $(pods red)"
poll 120 sh -c "kubectl --kubeconfig $vkc -n team-red get events -o jsonpath='{.items[*].message}' | grep -c 'exceeded quota' | grep -qv '^0'" && ok "the other pods are refused: exceeded quota" || bad "no quota refusal seen"
[ "$(pods red)" = 1 ] && ok "still one pod" || bad "pods in team-red: $(pods red)"
out="$(as ann -n team-red patch resourcequota team --type merge -p '{"spec":{"hard":{"pods":"50"}}}' 2>&1)" && bad "ann raised the quota" || case "$out" in *Forbidden*) ok "ann cannot change her team's quota";; *) bad "quota patch: $out";; esac

step "a person who signs in later is picked up without an edit"
t=$(date +%s); signin dee
if poll 900 is_subjects red "ann dee"; then ok "waiting for first sign-in ended: dee is bound $(( $(date +%s)-t ))s after the sign-in, the Tenant not edited"; allowed "dee creates a webshop" dee Webshop shop-dee team-red; else bad "dee never bound: '$(subjects red)'"; fi

step "the blueprint enabled later for blue, nothing restarted"
uids() { { K -n krateo-system get pods -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.uid}{"\n"}{end}'; HK -n child get pod child-0 -o jsonpath='child-0={.metadata.uid}{"\n"}'; } | sort; }
uids > "$work/uids.before"
t=$(date +%s); tenant blue blue '[{"name":"bob"}]' '["notepads","webshops"]' | K apply -f - >/dev/null || bad "edit of blue"
poll 600 sh -c "kubectl --kubeconfig $vkc -n team-blue get role team-member -o jsonpath='{.rules[0].resources}' | grep -c webshops | grep -qv '^0'" && ok "blue's Role names webshops after $(( $(date +%s)-t ))s" || bad "blue's Role unchanged"
allowed "bob now creates a webshop in team-blue, 3 replicas" bob Webshop shop-b team-blue 3
uids > "$work/uids.after"
[ -s "$work/uids.before" ] && cmp -s "$work/uids.before" "$work/uids.after" && ok "the same pods as before: no restart ($(wc -l < "$work/uids.after" | tr -d ' ') pods)" || { bad "pods changed"; diff "$work/uids.before" "$work/uids.after"; }
poll 300 sh -c "[ \"\$(kubectl --kubeconfig $vkc -n team-blue get pods --no-headers 2>/dev/null | wc -l | tr -d ' ')\" = 3 ]" && ok "control of the quota row: the same request gets all 3 pods in blue, whose quota allows them" || bad "pods in team-blue: $(pods blue)"
tenant blue blue '[{"name":"bob"}]' '["notepads"]' | K apply -f - >/dev/null
poll 600 sh -c "! kubectl --kubeconfig $vkc -n team-blue get role team-member -o jsonpath='{.rules[0].resources}' | grep -c webshops | grep -qv '^0'"
refused "taken away again: bob is refused a new webshop" bob Webshop webshops team-blue
out="$(as bob -n team-blue patch webshops.composition.krateo.io shop-b --type merge -p '{"spec":{"replicas":1}}' 2>&1)" && bad "bob changed a withdrawn kind" || case "$out" in *'(Forbidden)'*'cannot patch resource "webshops"'*) ok "bob can't change the one that runs";; *) bad "patch: $out";; esac
out="$(as bob -n team-blue delete webshops.composition.krateo.io shop-b 2>&1)" && bad "bob deleted a withdrawn kind" || case "$out" in *'cannot delete resource "webshops"'*) ok "nor delete it";; *) bad "delete: $out";; esac
as bob -n team-blue get webshops.composition.krateo.io shop-b >/dev/null 2>&1 && ok "bob still reads it" || bad "bob can't read the running webshop"
[ "$(K -n team-blue get configmap team-members -o jsonpath='{.data.noLongerGiven}')" = webshops ] && ok "the team says webshops is no longer given" || bad "noLongerGiven missing"
[ "$(pods blue)" = 3 ] && K -n team-blue get webshops.composition.krateo.io shop-b >/dev/null && ok "what ran keeps running" || bad "the running webshop changed: $(pods blue) pods"

step "a second team object with the same team name is refused and does not touch the first"
rb0="$(K -n team-red get rolebinding team-member -o jsonpath='{.metadata.uid}')"
tenant red-again red '[{"name":"bob"}]' '["webshops"]' | K apply -f - >/dev/null
poll 300 sh -c "kubectl --kubeconfig $vkc -n krateo-system get tenants.composition.krateo.io red-again -o jsonpath='{.status.conditions[*].message}' | grep -c 'already exists' | grep -qv '^0'" && ok "red-again reports that the namespace already exists" || { bad "red-again: no such message"; cdiag red-again; }
K -n krateo-system delete tenants.composition.krateo.io red-again --timeout=300s >/dev/null || bad "red-again not deleted"
[ -n "$rb0" ] && [ "$(K -n team-red get rolebinding team-member -o jsonpath='{.metadata.uid}')" = "$rb0" ] && is_subjects red "ann dee" && ok "team red is untouched after deleting red-again" || bad "team red changed: $(subjects red)"

step "deleting team red, with its webshops running"
bluebefore="$(K -n team-blue get namespace/team-blue role/team-member rolebinding/team-member resourcequota/team -o jsonpath='{.items[*].metadata.uid}')"
t=$(date +%s)
K -n krateo-system delete tenants.composition.krateo.io red --wait=false >/dev/null
if poll 900 sh -c "! kubectl --kubeconfig $vkc get namespace team-red && ! kubectl --kubeconfig $vkc -n krateo-system get tenants.composition.krateo.io red"; then ok "the namespace and the Tenant object are gone after $(( $(date +%s)-t ))s"; else
  bad "team red still there"; K get namespace team-red -o jsonpath='{.status}'; echo; K -n team-red get webshops.composition.krateo.io -o yaml | head -60; cdiag red; fi
left="$(K get rolebindings,clusterrolebindings -A -o json | python3 -I -c 'import sys,json
print(" ".join(sorted(i["metadata"].get("namespace","-")+"/"+i["metadata"]["name"] for i in json.load(sys.stdin)["items"] for s in i.get("subjects") or [] if s.get("kind")=="User" and s.get("name") in ("ann","dee"))))')"
[ "$left" = "tenant-ann/tenant-composition-rolebinding tenant-dee/tenant-composition-rolebinding" ] && ok "ann and dee keep only their personal bindings" || bad "bindings naming ann or dee: $left"
[ "$(K -n team-blue get namespace/team-blue role/team-member rolebinding/team-member resourcequota/team -o jsonpath='{.items[*].metadata.uid}')" = "$bluebefore" ] && [ -n "$bluebefore" ] && ok "team blue's objects are the same ones" || bad "team blue changed"
allowed "bob still creates in team-blue" bob Notepad pad2 team-blue

step "the blueprint's own record changes under a team with a running order: a new version, then a status that is empty for a moment"
tenant late late '[{"name":"bob"}]' '["webshops"]' | K apply -f - >/dev/null || bad "team late"
poll 600 is_subjects late bob && ready late || { bad "team late is not Ready"; cdiag late; }
allowed "bob creates a webshop in team-late" bob Webshop shop-l team-late
poll 300 K -n team-late wait --for=condition=Available deployment --all --timeout=5s || bad "the webshop of team-late does not run"
running() { K -n team-late get webshops.composition.krateo.io/shop-l -o jsonpath='{.metadata.uid} '; K -n team-late get deployment,pods -o jsonpath='{.items[*].metadata.uid} {.items[*].status.containerStatuses[*].restartCount}'; }
right() { K -n team-late get role team-member -o json | python3 -I -c 'import sys,json
print("yes" if any("webshops" in r["resources"] and "create" in r["verbs"] for r in json.load(sys.stdin)["rules"]) else "no")'; }
watch_right() { while [ ! -f "$work/watch.end" ]; do echo "$(date +%s) $(right 2>/dev/null)"; sleep 1; done > "$1"; }
lost() { python3 -I -c 'import sys
rows=[l.split() for l in open(sys.argv[1])]; rows=[(int(r[0]),r[1]) for r in rows if len(r)==2]
away=[t for t,s in rows if s=="no"]; back=[t for t,s in rows if s=="yes" and away and t>away[-1]]
print("%d readings, right away in %d of them%s" % (len(rows), len(away), "" if not away else ", for about %d s" % ((back[0] if back else rows[-1][0])-away[0])))' "$1"; }
watching() { rm -f "$work/watch.end"; watch_right "$1" & watcher=$!; }
watched() { touch "$work/watch.end"; wait "$watcher"; [ "$(grep -c yes "$1")" -ge 20 ] || bad "the right was not watched: $(wc -l < "$1") readings"; }
touched() { K -n krateo-system patch tenants.composition.krateo.io late --type merge -p "{\"spec\":{\"quota\":{\"pods\":$1}}}" >/dev/null || bad "edit of team late"; poll 600 sh -c "[ \"\$(kubectl --kubeconfig $vkc -n team-late get resourcequota team -o jsonpath='{.spec.hard.pods}')\" = $1 ]" || bad "team late was not reconciled"; }
before="$(running)"; [ "$(echo "$before" | wc -w)" -ge 3 ] || bad "the running order was not read: $before"
watching "$work/watch1"
K -n krateo-catalog patch compositiondefinitions.core.krateo.io webshop --type merge -p "{\"spec\":{\"chart\":{\"url\":\"http://$gw:8099/webshop-0.0.2.tgz\",\"version\":\"0.0.2\"}}}" >/dev/null || bad "webshop 0.0.2"
touched 11   # the team is reconciled while the definition changes
new_version() { [ "$(K -n krateo-catalog get compositiondefinitions.core.krateo.io webshop -o jsonpath='{.status.apiVersion}')" = composition.krateo.io/v0-0-2 ] && K -n krateo-catalog wait compositiondefinitions.core.krateo.io webshop --for=condition=Ready --timeout=5s; }
poll 600 new_version || bad "the definition did not reach 0.0.2"
touched 12; sleep 60; watched "$work/watch1"; echo "  new version: $(lost "$work/watch1")"
[ "$(right)" = yes ] && ! grep -q ' no$' "$work/watch1" && ok "a new version of the blueprint: the team's right was there in every reading" || bad "a new version: $(lost "$work/watch1")"
[ "$(running)" = "$before" ] && ok "the running order is the same: object, deployment, pod, no restart" || bad "the running order changed: before $before, after $(running)"
APIV=composition.krateo.io/v0-0-2
allowed "bob creates a webshop of the new version" bob Webshop shop-l2 team-late
APIV=composition.krateo.io/v0-0-1
poll 300 sh -c "[ \"\$(kubectl --kubeconfig $vkc -n team-late get deployment --no-headers | wc -l | tr -d ' ')\" = 2 ] && kubectl --kubeconfig $vkc -n team-late wait --for=condition=Available deployment --all --timeout=5s" || bad "the two webshops of team-late do not run"
before="$(running)"; watching "$work/watch2"; sleep 25
K -n krateo-catalog patch compositiondefinitions.core.krateo.io webshop --subresource=status --type merge -p '{"status":{"apiVersion":null,"resource":null}}' >/dev/null && ok "the definition's status is emptied" || bad "the status could not be emptied"
touched 13
poll 1200 sh -c "[ -n \"\$(kubectl --kubeconfig $vkc -n krateo-catalog get compositiondefinitions.core.krateo.io webshop -o jsonpath='{.status.resource}')\" ]" || bad "the platform did not fill the status again"
back() { [ "$(right)" = yes ]; }
poll 1200 back && ok "after an empty status the team has its right again, without an edit" || bad "the right did not come back"
sleep 5; watched "$work/watch2"; echo "  empty status: $(lost "$work/watch2")"
[ "$(running)" = "$before" ] && ok "and the running orders are the same" || bad "a running order changed: before $before, after $(running)"

echo; echo "versions: vcluster $vcv, core-provider $cpv (cdcRBACPolicy Deny), kyverno chart 3.9.2"
rows_check "$0"
echo "$pass passed, $fail failed"; [ "$fail" = 0 ] && echo "ALL PASSED" || echo "RED"
[ "$fail" = 0 ]
