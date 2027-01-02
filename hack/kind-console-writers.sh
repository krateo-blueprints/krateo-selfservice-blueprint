#!/usr/bin/env bash
# Who may write a console report (docs/gate-writer.md): the rule of the gate-writer chart on a throw-away kind cluster, with the real composition controller.
# Run it on a disposable machine or in CI, never on a person's laptop. The cluster is created and deleted inside the script (trap); every call names its own
# kubeconfig. The rule is this repository's own, and only this cluster is asked.
#
# What is real: core-provider, the controllers it makes and their accounts, an installation and an update of a composition with the rule in force.
# What is a stand-in: the chart selfservice-krateo here holds the report's real template (chart/templates/console-state-record.yaml) and small helpers with fixed
# strings instead of the whole chart. The single cases are server-side dry runs in the name of a controller's account.
#
# Every case has a planted fault: the rule changed in one place, after which exactly that case comes out wrong and every other one stays right.
# Env: KIND_NODE_IMAGE, CORE_PROVIDER_VERSION (2.13.206), KEEP_OUT=<dir> (where the evidence is copied).
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
cpv="${CORE_PROVIDER_VERSION:-2.13.206}"; old=0.2.175; new=0.2.176
cluster="writers-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"; srv="$work/charts"; out="$work/out"; mkdir -p "$srv" "$out"; httppid=""
cleanup() {
  [ -n "$httppid" ] && kill "$httppid" 2>/dev/null
  [ -n "${KEEP_OUT:-}" ] && mkdir -p "$KEEP_OUT" && cp -R "$out/." "$KEEP_OUT/"
  kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "PASS $*"; }
bad() { fail=$((fail+1)); echo "FAIL $*"; }
row() { local t="$1"; shift; if "$@" >"$out/last.txt" 2>&1; then ok "$t"; else bad "$t"; sed 's/^/     /' "$out/last.txt" | tail -8; fi; }
die() { echo "FAIL (setup) $*"; K get compositiondefinitions -A 2>/dev/null; K get events -A --sort-by=.lastTimestamp 2>/dev/null | tail -15; exit 1; }
step() { printf '\n== %s (%s)\n' "$*" "$(date -u +%H:%M:%S)"; }
poll() { local end=$((SECONDS + $1)); shift; until "$@" >/dev/null 2>&1; do [ "$SECONDS" -lt "$end" ] || return 1; sleep 2; done; }
for t in kind kubectl helm docker jq python3 curl; do command -v "$t" >/dev/null || die "$t is missing"; done
rep=krateo-console-reports; cust=tenant-acme; cm=tenant-acme-dev-console-state; defns=krateo-bp-selfservice-krateo

step "cluster, core-provider $cpv"
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 180s || die kind
C=oci://ghcr.io/krateo-platformops/charts
H install core-provider-crds "$C/core-provider-crds" --version "$cpv" -n krateo-system --create-namespace --wait --timeout 5m >/dev/null || die core-provider-crds
H install core-provider "$C/core-provider" --version "$cpv" -n krateo-system --set apiRefRBAC.enabled=false --set cdc.resyncInterval=30s --wait --timeout 8m >/dev/null || die core-provider

step "the charts: selfservice-krateo in two versions, served over http"
fx="$work/selfservice-krateo"; mkdir -p "$fx/templates"
cp "$here/chart/templates/console-state-record.yaml" "$fx/templates/"
cat > "$fx/templates/_helpers.tpl" <<'Y'
{{- define "selfservice-krateo.applyPlatform" -}}{{- end -}}
{{- define "selfservice-krateo.onPlatform" -}}true{{- end -}}
{{- define "selfservice-krateo.clusterName" -}}dev{{- end -}}
{{- define "selfservice-krateo.consoleReportsNamespace" -}}krateo-console-reports{{- end -}}
{{- define "selfservice-krateo.ownedByNamespace" -}}annotations: {fixture: "true"}{{- end -}}
{{- define "selfservice-krateo.labels" -}}fixture/version: {{ .Chart.Version | quote }}{{- end -}}
{{- define "selfservice-krateo.consoleState" -}}{"clientId":"c","found":"yes","written":{{ .Values.level | toJson }},"confirmed":{{ .Values.level | toJson }}}{{- end -}}
Y
printf 'level: gold\n' > "$fx/values.yaml"
printf '{"$schema":"http://json-schema.org/draft-07/schema#","type":"object","properties":{"level":{"type":"string","default":"gold"}}}\n' > "$fx/values.schema.json"
for v in "$old" "$new"; do
  printf 'apiVersion: v2\nname: selfservice-krateo\nversion: %s\nappVersion: %s\n' "$v" "$v" > "$fx/Chart.yaml"; helm package "$fx" -d "$srv" >/dev/null || die package; done
cp -R "$here/gate-writer" "$work/gate-writer"; sed -i.bak "s/CHART_VERSION/0.0.0-ci/" "$work/gate-writer/Chart.yaml"; rm "$work/gate-writer/Chart.yaml.bak"
gw="$(docker network inspect kind -f '{{range .IPAM.Config}}{{.Gateway}} {{end}}' | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1)"
[ -n "$gw" ] || die "no IPv4 gateway on the kind network"
( cd "$srv" && exec python3 -m http.server 8098 --bind 0.0.0.0 </dev/null >"$work/http.log" 2>&1 ) & httppid=$!
poll 20 curl -fsI "http://$gw:8098/" || die "the chart server does not answer"

step "the definition ($old), and the account its controller runs as"
K create namespace "$defns" >/dev/null; K create namespace "$cust" >/dev/null
define() { printf 'apiVersion: core.krateo.io/v1alpha1\nkind: CompositionDefinition\nmetadata: {name: selfservice-krateo, namespace: %s}\nspec: {chart: {url: "http://%s:8098/selfservice-krateo-%s.tgz", version: "%s"}}\n' "$defns" "$gw" "$1" "$1" | K apply -f - >/dev/null; }
dget() { K -n "$defns" get compositiondefinition selfservice-krateo -o "jsonpath=$1"; }
served() { [ "$(dget '{.status.apiVersion}')" = "composition.krateo.io/v${1//./-}" ] && [ "$(dget '{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }
define "$old"; poll 420 served "$old" || { dget '{.status}'; die "definition"; }
plural="$(dget '{.status.resource}')"; kindname="$(dget '{.status.kind}')"
account() { K get deploy -A -o json | jq -r --arg n "$plural-v${1//./-}" '.items[] | select(.metadata.name | startswith($n)) | "\(.metadata.namespace) \(.metadata.name) \(.spec.template.spec.serviceAccountName)"'; }
poll 120 sh -c "[ -n \"\$(kubectl --kubeconfig '$kc' get deploy -A -o name | grep '$plural-v')\" ]" || die "no controller"
account "$old" | tee "$out/account.txt"
read -r sans _ sa < "$out/account.txt"
row "the plural of the kind is selfservicekrateoes" [ "$plural" = selfservicekrateoes ]
row "the controller's account is <plural>-v<version with dashes>" [ "$sa" = "selfservicekrateoes-v${old//./-}" ]
echo "the account's namespace is $sans (the definition is in $defns)"; echo "$sans" > "$out/account-namespace.txt"

step "the rule, on before the first report"
# the second and third entry are for the cases below: the same controller for a second blueprint, so that a changed name is refused by nothing but the rule on changes
writers="[{\"blueprint\":\"openstack\",\"consoles\":[\"keystone\"],\"namespace\":\"$sans\",\"plural\":\"$plural\"},{\"blueprint\":\"dns\",\"consoles\":[\"admin\"],\"namespace\":\"$sans\",\"plural\":\"$plural\"}]"
H install gw "$work/gate-writer" -n gate-writer --create-namespace --set consoleReports.create=true --set-json "consoleReports.writers=$writers" >/dev/null || die "gate-writer"
P=krateo-console-reports-writers; K get validatingadmissionpolicy $P -o json | jq '{apiVersion,kind,metadata:{name:.metadata.name,labels:.metadata.labels,annotations:.metadata.annotations},spec}' > "$work/policy.json"
cp "$work/policy.json" "$out/"
warn() { K get validatingadmissionpolicy $P -o jsonpath='{.status.typeChecking.expressionWarnings}'; }
poll 60 sh -c "[ -n \"\$(kubectl --kubeconfig '$kc' get validatingadmissionpolicy $P -o jsonpath='{.status.observedGeneration}')\" ]"
row "the API server's type check has nothing to say about the rule" [ -z "$(warn)" ]

# the accounts of the cases may write ConfigMaps as far as roles go, so that only the rule can refuse
K create clusterrole test-writer --verb=get,list,create,update,patch,delete --resource=configmaps >/dev/null
K create clusterrolebinding test-writer --clusterrole=test-writer --group=system:serviceaccounts >/dev/null
report() { # <name> <blueprint> <console> [label value] [level]
  jq -nc --arg n "$1" --arg b "$2" --arg c "$3" --arg l "${4-console-state}" --arg w "${5:-gold}" --arg ns "$rep" \
    '{apiVersion:"v1",kind:"ConfigMap",metadata:{name:$n,namespace:$ns,labels:(if $l == "" then {} else {"krateo.io/purpose":$l} end)},data:{blueprint:$b,console:$c,clientId:"c",found:"yes",written:$w,confirmed:$w}}'; }
U="system:serviceaccount:$sans:$plural-v"
as() { local u="$1"; shift; K --as "$u" "$@" --dry-run=server -f - 2>&1; }
says() { local o; o="$(cat)"; case "$o" in *"$1"*) echo right;; *created*|*replaced*) echo "went through";; *) echo "another answer: $o" | head -c 300;; esac; }
went() { local o; o="$(cat)"; case "$o" in *created*|*replaced*|*deleted*) echo right;; *) echo "refused: $o" | head -c 300;; esac; }
N_ACC="only the controllers listed in the gate-writer chart"; N_OWN="this controller may not report on this blueprint and console"
case_() { case "$1" in
  old-version)    report x openstack keystone | as "${U}0-2-175" create | went;;
  new-version)    report x openstack keystone | as "${U}0-2-176" create | went;;
  other-blueprint) report x openstack keystone | as "system:serviceaccount:$sans:webapps-v0-1-0" create | says "$N_ACC";;
  other-namespace) report x openstack keystone | as "system:serviceaccount:default:$plural-v0-2-175" create | says "$N_ACC";;
  longer-name)    report x openstack keystone | as "${U}0-2-177-x" create | says "$N_ACC";;
  foreign-name)   report x web keystone | as "${U}0-2-177" create | says "$N_OWN";;
  changed-name)   report fixed dns admin | as "${U}0-2-177" replace | says "never change";;
  no-label)       report x openstack keystone "" | as "${U}0-2-177" create | says "each carries the label";;
  pool)           report x openstack keystone | as "system:serviceaccount:$sans:cdc-pool-default" create | says "this controller is a pool";;
  new-level)      report fixed openstack keystone console-state silver | as "${U}0-2-177" replace | went;;
  delete)         report fixed openstack keystone | as "system:serviceaccount:kube-system:generic-garbage-collector" delete | went;;
esac; }
cases="old-version new-version other-blueprint other-namespace longer-name foreign-name changed-name no-label pool new-level delete"
title() { case "$1" in
  old-version) echo "the listed controller in its old version writes a report";;
  new-version) echo "and in its new version, at the same time";;
  other-blueprint) echo "the controller of another blueprint is refused";;
  other-namespace) echo "an account of the same name in another namespace is refused";;
  longer-name) echo "an account whose name only starts like the listed one is refused";;
  foreign-name) echo "the listed controller with a blueprint that is not its own is refused";;
  changed-name) echo "an update to another of its blueprints is refused";;
  no-label) echo "a ConfigMap without the label is refused";;
  pool) echo "a pool of controllers is refused, and the sentence says why";;
  new-level) echo "an update of the state goes through";;
  delete) echo "a report can be deleted by an account that is not listed";; esac; }
all_right() { local c; for c in $cases; do [ "$(case_ "$c")" = right ] || return 1; done; }

step "the cases"
sleep 5
report fixed openstack keystone | K --as "${U}0-2-175" create -f - >/dev/null || die "the report the updates start from"
for c in $cases; do got="$(case_ "$c")"; [ "$got" = right ] && ok "$(title "$c")" || bad "$(title "$c"): $got"; done
# the labels of a report that is there cannot be taken off either
got="$(report fixed openstack keystone "" | as "${U}0-2-175" replace | says "each carries the label")"; [ "$got" = right ] && ok "taking the label off a report is refused" || bad "taking the label off a report is refused: $got"
row "the cluster's own ConfigMap kube-root-ca.crt is there" poll 60 K -n $rep get configmap kube-root-ca.crt

step "planted faults: each changes the rule in one place, and exactly its own case is wrong"
plant() { # <case> <what is changed> <jq expression on the policy>
  jq "$3" "$work/policy.json" > "$work/planted.json"; cmp -s <(jq -S . "$work/policy.json") <(jq -S . "$work/planted.json") && { bad "planted: $2: the change did not apply"; return; }
  K apply -f "$work/planted.json" >/dev/null 2>"$out/last.txt" || { bad "planted: $2: $(cat "$out/last.txt")"; return; }
  own() { [ "$(case_ "$1")" != right ]; }
  poll 45 own "$1" || { bad "planted: $2: the case '$1' did not notice"; K apply -f "$work/policy.json" >/dev/null; return; }
  sleep 2; red=""; for c in $cases; do [ "$(case_ "$c")" = right ] || red="$red $c"; done
  [ "$red" = " $1" ] && ok "planted: $2: exactly '$1' is wrong" || bad "planted: $2: wrong are:$red, expected $1"
  K apply -f "$work/policy.json" >/dev/null; poll 45 all_right || bad "after '$2' the rule is not back"; }
W='.spec.variables[0].expression'
plant old-version     "the old version is not listed"             "$W |= gsub(\"-v\\\\[0-9\\\\]\\\\+\\\\(-\\\\[0-9\\\\]\\\\+\\\\)\\\\*\"; \"-v0-2-17[67]\")"
plant new-version     "the new version is not listed"             "$W |= gsub(\"-v\\\\[0-9\\\\]\\\\+\\\\(-\\\\[0-9\\\\]\\\\+\\\\)\\\\*\"; \"-v0-2-17[57]\")"
plant other-blueprint "every controller of the namespace is listed" "$W |= gsub(\":$plural-v\"; \":(webapps|$plural)-v\")"
plant other-namespace "the namespace of the account does not matter" "$W |= gsub(\"serviceaccount:$sans:\"; \"serviceaccount:[^:]+:\")"
plant longer-name     "the end of the name does not matter"       "$W |= gsub(\"\\\\)\\\\*\\\\$\"; \")*\")"
plant foreign-name    "whose blueprint it is does not matter"     '.spec.validations[3].expression = "true"'
plant changed-name    "the names may change"                      '.spec.validations[4].expression = "true"'
plant no-label        "the label does not matter"                 '.spec.validations[2].expression = "true"'
plant pool            "a pool gets the general sentence"          '.spec.validations[0].expression = "true"'
plant new-level       "nothing in a report may change"            '.spec.validations[4].expression = "oldObject == null || variables.unchanged"'
plant delete          "deletes are matched too"                   '.spec.matchConstraints.resourceRules[0].operations += ["DELETE"]'

step "the real controller, with the rule on: install, then the update from $old to $new"
K -n $rep delete configmap fixed >/dev/null
K delete clusterrolebinding test-writer >/dev/null      # from here on only the rights core-provider derived
printf 'apiVersion: %s\nkind: %s\nmetadata: {name: dev, namespace: %s}\nspec: {level: gold}\n' "$(dget '{.status.apiVersion}')" "$kindname" "$cust" | K apply -f - >/dev/null || die composition
written() { [ "$(K -n $rep get configmap "$cm" -o jsonpath='{.data.blueprint}/{.data.console}/{.metadata.labels.fixture/version}')" = "openstack/keystone/$1" ]; }
at() { local v; v="$(dget '{.status.apiVersion}')"; echo "$plural.${v#*/}.${v%/*}"; }
ready() { [ "$(K -n "$cust" get "$(at)" dev -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }
row "$old: the controller installs the customer and writes the report" poll 300 written "$old"
row "$old: the composition is Ready" poll 120 ready
define "$new"; row "the definition serves $new" poll 420 served "$new"
row "the update of the customer goes through, and the new version writes the report" poll 420 written "$new"
row "$new: the composition is Ready" poll 180 ready
account "$new" | tee -a "$out/account.txt"
row "the new controller's account follows the same pattern" [ "$(account "$new" | awk '{print $1" "$3}')" = "$sans $plural-v${new//./-}" ]
K -n "$cust" delete "$(at)" dev --wait=false >/dev/null
gone() { [ -z "$(K -n $rep get configmap "$cm" --ignore-not-found -o name)" ]; }
row "removing the customer removes the report" poll 240 gone

echo; echo "== END pass=$pass fail=$fail"; [ "$fail" -eq 0 ]
