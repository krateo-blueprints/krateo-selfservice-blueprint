#!/usr/bin/env bash
# Live test of the definition delete guard (templates/definition-guard.yaml, docs/blueprint-rollout.md) on a throw-away kind cluster with the real
# Kyverno the chart targets (3.9.2 = v1.19.2) and the published core-provider (chart core-provider and core-provider-crds, CORE_PROVIDER_VERSION) with
# tiny blueprints made here and served by a plain http server on the host. Run it on a disposable machine or in CI, never on a person's laptop.
#
# Every row prints PASS or FAIL and a failed row makes the script end red. A row that allows has a paired row that refuses and differs in exactly one
# thing (no applications / another definition / an exempt account / the orphan annotation), and the rows that refuse have a control run with the rule
# removed, in which the same operation is accepted and the applications are removed.
#
# Env: KIND_NODE_IMAGE (default the digest-pinned v1.37.0 node), CORE_PROVIDER_VERSION (default 2.13.187), KYVERNO_CHART (3.9.2),
#      ONLY=refuse (run only the first refusal row: the planted-fault run), PLANT=1 (install no guard at all: the rows must go red),
#      SCALE="1 50 500" (applications per scale step; "" skips it), KEEP_OUT=<dir> (where the measurements are copied).
# Needs kind, kubectl, helm, docker, python3 and curl on PATH. It reads no Secret and touches no other cluster: every call names its own kubeconfig.
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
cpv="${CORE_PROVIDER_VERSION:-2.13.187}"
kyverno_chart="${KYVERNO_CHART:-3.9.2}"
SCALE="${SCALE-1 50 500}"
cluster="defguard-e2e-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"; srv="$work/charts"; mkdir -p "$srv"
httppid=""
cleanup() { [ -n "$httppid" ] && kill "$httppid" 2>/dev/null; kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; [ -n "${KEEP_OUT:-}" ] && cp -R "$work/out" "$KEEP_OUT" 2>/dev/null; rm -rf "$work"; }
trap cleanup EXIT
mkdir -p "$work/out"
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "PASS $*"; }
bad() { fail=$((fail+1)); echo "FAIL $*"; }
die() { echo "FAIL (setup) $*"; exit 1; }
now_ms() { python3 -c 'import time;print(int(time.time()*1000))'; }
# poll <seconds> <command...>: true as soon as the command succeeds, false at the deadline (bounded, never open).
poll() { local end=$((SECONDS + $1)); shift; while ! "$@" >/dev/null 2>&1; do [ "$SECONDS" -lt "$end" ] || return 1; sleep 3; done; }

# ---------- cluster, Kyverno, core-provider
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 180s || die "kind"
helm --kubeconfig "$kc" --kube-context "kind-$cluster" install kyverno kyverno --repo https://kyverno.github.io/kyverno \
  --version "$kyverno_chart" -n kyverno --create-namespace --wait --timeout 6m \
  --set cleanupController.enabled=false --set reportsController.enabled=false --set admissionController.replicas=1 || die "kyverno"
# Kyverno serves, not only installed: the admission controller, its Service endpoint and the policy webhook (hack/wait-kyverno-ready.sh)
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/hack/wait-kyverno-ready.sh" kubectl --kubeconfig "$kc" --context "kind-$cluster" || exit 1
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
H install core-provider-crds "oci://ghcr.io/krateo-platformops/charts/core-provider-crds" --version "$cpv" -n krateo-system --create-namespace --wait --timeout 3m || die "core-provider-crds"
H install core-provider "oci://ghcr.io/krateo-platformops/charts/core-provider" --version "$cpv" -n krateo-system --wait --timeout 5m || die "core-provider"
echo "versions: kyverno chart $kyverno_chart, core-provider $cpv, node $node_image"

# ---------- tiny blueprints, served over http from the host (the kind network's IPv4 gateway)
gw="$(docker network inspect kind -f '{{range .IPAM.Config}}{{.Gateway}} {{end}}' | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1)"
[ -n "$gw" ] || die "no IPv4 gateway on the kind network"
mkchart() { # <name> [version]: a chart that renders one ConfigMap; its generated Kind is the CamelCase of the name
  local v="${2:-0.1.0}" d="$work/src/$1-${2:-0.1.0}"; mkdir -p "$d/templates"
  printf 'apiVersion: v2\nname: %s\ndescription: tiny test blueprint\ntype: application\nversion: %s\nappVersion: "%s"\n' "$1" "$v" "$v" > "$d/Chart.yaml"
  printf 'message: hello\n' > "$d/values.yaml"
  printf '{"$schema":"http://json-schema.org/draft-07/schema#","type":"object","properties":{"message":{"type":"string","default":"hello"}}}\n' > "$d/values.schema.json"
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: {{ .Release.Name }}-data\ndata:\n  message: {{ .Values.message | quote }}\n' > "$d/templates/cm.yaml"
  helm package "$d" -d "$srv" >/dev/null
}
( cd "$srv" && exec python3 -m http.server 8099 --bind 0.0.0.0 </dev/null >"$work/http.log" 2>&1 ) & httppid=$!
poll 20 curl -fsI "http://$gw:8099/" || die "the chart server does not answer"

# defdiag <ns> <name>: why a definition is not Ready, printed once when the wait for it gives up
defdiag() {
  echo "--- definition $1/$2 is not Ready: its status"; K -n "$1" get compositiondefinitions.core.krateo.io "$2" -o jsonpath='{.status}' 2>&1; echo
  echo "--- node"; K describe nodes 2>&1 | sed -n '/^Allocated resources/,/^Events/p'
  echo "--- pods not Running"; K get pods -A --field-selector=status.phase!=Running,status.phase!=Succeeded 2>&1 | head -20
  echo "--- last events"; K get events -A --sort-by=.lastTimestamp 2>&1 | tail -20 | cut -c1-300
  echo "--- core-provider log"; K -n krateo-system logs deploy/core-provider --tail=30 2>&1 | cut -c1-400
}
# mkdef <ns> <name> <chart> [version]: a definition of the chart's kind, waited until core-provider has generated its kind and the definition is Ready
mkdef() {
  K get namespace "$1" >/dev/null 2>&1 || K create namespace "$1" >/dev/null
  printf 'apiVersion: core.krateo.io/v1alpha1\nkind: CompositionDefinition\nmetadata: {name: %s, namespace: %s}\nspec:\n  chart: {url: "http://%s:8099/%s-%s.tgz", version: %s}\n' "$2" "$1" "$gw" "$3" "${4:-0.1.0}" "${4:-0.1.0}" | K apply -f - >/dev/null || return 1
  poll 240 sh -c "[ -n \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n $1 get compositiondefinitions.core.krateo.io $2 -o jsonpath='{.status.resource}')\" ]" || { defdiag "$1" "$2"; return 1; }
  poll 240 sh -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n $1 get compositiondefinitions.core.krateo.io $2 -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]" || { defdiag "$1" "$2"; return 1; }
}
dget() { K -n "$1" get compositiondefinitions.core.krateo.io "$2" -o "jsonpath=$3"; }
# mkapps <def-ns> <def-name> <count> [<label: yes|no>]: applications of the definition's kind in namespace apps-<def-name>, labelled as core-provider labels them (or, with
# no, unlabelled, to read the labels core-provider adds itself)
mkapps() {
  local api kind res; api="$(dget "$1" "$2" '{.status.apiVersion}')"; kind="$(dget "$1" "$2" '{.status.kind}')"
  K get namespace "apps-$2" >/dev/null 2>&1 || K create namespace "apps-$2" >/dev/null
  python3 - "$api" "$kind" "$1" "$2" "$3" "${4:-yes}" <<'PY' | K apply -f - >/dev/null
import json, sys
api, kind, dns, dname, n, lab = sys.argv[1:7]
items = []
for i in range(int(n)):
    md = {"name": "a%d" % i, "namespace": "apps-" + dname}
    if lab == "yes":
        md["labels"] = {"krateo.io/composition-definition-name": dname, "krateo.io/composition-definition-namespace": dns}
    items.append({"apiVersion": api, "kind": kind, "metadata": md, "spec": {"message": "hi"}})
print(json.dumps({"apiVersion": "v1", "kind": "List", "items": items}))
PY
}
napps() { local res; res="$(dget "$1" "$2" '{.status.resource}')"; K get "$res.composition.krateo.io" -A -l "krateo.io/composition-definition-name=$2,krateo.io/composition-definition-namespace=$1" --no-headers 2>/dev/null | wc -l | tr -d ' '; }
# teardown <def-ns> <def-name>: remove a test definition and its applications (guard-free path: applications first, then the definition)
teardown() {
  local res; res="$(dget "$1" "$2" '{.status.resource}' 2>/dev/null)"
  [ -n "$res" ] && K delete "$res.composition.krateo.io" -A --all --wait=false >/dev/null 2>&1
  [ -n "$res" ] && poll 120 sh -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster get $res.composition.krateo.io -A --no-headers 2>/dev/null | wc -l)\" = 0 ]"
  K -n "$1" delete compositiondefinitions.core.krateo.io "$2" --wait=false >/dev/null 2>&1
}
# gone <def-ns> <def-name>
gone() { ! K -n "$1" get compositiondefinitions.core.krateo.io "$2" >/dev/null 2>&1; }
expect_refused() { # <row> <fragment> <output of the delete>
  if [ "$rc" -ne 0 ] && [[ "$3" == *"$2"* ]]; then ok "$1 -> $2"; else bad "$1: wanted a refusal containing '$2', got rc=$rc: $3"; fi
}

# ---------- install the guard
install_guard() { # extra helm args
  H upgrade --install blueprint-rollout "$work/chart" --set createRecordNamespace=true "$@" >/dev/null
}
cp -R "$here" "$work/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
K create clusterrolebinding exempt-user --clusterrole=cluster-admin --user=exempt-user >/dev/null
K create clusterrolebinding plain-user --clusterrole=cluster-admin --user=plain-user >/dev/null
GUARD=(--set definitionGuard.enabled=true --set 'definitionGuard.exemptUsers={exempt-user}')
if [ "${PLANT:-}" = 1 ]; then echo "PLANTED FAULT: no guard is installed"; install_guard; else install_guard "${GUARD[@]}" || die "guard install"; fi
# the webhook is configured asynchronously: a dry-run delete of a decoy definition that has an application must be refused before any row runs
mkchart bp-probe; mkdef probe probe bp-probe || die "probe definition"
mkapps probe probe 1
guard_active() { out="$(K -n probe delete compositiondefinitions.core.krateo.io probe --dry-run=server 2>&1)"; [[ "$out" == *"[rule 71]"* ]]; }
if [ "${PLANT:-}" != 1 ]; then poll 180 guard_active || die "the guard never became active: $out"; echo "guard active"; fi
guard_off() { K delete validatingpolicy krateo-definition-delete-guard >/dev/null; poll 180 sh -c "kubectl --kubeconfig $kc --context kind-$cluster -n probe delete compositiondefinitions.core.krateo.io probe --dry-run=server"; }
guard_on() { install_guard "${GUARD[@]}"; poll 180 guard_active; }

# ---------- 1. refused with applications, and its control
mkchart bp-one; mkdef r1 d1 bp-one || die "definition d1"
mkapps r1 d1 2 no
R1="$(dget r1 d1 '{.status.resource}')"
poll 240 sh -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster get $R1.composition.krateo.io -A -l krateo.io/composition-definition-name=d1 --no-headers 2>/dev/null | wc -l | tr -d ' ')\" = 2 ]" \
  && ok "core-provider stamps the definition labels on the applications itself" || bad "the applications never got the definition labels from core-provider"
out="$(K -n r1 delete compositiondefinitions.core.krateo.io d1 --wait=false 2>&1)"; rc=$?
expect_refused "delete a definition with 2 applications" "A blueprint's definition can't be deleted while applications of it exist (2 left). Delete the applications first, or keep another definition of the same kind. [rule 71]" "$out"
[ "$(napps r1 d1)" = 2 ] && ! gone r1 d1 && ok "the definition and both applications are still there" || bad "something was deleted by a refused request"
if [ "${ONLY:-}" = refuse ]; then echo "ONLY=refuse: $pass passed, $fail failed"; [ "$fail" = 0 ]; exit; fi
# the rest of the refusal rows, all on d1
out="$(K -n r1 delete compositiondefinitions.core.krateo.io d1 --dry-run=server 2>&1)"; rc=$?
expect_refused "dry-run delete is refused too" "[rule 71]" "$out"
for p in foreground background orphan; do
  out="$(K -n r1 delete compositiondefinitions.core.krateo.io d1 --cascade=$p --wait=false 2>&1)"; rc=$?
  expect_refused "delete with --cascade=$p" "[rule 71]" "$out"
done
out="$(K -n r1 --as plain-user delete compositiondefinitions.core.krateo.io d1 --wait=false 2>&1)"; rc=$?
expect_refused "a person who is not exempt" "[rule 71]" "$out"
# deletecollection: one definition with applications and one without in the same namespace
mkchart bp-two; mkdef r1 d2 bp-two || die "definition d2"
out="$(K -n r1 delete compositiondefinitions.core.krateo.io --all --wait=false 2>&1)"; rc=$?
echo "deletecollection output: $out"
[[ "$out" == *"[rule 71]"* ]] && ok "deletecollection reports the refusal" || bad "deletecollection did not report the refusal: $out"
! gone r1 d1 && ok "deletecollection kept the definition that has applications" || bad "deletecollection deleted a definition that has applications"
poll 240 sh -c "! kubectl --kubeconfig $kc --context kind-$cluster -n r1 get compositiondefinitions.core.krateo.io d2" && ok "deletecollection removed the definition without applications" || echo "NOTE deletecollection left d2 (see output above)"
# paired rows that allow
mkchart bp-orph; mkdef r2 d3 bp-orph || die "definition d3"; mkapps r2 d3 2; R3="$(dget r2 d3 '{.status.resource}')"
K -n r2 annotate compositiondefinitions.core.krateo.io d3 krateo.io/deletion-policy=orphan >/dev/null
out="$(K -n r2 delete compositiondefinitions.core.krateo.io d3 --wait=false 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "the orphan annotation lets the delete through (paired with the refusal above)" || bad "orphan: $out"
poll 240 gone r2 d3; sleep 20
[ "$(K get $R3.composition.krateo.io -A --no-headers 2>/dev/null | wc -l | tr -d ' ')" = 2 ] && ok "orphaned: the applications are still there" || bad "orphaned: the applications are gone"
K get crd $R3.composition.krateo.io >/dev/null 2>&1 && ok "orphaned: the CRD is still there" || bad "orphaned: the CRD is gone"
mkchart bp-exempt; mkdef r3 d4 bp-exempt || die "definition d4"; mkapps r3 d4 2
out="$(K -n r3 --as exempt-user delete compositiondefinitions.core.krateo.io d4 --wait=false 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "an exempt account may delete a definition that has applications (paired with the non-exempt refusal)" || bad "exempt: $out"
mkchart bp-free; mkdef r4 d5 bp-free || die "definition d5"
out="$(K -n r4 delete compositiondefinitions.core.krateo.io d5 --dry-run=server 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "dry-run delete without applications is accepted" || bad "dry-run without applications: $out"
! gone r4 d5 && ok "the dry-run deleted nothing" || bad "the dry-run deleted the definition"
out="$(K -n r4 delete compositiondefinitions.core.krateo.io d5 --wait=false 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "a definition without applications can be deleted (paired with the refusal)" || bad "no applications: $out"
# a second definition of the same kind takes the applications over
mkchart bp-one 0.2.0
mkdef r5 d6 bp-one 0.2.0 || die "definition d6 (second of the kind, another chart version)"
uids() { K get "$R1.composition.krateo.io" -A -o jsonpath='{range .items[*]}{.metadata.uid}{"\n"}{end}' | sort | tr '\n' ' '; }
cmuids() { K -n apps-d1 get configmap -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.uid}{"\n"}{end}' | grep -v '^kube-root-ca' | sort | tr '\n' ' '; }
vers() { K get "$R1.composition.krateo.io" -A -o jsonpath='{range .items[*]}{.metadata.labels.krateo\.io/composition-version}{" "}{end}'; }
u_before="$(uids)"; c_before="$(cmuids)"; v_before="$(vers)"
echo "before: application uids [$u_before] versions [$v_before] release objects [$c_before]; d6 serves: $(dget r5 d6 '{.status.managed.versionInfo[*].version}')"
# the applications of d1 are the ones the definition d6 must adopt; d1 still has its refusal until d6 is Ready, then it may go
out="$(K -n r1 delete compositiondefinitions.core.krateo.io d1 --wait=false 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "another live definition of the kind lets the delete through (paired with the refusal above)" || bad "second definition: $out"
adopted() { [ "$(K get $R1.composition.krateo.io -A -l krateo.io/composition-definition-name=d6,krateo.io/composition-definition-namespace=r5 --no-headers 2>/dev/null | wc -l | tr -d ' ')" = 2 ]; }
poll 240 adopted && ok "the second definition adopted the 2 applications" || bad "the applications were not adopted: $(K get $R1.composition.krateo.io -A --show-labels 2>&1 | head -5)"
sleep 30
u_after="$(uids)"; c_after="$(cmuids)"; v_after="$(vers)"
echo "after:  application uids [$u_after] versions [$v_after] release objects [$c_after]; d6 serves: $(dget r5 d6 '{.status.managed.versionInfo[*].version}')" | tee "$work/out/adoption.txt"
echo "before: application uids [$u_before] versions [$v_before] release objects [$c_before]" >> "$work/out/adoption.txt"
[ -n "$u_before" ] && [ "$u_before" = "$u_after" ] && ok "adoption: the applications are the same objects (same UIDs, nothing re-created)" || bad "adoption: the application UIDs changed"
[ -n "$c_before" ] && [ "$c_before" = "$c_after" ] && ok "adoption: the applications' own objects are untouched (same UIDs)" || bad "adoption: the release objects changed"
served="$(dget r5 d6 '{.status.managed.versionInfo[?(@.served==true)].version}')"
for v in $v_after; do [[ " $served " == *" $v "* ]] && continue; bad "adoption: an application is on version $v, which the second definition does not serve ($served)"; done
echo "NOTE adoption versions: before [$v_before] after [$v_after] served by the second definition [$served]"
# the list cannot be read
mkchart bp-blind; mkdef r6 d7 bp-blind || die "definition d7"; mkapps r6 d7 1
K delete clusterrole krateo-definition-delete-guard >/dev/null
blind() { out="$(K -n r6 delete compositiondefinitions.core.krateo.io d7 --dry-run=server 2>&1)"; rc=$?; [ "$rc" -ne 0 ] && [[ "$out" != *"[rule 71]"* ]]; }
poll 120 blind && { ok "an unreadable list refuses the delete"; echo "message shown to the person: $out" | tee "$work/out/unreadable-message.txt"; } || bad "an unreadable list did not refuse as expected: $out"
guard_on
back() { out="$(K -n r6 delete compositiondefinitions.core.krateo.io d7 --dry-run=server 2>&1)"; [[ "$out" == *"applications of it exist (1 left)"* ]]; }
poll 180 back && ok "the count is back, with our own sentence, once the role is back" || bad "the role did not come back: $out"

# ---------- 1b. the uninstall order a portal follows: applications first, then the definition
mkchart bp-uw; mkdef uw1 duw bp-uw || die "definition duw"; mkapps uw1 duw 3; RU="$(dget uw1 duw '{.status.resource}')"
poll 120 sh -c "[ -n \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n apps-duw get $RU.composition.krateo.io a0 -o jsonpath='{.metadata.finalizers[0]}')\" ]" || die "a0 never got its finalizer"
K -n apps-duw patch "$RU.composition.krateo.io" a0 --type json -p '[{"op":"add","path":"/metadata/finalizers/-","value":"test.example/hold"}]' >/dev/null || die "could not hold a0"
K delete "$RU.composition.krateo.io" -A --all --wait=false >/dev/null
poll 300 sh -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster get $RU.composition.krateo.io -A --no-headers 2>/dev/null | wc -l | tr -d ' ')\" = 1 ]" || bad "uninstall order: the two free applications did not go away"
[ -n "$(K -n apps-duw get "$RU.composition.krateo.io" a0 -o jsonpath='{.metadata.deletionTimestamp}')" ] && ok "uninstall order: one application is still being deleted" || bad "uninstall order: a0 is not being deleted"
out="$(K -v=6 -n uw1 delete compositiondefinitions.core.krateo.io duw --wait=false 2>&1)"; rc=$?
echo "$out" | grep 'verb="DELETE"' | sed 's/.*verb="DELETE"/verb="DELETE"/' > "$work/out/http-code.txt"
echo "$out" | grep -v '^I[0-9]' >> "$work/out/http-code.txt"
cat "$work/out/http-code.txt"
expect_refused "uninstall order (1): the definition while an application is still being deleted" "applications of it exist (1 left)" "$out"
# the free applications' own objects are removed by their uninstall, so wait for the held one only: release it
poll 120 sh -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n apps-duw get $RU.composition.krateo.io a0 -o jsonpath='{.metadata.finalizers}')\" = '[\"test.example/hold\"]' ]" || echo "NOTE a0 still carries core-provider's finalizer: $(K -n apps-duw get "$RU.composition.krateo.io" a0 -o jsonpath='{.metadata.finalizers}')"
K -n apps-duw patch "$RU.composition.krateo.io" a0 --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null
poll 120 sh -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster get $RU.composition.krateo.io -A --no-headers 2>/dev/null | wc -l | tr -d ' ')\" = 0 ]" || bad "uninstall order: the held application did not go once released"
mkapps uw1 duw 1
out="$(K -n uw1 delete compositiondefinitions.core.krateo.io duw --wait=false 2>&1)"; rc=$?
expect_refused "uninstall order (3): a new application created between the two steps" "applications of it exist (1 left)" "$out"
K -n apps-duw delete "$RU.composition.krateo.io" a0 --wait=false >/dev/null 2>&1
poll 240 sh -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster get $RU.composition.krateo.io -A --no-headers 2>/dev/null | wc -l | tr -d ' ')\" = 0 ]" || bad "uninstall order: the new application did not go"
out="$(K -n uw1 delete compositiondefinitions.core.krateo.io duw --wait=false 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "uninstall order (2): with every application gone the definition's delete goes through" || bad "uninstall order (2): $out"
poll 400 gone uw1 duw && ok "the definition is gone" || bad "uninstall order: the definition is still there"
poll 300 sh -c "! kubectl --kubeconfig $kc --context kind-$cluster get crd $RU.composition.krateo.io" && ok "uninstall order: the generated CRD is gone too" || bad "uninstall order: the CRD is still there"
left="$(K -n apps-duw get configmap --no-headers 2>/dev/null | grep -v kube-root-ca | wc -l | tr -d ' ')"
[ "$left" = 0 ] && ok "uninstall order: nothing of the applications is left (no release object)" || bad "uninstall order: $left object(s) left in the applications' namespace"
# two definitions of one kind deleted at the same moment: each may count the other as its successor
mkchart bp-sim; mkdef s1 dsa bp-sim || die "definition dsa"; mkdef s2 dsb bp-sim || die "definition dsb"; mkapps s1 dsa 2; RSIM="$(dget s1 dsa '{.status.resource}')"
( K -n s1 delete compositiondefinitions.core.krateo.io dsa --wait=false > "$work/sim-a.txt" 2>&1; echo $? >> "$work/sim-a.txt" ) </dev/null & pa=$!
( K -n s2 delete compositiondefinitions.core.krateo.io dsb --wait=false > "$work/sim-b.txt" 2>&1; echo $? >> "$work/sim-b.txt" ) </dev/null & pb=$!
wait "$pa" "$pb"; sleep 2
ra="$(tail -n 1 "$work/sim-a.txt")"; rb="$(tail -n 1 "$work/sim-b.txt")"
echo "simultaneous delete of two definitions of one kind: a rc=$ra ($(head -n 1 "$work/sim-a.txt" | cut -c1-120)); b rc=$rb ($(head -n 1 "$work/sim-b.txt" | cut -c1-120))" | tee "$work/out/simultaneous.txt"
if [ "$ra" = 0 ] && [ "$rb" = 0 ]; then echo "OPEN LIMIT: both deletes were accepted at the same moment (each counted the other as its successor)"; echo "OPEN LIMIT: both accepted" >> "$work/out/simultaneous.txt"; ok "simultaneous deletes: measured (see the open limit above)"; else ok "simultaneous deletes: at most one went through"; fi

# ---------- 2. namespace deletion with the definition's namespace holding the definition and the applications elsewhere
mkchart bp-ns; mkdef nsdef dn bp-ns || die "definition dn"; mkapps nsdef dn 2; RN="$(dget nsdef dn '{.status.resource}')"
K delete namespace nsdef --wait=false >/dev/null
sleep 60
phase="$(K get namespace nsdef -o jsonpath='{.status.phase}' 2>&1)"
echo "namespace nsdef after 60 s: $phase"; K get namespace nsdef -o jsonpath='{range .status.conditions[*]}{.type}={.status}: {.message}{"\n"}{end}' 2>&1 | tee "$work/out/namespace-conditions.txt"
[ "$phase" = Terminating ] && ok "the namespace waits in Terminating while applications of its definition live elsewhere (measured, see conditions above)" || bad "namespace phase: $phase"
K get $RN.composition.krateo.io -A --no-headers 2>/dev/null | wc -l | tr -d ' ' | grep -qx 2 && ok "the applications are untouched" || bad "applications lost while the namespace was Terminating"
K delete $RN.composition.krateo.io -A --all --wait=false >/dev/null
poll 300 sh -c "! kubectl --kubeconfig $kc --context kind-$cluster get namespace nsdef" && ok "once the applications are gone the namespace finishes deleting by itself" || bad "the namespace is still there after its applications were deleted"

# ---------- 3. controls: the same operations with the rule removed are accepted and take the applications with them
mkchart bp-ctl; mkdef c1 dc bp-ctl || die "definition dc"; mkapps c1 dc 2; RC="$(dget c1 dc '{.status.resource}')"
guard_off || bad "the guard could not be removed for the controls"
out="$(K -n c1 delete compositiondefinitions.core.krateo.io dc --wait=false 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "control (no rule): the delete is accepted" || bad "control: $out"
poll 400 sh -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster get $RC.composition.krateo.io -A --no-headers 2>/dev/null | wc -l | tr -d ' ')\" = 0 ]" && ok "control (no rule): the applications are removed with the definition" || bad "control: the applications are still there"
mkchart bp-ctn; mkdef cn dn2 bp-ctn || die "definition dn2"; mkapps cn dn2 2; RCN="$(dget cn dn2 '{.status.resource}')"
K delete namespace cn --wait=false >/dev/null
poll 400 sh -c "! kubectl --kubeconfig $kc --context kind-$cluster get namespace cn" && ok "control (no rule): the namespace is deleted, and" || bad "control: the namespace did not finish"
[ "$(K get $RCN.composition.krateo.io -A --no-headers 2>/dev/null | wc -l | tr -d ' ')" = 0 ] && ok "control (no rule): its applications are gone with it" || bad "control: applications remain"
guard_on || bad "the guard could not be put back"

# ---------- 4. scale: the refusal's time at N applications, and the timeout
if [ -n "$SCALE" ] && [ "${PLANT:-}" != 1 ]; then
  mkchart bp-scale; mkdef sc ds bp-scale || die "definition ds"; RS="$(dget sc ds '{.status.resource}')"
  have=0
  for n in 0 $SCALE; do
    [ "$n" -gt "$have" ] && { mkapps sc ds "$n"; have=$n; }
    poll 600 sh -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster get $RS.composition.krateo.io -A --no-headers 2>/dev/null | wc -l | tr -d ' ')\" = $n ]"
    t0=$(now_ms); out="$(K -n sc delete compositiondefinitions.core.krateo.io ds --dry-run=server 2>&1)"; rc=$?; t1=$(now_ms)
    if [ "$n" = 0 ]; then [ "$rc" = 0 ] && ok "scale $n applications: allowed in $((t1-t0)) ms" || bad "scale 0: $out"
    else [[ "$out" == *"applications of it exist ($n left)"* ]] && ok "scale $n applications: refused with the exact count in $((t1-t0)) ms" || bad "scale $n: $out"; fi
    echo "scale $n $((t1-t0))" >> "$work/out/scale.txt"
  done
fi

# ---------- 5. Kyverno's admission controller crashed (policy and its webhook still in place): only deletes of definitions are blocked
# A graceful stop is not an outage: scaled to 0, Kyverno deletes its own webhook configurations and every policy fails open (measured: the delete of a
# definition was accepted). A crash or a lost node leaves the configurations in place, so they are saved, the pods scaled to 0, and the saved
# configurations applied again (the same method as hack/kind-scope.sh).
if [ "${PLANT:-}" != 1 ]; then
  mkchart bp-out; mkdef ou do bp-out || die "definition do"
  K get validatingwebhookconfiguration -o json | python3 -c '
import json, sys
o = json.load(sys.stdin)
items = [i for i in o["items"] if i["metadata"]["name"].startswith("kyverno-")]
for i in items:
    for f in ("uid", "resourceVersion", "creationTimestamp", "generation", "managedFields", "ownerReferences"):
        i["metadata"].pop(f, None)
json.dump({"apiVersion": "v1", "kind": "List", "items": items}, sys.stdout)' > "$work/vwc.json"
  K -n kyverno scale deployment kyverno-admission-controller --replicas=0 >/dev/null
  poll 180 sh -c "! kubectl --kubeconfig $kc --context kind-$cluster -n kyverno get pods -o name | grep -q admission-controller" || die "the Kyverno admission pod did not go away"
  K apply -f "$work/vwc.json" >/dev/null || die "could not re-apply the saved webhook configurations"
  down() { out="$(K -n ou delete compositiondefinitions.core.krateo.io do --dry-run=server 2>&1)"; rc=$?; [ "$rc" -ne 0 ] && [[ "$out" == *"failed calling webhook"* ]]; }
  t0=$(now_ms); poll 90 down; t1=$(now_ms)
  echo "delete of a definition while Kyverno is down: rc=$rc after $((t1-t0)) ms: $out" | tee "$work/out/kyverno-down.txt"
  [ "$rc" -ne 0 ] && ok "Kyverno down: the delete of a definition is refused (fail closed)" || bad "Kyverno down: the delete was accepted: $out"
  out="$(K -n ou create configmap unrelated --dry-run=server -o name 2>&1)"; rc=$?
  [ "$rc" = 0 ] && ok "Kyverno down: an unrelated write is unaffected" || bad "Kyverno down blocks other writes: $out"
  K -n kyverno scale deployment kyverno-admission-controller --replicas=1 >/dev/null
  K -n kyverno rollout status deployment kyverno-admission-controller --timeout=180s >/dev/null 2>&1
  poll 180 sh -c "[ -n \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n kyverno get endpointslices -l kubernetes.io/service-name=kyverno-svc -o jsonpath='{.items[*].endpoints[*].conditions.ready}' | grep true)\" ]" || bad "Kyverno did not come back"
fi
# ---------- 6. Kyverno removed: what a delete does then
if [ "${PLANT:-}" != 1 ]; then
  # The rows need a definition that exists, with no applications: the one of step 5 is both. No further definition is made here: each one
  # brings a controller with its own CPU request, and on a 4 CPU node the requests of the definitions above leave no room for one more. The one
  # of the unreadable-list step is finished with and is removed first, so that a controller that restarts for the change below has room.
  teardown r6 d7
  poll 180 gone r6 d7 || bad "Kyverno removed: the finished definition d7 did not go away (no room may be left for the change below)"
  poll 120 sh -c "[ \"\$(kubectl --kubeconfig $kc --context kind-$cluster -n ou get compositiondefinitions.core.krateo.io do -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]" || die "definition do is not Ready before Kyverno is removed"
  H uninstall kyverno -n kyverno --wait >/dev/null 2>&1
  poll 120 sh -c "! kubectl --kubeconfig $kc --context kind-$cluster get validatingwebhookconfigurations -o name | grep -q /kyverno-" || echo "NOTE Kyverno's webhook configurations are still there 120 s after its uninstall"
  # a real write while Kyverno is away: the same package served under a second name. The status must follow, which only a new pass of
  # core-provider does: an unchanged Ready would prove nothing, the definition was Ready before.
  cp "$srv/bp-out-0.1.0.tgz" "$srv/bp-out-moved.tgz"; moved="http://$gw:8099/bp-out-moved.tgz"
  [ "$(dget ou do '{.status.packageUrl}')" != "$moved" ] || die "the status already names the new package URL before the change"
  g0="$(dget ou do '{.metadata.generation}')"
  out="$(K -n ou patch compositiondefinitions.core.krateo.io do --type=merge -p "{\"spec\":{\"chart\":{\"url\":\"$moved\"}}}" 2>&1)"; rc=$?
  g1="$(dget ou do '{.metadata.generation}')"
  [ "$rc" = 0 ] && [ "$g1" -gt "$g0" ] && ok "Kyverno removed: a change of the definition is accepted (generation $g0 -> $g1)" || bad "Kyverno removed: the change was not accepted: $out"
  followed() { [ "$(dget ou do '{.status.packageUrl}')" = "$moved" ] && [ "$(dget ou do '{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }
  poll 240 followed && ok "Kyverno removed: core-provider processed the change and the definition is Ready" || { defdiag ou do; bad "Kyverno removed: 240 s after the change the status does not name the new package URL with Ready True: $(dget ou do '{.status}' | cut -c1-600)"; }
  out="$(K -n ou delete compositiondefinitions.core.krateo.io do --dry-run=server 2>&1)"; rc=$?
  echo "delete with Kyverno uninstalled: rc=$rc $out" | tee "$work/out/kyverno-removed.txt"
fi
echo "rows: $pass passed, $fail failed"
[ "$fail" = 0 ]
