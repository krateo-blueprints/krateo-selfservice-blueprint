#!/usr/bin/env bash
# Live proof of tenancy inside a customer's own platform (platform key child-tenancy-tenants). Two disposable kind clusters, both created and
# deleted here; nothing else is touched. No sign-in, no Secret read: authn is not run, its session Secrets are written as authn writes them
# (placeholder data), and every person is a made-up name, checked through impersonation (--as / --as-group), which is exactly what the apiserver
# sees from a client certificate whose O= carries the groups.
#
# PART A (cluster "render"): the REAL chart (this checkout) is rendered with `helm template --dry-run=server` for tenant up.up, three ways:
#   baseline = the chart at BASE_REF (what runs today), OFF = this chart, key unset, ON = this chart, key lists up.up.
#   A1  OFF is byte-identical to the baseline (the Vcluster spec and the parent-sso objects).
#   A2  the difference OFF -> ON is printed (what changes in the child's installer values and in the child sign-in values).
# PART B (cluster "child"): the values from the ON render are fed to the real charts: child-parent-sso's admin binding (its adminGroups) and
#   tenant-onboarding (its tenantGroups) on a cluster with Kyverno 3.9.2.
#   B1  before: the owner (group member) is administrator.  B2 switch ON while a probe asks "may the owner do anything?" every half second.
#   B3  after: still administrator, same identity (no new sign-in), the probe never failed.
#   B4  alice and bob (group tenant only): a namespace each, with Role, RoleBinding, LimitRange and ResourceQuota; access checks in BOTH
#       directions, with positive controls; nothing outside their own namespace (secrets, namespaces, cluster-wide lists, rolebindings).
#   B5  carol (member AND tenant): administrator, and she also gets a namespace. The owner (member only) gets none.
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
base_ref="${BASE_REF:?BASE_REF must be the commit whose render is the baseline of today}"
work="$(mktemp -d)"; kc="$work/kubeconfig"; export HELM_CONFIG_HOME="$work/h/c" HELM_CACHE_HOME="$work/h/ca" HELM_DATA_HOME="$work/h/d"
fails=0; T0=$(date +%s)
pass() { echo "PASS  [$(( $(date +%s) - T0 ))s] $*"; }
fail() { echo "FAIL  [$(( $(date +%s) - T0 ))s] $*"; fails=$((fails+1)); }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
step() { echo; echo "== $* =="; }
cleanup() { [ "${probepid:-0}" -gt 0 ] && kill "$probepid" >/dev/null 2>&1; probepid=0; for c in tenancy-render tenancy-child; do kind delete cluster --name "$c" --kubeconfig "$kc" >/dev/null 2>&1 || true; done; git -C "$root" worktree remove --force "$work/base" >/dev/null 2>&1 || true; git -C "$root" worktree remove --force "$work/onbref" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" "$@"; }
H() { helm --kubeconfig "$kc" "$@"; }
waitFor() { local t=$1 s; s=$(date +%s); shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && { WAITED=$(( $(date +%s) - s )); return 0; }; sleep 1; done; WAITED=$t; return 1; }

mkchart() { cp -R "$1" "$2"; find "$2" -name Chart.yaml -exec sed -i.bak 's/CHART_VERSION/0.0.0-ci/' {} + ; find "$2" -name '*.bak' -delete; }

# ---------------------------------------------------------------- PART A
step "A0. kind cluster for the renders"
kind create cluster --name tenancy-render --kubeconfig "$kc" --image "$node_image" --wait 120s >/dev/null 2>&1 || { fail "kind create (render)"; exit 1; }
git -C "$root" cat-file -e "${base_ref}^{commit}" 2>/dev/null || { fail "BASE_REF $base_ref is not in this clone"; exit 1; }
git -C "$root" worktree add --detach "$work/base" "$base_ref" >/dev/null 2>&1 || { fail "cannot check out BASE_REF"; exit 1; }
mkchart "$work/base/chart" "$work/basechart"; mkchart "$root/chart" "$work/newchart"
for f in "$root"/chart/ci/crds/*.yaml; do K apply -f "$f" >/dev/null 2>&1; done
K wait --for=condition=Established crd --all --timeout=120s >/dev/null 2>&1
K create namespace tenant-up >/dev/null
# The chart writes the owner's membership only for an account id recorded on the namespace; this proof compares renders, so the namespace carries the no-access mark instead.
K label namespace tenant-up identity.krateo.io/access=none >/dev/null
K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null
K -n krateo-system patch configmap selfservice-platform --type merge -p '{"data":{"parent-sso-enabled":"true","parent-sso-issuer":"https://keycloak.ci.example.test/realms/krateo","parent-sso-realm":"krateo","parent-sso-client-configuration":"keycloak-admin","parent-sso-group-configuration":"keycloak-admin-groups","parent-sso-hook-url":"https://keycloak-admin.ci.example.test","parent-sso-hook-realm":"krateo-hook","parent-sso-hook-client-id":"identity-lifecycle","parent-sso-hook-secret":"identity-lifecycle-idp","parent-sso-hook-secret-key":"clientSecret","parent-sso-step-up-flow-alias":"krateo-portal-stepup"}}' >/dev/null
render() { # render <chart dir> <out>
  K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null
  H template up "$1" --dry-run=server -n tenant-up -f "$1/ci/render-values.yaml" --set instanceName=up --set datastore=sqlite -s templates/vcluster.yaml -s templates/parent-sso.yaml > "$2" 2> "$2.err" || { cat "$2.err" | head -20; return 1; }
  K delete storageclass zzz-ci-default --ignore-not-found >/dev/null
}
step "A1. baseline (BASE_REF $(git -C "$root" rev-parse --short "$base_ref")), OFF and ON"
render "$work/basechart" "$work/base.yaml" && render "$work/newchart" "$work/off.yaml" || { fail "a render failed"; exit 1; }
K -n krateo-system patch configmap selfservice-platform --type merge -p '{"data":{"child-tenancy-tenants":"up.up","tenant-isolation":"{\"enabled\":true,\"podCIDRs\":[\"10.244.0.0/16\"],\"nodeResolverCIDRs\":[\"127.0.0.11/32\"],\"apiServerEgress\":\"port\",\"apiServerPorts\":[6443]}"}}' >/dev/null
render "$work/newchart" "$work/on.yaml" || { fail "the ON render failed"; exit 1; }
norm() { python3 -I - "$1" <<'PY'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
out = []
for d in docs:
    if d.get("kind") in ("Vcluster", "KeycloakGroup", "KeycloakClient", "KeycloakClientFlowBinding", "GroupMembership"):
        out.append(d)
out.sort(key=lambda d: (d["kind"], d["metadata"]["name"]))
print(yaml.safe_dump_all(out, sort_keys=True))
PY
}
norm "$work/base.yaml" > "$work/base.n"; norm "$work/off.yaml" > "$work/off.n"; norm "$work/on.yaml" > "$work/on.n"
[ -s "$work/base.n" ] && [ -s "$work/on.n" ] || { fail "an empty render proves nothing"; exit 1; }
if cmp -s "$work/base.n" "$work/off.n"; then pass "A1: OFF (key unset) renders the Vcluster spec and the parent-sso objects byte-identically to BASE_REF"; else fail "A1: OFF differs from BASE_REF"; diff "$work/base.n" "$work/off.n" | head -40; fi
cmp -s "$work/off.n" "$work/on.n" && fail "A1 control: ON renders the same as OFF, the key does nothing" || pass "A1 control: ON differs from OFF"
step "A2. the difference OFF -> ON"
diff "$work/off.n" "$work/on.n" | cut -c1-200 | head -80
python3 -I - "$work/on.yaml" "$work/off.yaml" "$work" <<'PY' || fail "A2 helper that reads the rendered values failed"
import sys, yaml, json
def load(p):
    spec = [d for d in yaml.safe_load_all(open(p)) if d and d.get("kind") == "Vcluster"][0]["spec"]
    helm = spec["experimental"]["deploy"]["vcluster"]["helm"]
    by = {h["chart"]["name"]: (yaml.safe_load(h.get("values") or "") or {}) for h in helm}
    return by
on, off, w = load(sys.argv[1]), load(sys.argv[2]), sys.argv[3]
sso = on["child-parent-sso"]
json.dump({"admin": sso["adminGroups"], "allowed": sso["allowedGroups"],
           "tenantGroups": on["installer"]["componentValues"]["tenant-onboarding"]["tenantGroups"],
           "feature": on["installer"]["features"].get("tenantOnboarding"),
           "owned": "tenantOnboarding" in on["installer"]["valuesOwnedFeatures"],
           "offAdmin": off["child-parent-sso"]["adminGroups"], "offAllowed": off["child-parent-sso"]["allowedGroups"],
           "offHasTenantOnboarding": "tenant-onboarding" in (off["installer"].get("componentValues") or {}) or "tenantOnboarding" in off["installer"]["features"]},
          open(w + "/vals.json", "w"))
yaml.safe_dump(on["child-parent-sso"], open(w + "/on-sso.yaml", "w"))
yaml.safe_dump(off["child-parent-sso"], open(w + "/off-sso.yaml", "w"))
PY
echo "values: $(cat "$work/vals.json")"
jqv() { python3 -I -c 'import sys,json
try: x=json.load(open(sys.argv[1]))[sys.argv[2]]
except Exception: print("MISSING"); sys.exit(0)
print(x if isinstance(x,str) else json.dumps(x,separators=(",",":")))' "$work/vals.json" "$1"; }
expect "$(jqv admin)" '["child:up.up:member"]' "A2: ON administers only the member group"
expect "$(jqv allowed)" '["child:up.up:member","child:up.up:tenant"]' "A2: ON admits member and tenant"
expect "$(jqv tenantGroups)" '["child:up.up:tenant"]' "A2: ON onboards the tenant group only"
expect "$(jqv offHasTenantOnboarding)" "false" "A2: OFF carries no tenant onboarding"
kind delete cluster --name tenancy-render --kubeconfig "$kc" >/dev/null 2>&1
MEMBER="child:up.up:member"; TENANT="child:up.up:tenant"

# ---------------------------------------------------------------- PART B
step "B0. kind cluster for the child, Kyverno 3.9.2"
kind create cluster --name tenancy-child --kubeconfig "$kc" --image "$node_image" --wait 120s >/dev/null 2>&1 || { fail "kind create (child)"; exit 1; }
H upgrade --install kyverno kyverno --repo https://kyverno.github.io/kyverno --version 3.9.2 -n kyverno --create-namespace --set admissionController.replicas=1 --wait --timeout 10m > "$work/kyverno.log" 2>&1 && pass "kyverno installed" || { fail "kyverno install"; tail -20 "$work/kyverno.log"; exit 1; }
# Kyverno serves, not only installed: the admission controller, its Service endpoint and the policy webhook (hack/wait-kyverno-ready.sh)
bash "$root/hack/wait-kyverno-ready.sh" kubectl --kubeconfig "$kc" || exit 1
K create namespace krateo-system >/dev/null
# ONB_REF (a tag, e.g. the one the installer pins): take tenant-onboarding and child-parent-sso from that release instead of this checkout.
chartsrc="$root"
if [ -n "${ONB_REF:-}" ]; then git -C "$root" cat-file -e "${ONB_REF}^{commit}" 2>/dev/null || git -C "$root" fetch -q --depth 1 https://github.com/krateo-blueprints/krateo-selfservice-blueprint "$ONB_REF" >/dev/null 2>&1 || true; git -C "$root" worktree add --detach "$work/onbref" "$(git -C "$root" rev-parse --verify -q "${ONB_REF}^{commit}" || echo FETCH_HEAD)" >/dev/null 2>&1 && chartsrc="$work/onbref" || { fail "cannot check out ONB_REF $ONB_REF"; exit 1; }; echo "   part B charts from ${ONB_REF}"; fi
mkchart "$chartsrc/tenant-onboarding" "$work/onb"; rm -rf "$work/onb/hack"
mkchart "$chartsrc/child-parent-sso" "$work/sso"
admin_binding() { H template sso "$work/sso" -s templates/admin-binding.yaml -f "$work/$1-sso.yaml" 2>"$work/ab.err"; }  # the real child-parent-sso values of the ON / OFF render
can() { # can <user> <group> <verb> <resource> [-n ns] / [--all-namespaces]  -> yes|no
  local u=$1 g=$2; shift 2; K auth can-i "$@" --as="$u" --as-group="$g" 2>/dev/null | head -1
}
OWNER=owner-one
step "B1. before: the child as it is today (OFF): admin binding for the member group, no tenant onboarding"
admin_binding off | K apply -f - >/dev/null || { cat "$work/ab.err"; fail "B1 admin binding"; }
expect "$(can $OWNER $MEMBER '*' '*')" yes "B1: the owner (group member) may do anything"
expect "$(can $OWNER $MEMBER get secrets -n kube-system)" yes "B1: the owner reads Secrets (administrator)"

step "B2. switch ON while a probe asks every 0.5 s whether the owner may do anything"
( while true; do r=$(K auth can-i '*' '*' --as="$OWNER" --as-group="$MEMBER" 2>/dev/null | head -1); echo "$(date +%s.%N) ${r:-error}"; sleep 0.5; done > "$work/probe.log" ) & probepid=$!
admin_binding on | K apply -f - >/dev/null || { fail "B2 admin binding (ON)"; }
ok=0; for _ in $(seq 1 12); do
  H upgrade --install tenant-onboarding "$work/onb" -n krateo-system --set-json "tenantGroups=$(jqv tenantGroups)" --wait --timeout 5m > "$work/onb.log" 2>&1 && { ok=1; break; }; sleep 10; done
[ "$ok" = 1 ] && pass "B2: tenant-onboarding installed with tenantGroups $(jqv tenantGroups)" || { fail "tenant-onboarding install"; tail -20 "$work/onb.log"; }
waitFor 240 sh -c "[ \"\$(kubectl --kubeconfig '$kc' get generatingpolicies.policies.kyverno.io krateo-tenant-onboarding -o jsonpath='{.status.conditionStatus.ready}' 2>/dev/null)\" = true ]" && pass "B2: policy Ready after ${WAITED}s" || { fail "policy not Ready"; }
sleep 20

claim='["oidc","https://issuer.example/realms/x","00000000-0000-0000-0000-000000000001"]'
signin() { # signin <user> <groups, one per line>
  K apply -f - >/dev/null <<EOT
apiVersion: v1
kind: Secret
metadata:
  name: $1-clientconfig
  namespace: krateo-system
  labels:
    authn.krateo.io/principal: human
    authn.krateo.io/username-label: $1
  annotations:
    authn.krateo.io/username: $1
    authn.krateo.io/claim: '$claim'
    authn.krateo.io/groups: |-
$(printf '%s\n' "$2" | sed 's/^/      /')
type: Opaque
stringData:
  kubeconfig: placeholder-not-a-credential
EOT
}
four() { K -n "tenant-$1" get roles.rbac.authorization.k8s.io/tenant-composition-role rolebindings.rbac.authorization.k8s.io/tenant-composition-rolebinding limitranges/tenant-default-requests resourcequotas/tenant-quota -o name 2>/dev/null | wc -l | tr -d ' '; }
complete() { [ "$(four "$1")" = 4 ]; }
signin alice "$TENANT"; signin bob "$TENANT"; signin carol "$(printf '%s\n%s' "$MEMBER" "$TENANT")"; signin $OWNER "$MEMBER"
for p in alice bob carol; do
  waitFor 180 complete $p && pass "B4: tenant-$p has Role, RoleBinding, LimitRange and ResourceQuota after ${WAITED}s" || fail "tenant-$p not onboarded"
done
sleep 20
K get namespace tenant-$OWNER >/dev/null 2>&1 && fail "B5: the owner (member only) got a namespace" || pass "B5: the owner (member only) gets no tenant namespace"

step "B3. after: the owner is still administrator, same identity, and the probe never failed"
expect "$(can $OWNER $MEMBER '*' '*')" yes "B3: the owner may still do anything"
expect "$(can $OWNER $MEMBER get secrets -n kube-system)" yes "B3: the owner still reads Secrets"
kill "$probepid" >/dev/null 2>&1; probepid=0
n=$(wc -l < "$work/probe.log" | tr -d ' '); bad=$(grep -vc ' yes$' "$work/probe.log" | tr -d ' ')
[ "${n:-0}" -ge 20 ] && expect "$bad" 0 "B2/B3: $n probes during the switch, failures" || fail "the probe ran only $n times"

K apply -f - >/dev/null <<'EOT'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: restactions.templates.krateo.io}
spec:
  group: templates.krateo.io
  scope: Namespaced
  names: {kind: RESTAction, plural: restactions, singular: restaction}
  versions: [{name: v1, served: true, storage: true, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}]
EOT
K wait --for=condition=Established crd/restactions.templates.krateo.io --timeout=60s >/dev/null 2>&1; sleep 3
step "B4. a tenant (group tenant only) in its own namespace and nowhere else"
A=alice; B=bob
for u in $A $B; do
  o=$([ $u = $A ] && echo $B || echo $A)
  echo "   diag $u: rolebinding subjects: $(K -n tenant-$u get rolebinding tenant-composition-rolebinding -o jsonpath='{.subjects}' 2>&1 | head -c 300)"
  echo "   diag $u: can list compositions (core group) in own ns: $(can $u $TENANT list selfservicekrateoes.composition.krateo.io -n tenant-$u); no groups at all: $(K auth can-i get restactions.templates.krateo.io -n tenant-$u --as=$u 2>&1 | head -1)"
  # positive controls: what the onboarding Role gives, in the person's OWN namespace
  expect "$(can $u $TENANT get restactions.templates.krateo.io -n tenant-$u)" yes "B4 control: $u may read restactions in tenant-$u"
  echo "   note: $u on compositiondefinitions in own namespace: $(can $u $TENANT get compositiondefinitions.core.krateo.io -n tenant-$u)"
  # the other direction and everything outside
  expect "$(can $u $TENANT get restactions.templates.krateo.io -n tenant-$o)" no "B4: $u may NOT read restactions in tenant-$o"
  expect "$(can $u $TENANT list pods -n tenant-$o)" no "B4: $u may NOT list pods in tenant-$o"
  expect "$(can $u $TENANT get secrets -n tenant-$u)" no "B4: $u may NOT read Secrets, not even in own namespace"
  expect "$(can $u $TENANT get secrets -n tenant-$o)" no "B4: $u may NOT read Secrets in tenant-$o"
  expect "$(can $u $TENANT get secrets -n kube-system)" no "B4: $u may NOT read Secrets in kube-system"
  expect "$(can $u $TENANT get secrets -n krateo-system)" no "B4: $u may NOT read Secrets in krateo-system"
  expect "$(can $u $TENANT list secrets --all-namespaces)" no "B4: $u may NOT list Secrets cluster-wide"
  expect "$(can $u $TENANT create namespaces)" no "B4: $u may NOT create namespaces"
  expect "$(can $u $TENANT list namespaces)" no "B4: $u may NOT list namespaces cluster-wide"
  expect "$(can $u $TENANT list nodes)" no "B4: $u may NOT list nodes"
  expect "$(can $u $TENANT list pods --all-namespaces)" no "B4: $u may NOT list pods cluster-wide"
  expect "$(can $u $TENANT create rolebindings.rbac.authorization.k8s.io -n tenant-$u)" no "B4: $u may NOT create rolebindings in own namespace"
  expect "$(can $u $TENANT create rolebindings.rbac.authorization.k8s.io -n tenant-$o)" no "B4: $u may NOT create rolebindings in tenant-$o"
  expect "$(can $u $TENANT create clusterrolebindings.rbac.authorization.k8s.io)" no "B4: $u may NOT create clusterrolebindings"
  expect "$(can $u $TENANT '*' '*')" no "B4: $u is not an administrator"
done
echo "   what a tenant CAN do in own namespace (every verb/resource group the Role grants):"
K -n tenant-alice get role tenant-composition-role -o json | python3 -I -c 'import sys,json
for r in json.load(sys.stdin)["rules"]: print("     ", ",".join(r.get("apiGroups",[])) or "core", ",".join(r.get("resources",[]))[:60], ",".join(r.get("verbs",[])))'
echo "   quota and limits:"; K -n tenant-alice get resourcequota tenant-quota -o jsonpath='     {.spec.hard}{"\n"}'

step "B6. what an ordinary tenant (alice, group tenant) may list ACROSS the whole cluster, from the API's own resource list"
# every listable resource the child serves, asked as alice with the authenticated group a real sign-in carries
allowed=""; total=0
for r in $(K api-resources --verbs=list -o name 2>/dev/null); do
  total=$((total+1))
  [ "$(K auth can-i list "$r" --all-namespaces --as=alice --as-group="$TENANT" --as-group=system:authenticated 2>/dev/null | head -1)" = yes ] && allowed="$allowed $r"
done
echo "   $total listable resource types asked; alice may list cluster-wide: [${allowed# }]"
[ "$total" -ge 30 ] && expect "${allowed# }" "" "B6: a tenant may list NO resource cluster-wide ($total types asked)" || fail "B6: only $total resource types were asked, too few to prove anything"
echo "   and in its OWN namespace (what the Role allows to list):"
own=""; for r in $(K api-resources --verbs=list --namespaced=true -o name 2>/dev/null); do
  [ "$(K auth can-i list "$r" -n tenant-alice --as=alice --as-group="$TENANT" --as-group=system:authenticated 2>/dev/null | head -1)" = yes ] && own="$own $r"; done
echo "     [${own# }]"
for who in alice bob; do o=$([ $who = alice ] && echo bob || echo alice)
  expect "$(can $who $TENANT list "$(printf 'roles.rbac.authorization.k8s.io')" -n tenant-$o)" no "B6: $who may NOT list roles in tenant-$o"
  expect "$(can $who $TENANT list configmaps -n tenant-$o)" no "B6: $who may NOT list configmaps in tenant-$o"
  expect "$(can $who $TENANT list events --all-namespaces)" no "B6: $who may NOT list events cluster-wide"
  expect "$(can $who $TENANT list customresourcedefinitions.apiextensions.k8s.io)" no "B6: $who may NOT list CRDs"
  expect "$(can $who $TENANT list clusterroles.rbac.authorization.k8s.io)" no "B6: $who may NOT list clusterroles"
  expect "$(can $who $TENANT list serviceaccounts --all-namespaces)" no "B6: $who may NOT list serviceaccounts cluster-wide"
done

step "B5. carol, in BOTH groups: administrator, and also a namespace"
expect "$(can carol "$MEMBER" '*' '*')" yes "B5: carol with the groups member+tenant may do anything (administrator wins)"
expect "$(can carol "$TENANT" '*' '*')" no "B5 control: with the tenant group alone carol is not administrator"
expect "$(can carol "$MEMBER" get secrets -n kube-system)" yes "B5: carol reads Secrets (administrator)"
K get namespace tenant-carol >/dev/null 2>&1 && pass "B5: carol (member+tenant) has a namespace too" || fail "B5: carol has no namespace"

echo; [ "$fails" = 0 ] && echo "ALL PASSED" || echo "$fails FAILED"
exit $([ "$fails" = 0 ] && echo 0 || echo 1)
