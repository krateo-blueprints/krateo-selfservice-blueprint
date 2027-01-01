#!/usr/bin/env bash
# The network rules between the tenants of a customer platform over their whole life, measured with real traffic: a real vcluster (0.37.9), a CNI that enforces
# NetworkPolicy (Cilium), and this chart rendered against that cluster (helm template --is-upgrade --dry-run=server, so `lookup` reads the live rule).
# The chart's rules are applied the way an update does it: what is rendered is applied, what is no longer rendered is deleted.
#   namespaces inside the customer platform: krateo-system (the platform's own), tenant-alice and team-blue (tenants), shop and books (the customer's own)
#   stages: no key; key; key with shop named; key emptied; an end entry that doesn't fit; the one that fits; key again; emptied again
#   usage: kind-child-tenancy-separation.sh [CHART_DIR]   (default: chart/ of this checkout; another directory shows that a changed chart turns rows red)
# Needs kind, kubectl, helm, docker, jq, yq. Made-up names only; the throw-away cluster is deleted at the end.
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"; src="${1:-$root/chart}"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
busybox="mirror.gcr.io/library/busybox:1.38.0@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5"
name="tenancy-sep-$$"; port=$((20000 + $$ % 10000)); work="$(mktemp -d)"; kc="$work/host"; vkc="$work/child"; fails=0; rows=0; pfpid=0
ok() { echo "PASS  $*"; rows=$((rows+1)); }
bad() { echo "FAIL  $*"; rows=$((rows+1)); fails=$((fails+1)); }
die() { echo "FAIL  setup: $*"; exit 1; }
step() { echo; echo "== $* =="; }
cleanup() { [ "$pfpid" = 0 ] || kill "$pfpid" 2>/dev/null; kind delete cluster --name "$name" --kubeconfig "$kc" >/dev/null 2>&1; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" "$@"; }
V() { local i rc=1; for i in 1 2 3 4 5 6; do kubectl --kubeconfig "$vkc" "$@" && return 0; rc=$?; kubectl --kubeconfig "$vkc" get --raw /readyz >/dev/null 2>&1 && return $rc; sleep 2; done; return $rc; }
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }

step "a cluster, Cilium, a vcluster"
cat > "$work/kind.yaml" <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
networking: {disableDefaultCNI: true, podSubnet: 10.244.0.0/16, serviceSubnet: 10.96.0.0/16}
EOF
kind create cluster --name "$name" --kubeconfig "$kc" --image "$node_image" --config "$work/kind.yaml" >/dev/null 2>&1 || die "kind"
for f in "$root"/chart/ci/crds/*.yaml; do K apply --server-side --force-conflicts -f "$f" >/dev/null || die "CRDs"; done
K wait --for=condition=Established crd --all --timeout=120s >/dev/null || die "CRDs not established"
K create namespace tenant-up >/dev/null; K label namespace tenant-up identity.krateo.io/access=none >/dev/null  # no account id is recorded here, so no membership is written
K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null || die "the stand-in profile"
K delete storageclass zzz-ci-default --ignore-not-found >/dev/null
helm --kubeconfig "$kc" upgrade --install cilium cilium --repo https://helm.cilium.io --version 1.16.5 -n kube-system --set ipam.mode=kubernetes --set operator.replicas=1 --wait --timeout 8m >"$work/log" 2>&1 || { tail -5 "$work/log"; die "cilium"; }
K wait --for=condition=Ready node --all --timeout=300s >/dev/null || die "node"
printf 'controlPlane: {statefulSet: {resources: {requests: {cpu: 100m, memory: 256Mi}}}}\n' > "$work/vc.yaml"
helm --kubeconfig "$kc" upgrade --install up vcluster --repo https://charts.loft.sh --version 0.37.9 -n tenant-up -f "$work/vc.yaml" --wait --timeout 8m >"$work/log" 2>&1 || { tail -5 "$work/log"; die "vcluster"; }
waitFor 300 K -n tenant-up get secret vc-up || die "no kubeconfig of the vcluster"
( trap 'kill $! 2>/dev/null; exit' TERM; while true; do kubectl --kubeconfig "$kc" -n tenant-up port-forward svc/up $port:443 >/dev/null 2>&1 & wait $!; sleep 1; done ) & pfpid=$!
K -n tenant-up get secret vc-up -o jsonpath='{.data.config}' | base64 -d | sed -e '/certificate-authority-data/d' -e 's#server: .*#server: https://127.0.0.1:'"$port"'\n    insecure-skip-tls-verify: true#' > "$vkc"
waitFor 180 V get namespaces || die "the vcluster doesn't answer"
for n in krateo-system tenant-alice team-blue shop books; do
  V create namespace "$n" >/dev/null 2>&1
  V -n "$n" run web --image="$busybox" --restart=Never --port=8080 -- sh -c 'echo hello > /tmp/index.html && exec httpd -f -p 8080 -h /tmp' >/dev/null || die "pod in $n"
done
declare -A IP
for n in krateo-system tenant-alice team-blue shop books; do
  V -n "$n" wait --for=condition=Ready pod/web --timeout=240s >/dev/null || die "pod in $n not Ready"; IP[$n]="$(V -n "$n" get pod web -o jsonpath='{.status.podIP}')"; [ -n "${IP[$n]}" ] || die "no address in $n"
  # what the main cluster generates for every namespace that isn't in tenant-onboarding's list: the traffic inside that one namespace
  [ "$n" = krateo-system ] || K apply -f - >/dev/null <<EOF || die "own-namespace rule of $n"
{"apiVersion":"networking.k8s.io/v1","kind":"NetworkPolicy","metadata":{"name":"tenant-ns-up.$n","namespace":"tenant-up"},"spec":{"podSelector":{"matchLabels":{"vcluster.loft.sh/namespace":"$n","vcluster.loft.sh/managed-by":"up"}},
"policyTypes":["Ingress","Egress"],"ingress":[{"from":[{"podSelector":{"matchLabels":{"vcluster.loft.sh/namespace":"$n","vcluster.loft.sh/managed-by":"up"}}}]}],"egress":[{"to":[{"podSelector":{"matchLabels":{"vcluster.loft.sh/namespace":"$n","vcluster.loft.sh/managed-by":"up"}}}]}]}}
EOF
done

step "the chart"
cp -R "$src" "$work/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' "$work/chart/Chart.yaml"; rm -f "$work/chart/Chart.yaml.bak"
TI='{"enabled":true,"podCIDRs":["10.244.0.0/16"],"serviceCIDRs":["10.96.0.0/16"],"nodeResolverCIDRs":["127.0.0.11/32"],"apiServerEgress":"port","apiServerPorts":[6443,8443]}'
RULE=up-tenant-isolation-tenants
# The key has an effect only where the customer platform signs its people in through the main platform (made-up addresses, nothing calls them).
K -n krateo-system patch configmap selfservice-platform --type merge -p '{"data":{"parent-sso-enabled":"true","parent-sso-issuer":"https://keycloak.ci.example.test/realms/krateo","parent-sso-realm":"krateo","parent-sso-client-configuration":"keycloak-admin","parent-sso-group-configuration":"keycloak-admin-groups","parent-sso-hook-url":"https://keycloak-admin.ci.example.test","parent-sso-hook-realm":"krateo-hook","parent-sso-hook-client-id":"identity-lifecycle","parent-sso-hook-secret":"identity-lifecycle-idp","parent-sso-hook-secret-key":"clientSecret","parent-sso-step-up-flow-alias":"krateo-portal-stepup"}}' >/dev/null || die "the sign-in keys"
update() { # <child-tenancy-tenants> <child-tenancy-own-namespaces> <child-tenancy-ended>: set the keys, render, apply, delete what is no longer rendered
  K -n krateo-system patch configmap selfservice-platform --type merge -p "$(jq -nc --arg ti "$TI" --arg t "$1" --arg o "$2" --arg e "$3" '{data:{"tenant-isolation":$ti,"child-tenancy-tenants":$t,"child-tenancy-own-namespaces":$o,"child-tenancy-ended":$e}}')" >/dev/null || die "keys"
  K apply -f "$root/chart/ci/profile-objects.yaml" --dry-run=client -o json | jq -c '.items[] | select(.kind == "StorageClass")' | K apply -f - >/dev/null 2>&1
  helm --kubeconfig "$kc" template up "$work/chart" --is-upgrade --dry-run=server -n tenant-up -f "$work/chart/ci/render-values.yaml" --set instanceName=up --set datastore=sqlite \
    -s templates/networkpolicy.yaml -s templates/networkpolicy-assistants.yaml > "$work/np.yaml" 2> "$work/np.err" || { head -5 "$work/np.err"; die "the chart doesn't render"; }
  K delete storageclass zzz-ci-default --ignore-not-found >/dev/null
  K apply -f "$work/np.yaml" >/dev/null || die "apply"
  local have want p; want=" $(yq -N '.metadata.name' "$work/np.yaml" | tr '\n' ' ') "
  for p in $(K -n tenant-up get networkpolicy -o json | jq -r '.items[].metadata.name | select(startswith("tenant-ns-") | not)'); do case "$want" in *" $p "*) ;; *) K -n tenant-up delete networkpolicy "$p" >/dev/null;; esac; done
  sleep 15
}
uid() { K -n tenant-up get networkpolicy "$RULE" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
note() { K -n tenant-up get networkpolicy "$RULE" -o json 2>/dev/null | jq -r --arg k "krateo.io/separation$1" '.metadata.annotations[$k] // ""'; }
get() { V -n "$1" exec web -- wget -q -O- -T 4 "http://${IP[$2]}:8080/" 2>/dev/null | grep -c '^hello$'; }
open() { local i; for i in 1 2 3 4 5 6; do [ "$(get "$2" "$3")" = 1 ] && { ok "$1: $2 reaches $3"; return; }; sleep 3; done; bad "$1: $2 doesn't reach $3"; }
shut() { local i; for i in 1 2 3; do [ "$(get "$2" "$3")" = 0 ] || { bad "$1: $2 reaches $3"; return; }; done
  [ "$(get "$2" "$2")" = 1 ] && ok "$1: $2 doesn't reach $3 (control: it reaches itself)" || bad "$1: $2 reaches nothing, not even itself: the row says nothing"; }
same() { [ "$2" = "$3" ] && ok "$1" || bad "$1 (got '$2', want '$3')"; }
apart() { shut "$1" tenant-alice team-blue; shut "$1" team-blue tenant-alice; shut "$1" tenant-alice krateo-system; shut "$1" krateo-system team-blue; }

step "1. without the key: one rule for every pod"
update "" "" ""
same "no key: there is no rule of the tenants" "$(uid)" ""
open "no key" tenant-alice team-blue; open "no key" shop krateo-system; open "no key" shop books

step "2. the key names the platform: every namespace that isn't the platform's own is a tenant"
update up.up "" ""; u1="$(uid)"; [ -n "$u1" ] || bad "key: the rule of the tenants exists"
apart "key"; shut "key" shop krateo-system; shut "key" shop books

step "3. shop is named: it keeps its traffic with the platform, and nothing opens between it and a tenant"
update up.up "up.up/shop, up.up/team-blue, up.up/tenant-alice" ""
open "shop named" shop krateo-system; open "shop named" krateo-system shop; apart "shop named"
for t in tenant-alice team-blue; do shut "shop named" shop "$t"; shut "shop named" "$t" shop; done
shut "shop named" shop books; shut "shop named" books shop
same "the tenants' areas in the same key are not used, and the rule says so" "$(note -ignored-namespaces)" "up.up/team-blue, up.up/tenant-alice"
out="$("$root/hack/check-platform-namespaces.sh" tenant-up "$kc" 2>&1)"
case "$out" in *"not used in child-tenancy-own-namespaces: up.up/team-blue, up.up/tenant-alice"*) ok "check-platform-namespaces.sh says it too";; *) bad "check-platform-namespaces.sh says: $out";; esac
case " $(printf '%s\n' "$out" | grep -vE '^(note|namespaces)' | tr '\n' ' ') " in *" books "*) case "$out" in *shop*) bad "check-platform-namespaces.sh still names shop: $out";; *) ok "check-platform-namespaces.sh names books and no longer shop";; esac;; *) bad "check-platform-namespaces.sh doesn't name books: $out";; esac

step "4. the key is emptied: the rules stay"
update "" "up.up/shop" ""
apart "key emptied"; open "key emptied" shop krateo-system; shut "key emptied" shop team-blue; shut "key emptied" team-blue shop
same "key emptied: it is the same rule" "$(uid)" "$u1"; same "key emptied: the rule gives the entry that ends it" "$(note -end-entry)" "up.up/$u1"

step "5. an end entry that doesn't fit, then the one that fits"
update "" "" "up.up/00000000-0000-4000-8000-000000000000"
apart "wrong entry"; same "wrong entry: the rule names it" "$(note -ignored-entries)" "up.up/00000000-0000-4000-8000-000000000000"
update "" "" "up.up/$u1"
same "right entry: the rule of the tenants is gone" "$(uid)" ""; open "right entry" tenant-alice team-blue; open "right entry" shop books

step "6. the key again, the old end entry still written; then emptied again: the old entry ends nothing"
update up.up "" "up.up/$u1"; u2="$(uid)"; [ -n "$u2" ] && [ "$u2" != "$u1" ] && ok "key again: a new rule with a new uid" || bad "key again: uid '$u2', before '$u1'"
apart "key again"
update "" "" "up.up/$u1"
apart "emptied again"; same "emptied again: the entry to write is the new one" "$(note -end-entry)" "up.up/$u2"

echo; echo "rows: $rows, failed: $fails"; [ "$fails" = 0 ] && echo "ALL PASSED"; exit $((fails > 0))
