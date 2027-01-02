#!/usr/bin/env bash
# The gate-writer chart installed by the real composition controller on a throw-away kind cluster (docs/gate-writer.md): the rights that controller derives,
# the slots at work, an update from the last release and the way back with a rule in force, and every way to lift a rule. Run it on a disposable machine or
# in CI, never on a person's laptop. The cluster is created and deleted inside the script (trap), every call names its own kubeconfig, no Secret is read.
# Rights are asked for (SubjectAccessReview), never tried out. Every row prints PASS or FAIL; a failed row makes the script end red.
#
# Env: KIND_NODE_IMAGE, CORE_PROVIDER_VERSION (2.13.194), OLD_VERSION (0.2.176: a released gate-writer), PLANTED=1 (also two rows that must fail; the end is green only when both did),
#      KEEP_OUT=<dir> (where the evidence is copied).
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
cpv="${CORE_PROVIDER_VERSION:-2.13.194}"; old="${OLD_VERSION:-0.2.176}"; new=0.2.9999
cluster="gate-e2e-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"; srv="$work/charts"; out="$work/out"; mkdir -p "$srv" "$out"
httppid=""; watchpid=""
cleanup() {
  [ -n "$watchpid" ] && kill "$watchpid" 2>/dev/null; [ -n "$httppid" ] && kill "$httppid" 2>/dev/null
  [ -n "${KEEP_OUT:-}" ] && mkdir -p "$KEEP_OUT" && cp -R "$out/." "$KEEP_OUT/"
  kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
pass=0; fail=0; planted=0
ok()  { pass=$((pass+1)); echo "PASS $*"; }
bad() { fail=$((fail+1)); echo "FAIL $*"; }
row() { local t="$1"; shift; if "$@" >"$out/last.txt" 2>&1; then ok "$t"; else bad "$t"; sed 's/^/     /' "$out/last.txt" | tail -8; fi; }
planted() { local t="$1"; shift; if "$@" >"$out/last.txt" 2>&1; then bad "the planted fault was not noticed: $t"; else planted=$((planted+1)); echo "PLANTED FAIL (expected) $t"; sed 's/^/     /' "$out/last.txt" | tail -4; fi; }
# end green only when no row failed and every planted fault that was asked for was noticed
verdict() { local want=0; [ -z "${PLANTED:-}" ] || want=2; echo; echo "== END pass=$pass fail=$fail planted=$planted of $want"; [ "$fail" -eq 0 ] && [ "$planted" -eq "$want" ]; }
die() { echo "FAIL (setup) $*"; K -n gate-writer get events --sort-by=.lastTimestamp 2>/dev/null | tail -15; exit 1; }
step() { printf '\n== %s (%s)\n' "$*" "$(date -u +%H:%M:%S)"; }
poll() { local end=$((SECONDS + $1)); shift; until "$@" >/dev/null 2>&1; do [ "$SECONDS" -lt "$end" ] || return 1; sleep 2; done; }
for t in kind kubectl helm docker jq python3; do command -v "$t" >/dev/null || die "$t is missing"; done

step "cluster, core-provider $cpv"
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 180s || die kind
C=oci://ghcr.io/krateo-platformops/charts
H install core-provider-crds "$C/core-provider-crds" --version "$cpv" -n krateo-system --create-namespace --wait --timeout 5m >/dev/null || die core-provider-crds
H install core-provider "$C/core-provider" --version "$cpv" -n krateo-system --set apiRefRBAC.enabled=false --wait --timeout 8m >/dev/null || die core-provider

step "the program of this checkout as an image, both charts served over http"
image=ghcr.io/krateo-blueprints/platform-writers
docker build -q -t "$image:$new" "$here/platform-writers" >/dev/null || die "image"
kind load docker-image "$image:$new" --name "$cluster" >/dev/null 2>&1 || die "image load"
helm pull oci://ghcr.io/krateo-blueprints/charts/gate-writer --version "$old" -d "$srv" >/dev/null 2>&1 || die "released chart $old"
cp -R "$here/gate-writer" "$work/gate-writer"; sed -i.bak "s/CHART_VERSION/$new/" "$work/gate-writer/Chart.yaml"; rm "$work/gate-writer/Chart.yaml.bak"
helm package "$work/gate-writer" -d "$srv" >/dev/null || die "package"
gw="$(docker network inspect kind -f '{{range .IPAM.Config}}{{.Gateway}} {{end}}' | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1)"
[ -n "$gw" ] || die "no IPv4 gateway on the kind network"
( cd "$srv" && exec python3 -m http.server 8097 --bind 0.0.0.0 </dev/null >"$work/http.log" 2>&1 ) & httppid=$!
poll 20 curl -fsI "http://$gw:8097/" || die "the chart server does not answer"

step "a kind to protect, two approved records, a person who administers and a person with the level"
K create namespace gate-writer >/dev/null; K create namespace krateo-blueprint-records >/dev/null
K apply -f - >/dev/null <<'Y' || die "objects"
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: widgets.example.test}
spec:
  group: example.test
  scope: Namespaced
  names: {kind: Widget, plural: widgets, singular: widget}
  versions: [{name: v1, served: true, storage: true, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: test-admins}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: cluster-admin}
subjects: [{kind: Group, name: test-admins, apiGroup: rbac.authorization.k8s.io}, {kind: ServiceAccount, name: test-machine, namespace: default}]
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: {name: another-policy}
spec:
  matchConstraints: {resourceRules: [{apiGroups: [nothing.invalid], apiVersions: [v1], operations: [CREATE], resources: [nothing]}]}
  validations: [{expression: "true"}]
Y
poll 60 K get widgets || die "widgets"
printf 'apiVersion: example.test/v1\nkind: Widget\nmetadata: {name: w, namespace: default}\n' | K apply -f - >/dev/null || die "widget"
record() { # <name> <gate JSON>
  jq -n --arg n "$1" --arg g "$2" --arg d "sha256:$(printf 'a%.0s' $(seq 64))" '{apiVersion:"v1",kind:"ConfigMap",metadata:{name:("blueprint-record-"+$n),namespace:"krateo-blueprint-records"},
    data:{"chart.url":"oci://example.test/c/w","approved.version":"1.0.0","approved.digest":$d,"approved.by":"b","approved.at":"2026-01-01T00:00:00Z","approved.gate":$g,"approved.groups":"[\"example.test/widgets\"]","approved.resource":"none"}}' | K apply -f - >/dev/null; }
gate() { printf '[{"capability":"%s","acr":"urn:krateo:loa:2","label":"%s","operations":[{"group":"example.test","resource":"widgets","verbs":["%s"]}]}]' "$1" "$2" "$3"; }
record web "$(gate web-delete 'Deleting a widget' delete)" || die "record"
record shop "$(gate shop-create 'Creating a widget' create)" || die "record"
admin() { K --as=admin-a --as-group=test-admins --as-group=system:authenticated "$@"; }           # may do everything, has not confirmed
level() { K --as=admin-b --as-group=test-admins --as-group=system:authenticated --as-group=krateo:loa:2 "$@"; }
del()   { "$1" -n default delete widget w --dry-run=server; }
mk()    { printf 'apiVersion: example.test/v1\nkind: Widget\nmetadata: {name: w2, namespace: default}\n' | "$1" create --dry-run=server -f -; }
refused() { local o; o="$("$1" admin 2>&1)" && return 1; printf '%s' "$o" > "$out/refusal.txt"; case "$o" in *"krateo:step-up-required acr=gold capability=$2;"*) return 0;; esac; echo "another answer: $o"; return 1; }
allowed() { "$1" admin; }

step "the definition ($old) and the composition"
define() { printf 'apiVersion: core.krateo.io/v1alpha1\nkind: CompositionDefinition\nmetadata: {name: gate-writer, namespace: krateo-system}\nspec: {chart: {url: "http://%s:8097/gate-writer-%s.tgz", version: "%s"}}\n' "$gw" "$1" "$1" | K apply -f - >/dev/null; }
dget() { K -n krateo-system get compositiondefinition gate-writer -o "jsonpath=$1"; }
served() { [ "$(dget '{.status.apiVersion}')" = "composition.krateo.io/v${1//./-}" ] && [ "$(dget '{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }
# The composition is always named with the version the definition serves now. kubectl keeps the list of served versions on disk, and
# core-provider stops serving the former version some minutes after an update: the bare name is then asked for at a version that is gone.
at() { local v; v="$(dget '{.status.apiVersion}')"; echo "$(dget '{.status.resource}').${v#*/}.${v%/*}"; }
comp() { K -n gate-writer get "$(at)" gate-writer "$@"; }
define "$old"; poll 420 served "$old" || { dget '{.status}'; die "definition"; }
res="$(dget '{.status.resource}')"; kindname="$(dget '{.status.kind}')"
printf 'apiVersion: %s\nkind: %s\nmetadata: {name: gate-writer, namespace: gate-writer}\nspec: {enabled: true, interval: 5s, roundDeadline: 15s}\n' "$(dget '{.status.apiVersion}')" "$kindname" | K apply -f - >/dev/null || die "composition"
runs() { [ "$(K -n gate-writer get deploy gate-writer -o jsonpath='{.spec.template.spec.containers[0].image}|{.status.readyReplicas}|{.status.updatedReplicas}')" = "$image:$1|1|1" ]; }
poll 480 runs "$old" || { comp -o yaml | tail -60; die "the program of $old"; }
# kubectl's list of served versions as it is before any update, kept for the step after the former version is gone
oldlist="$work/old-list"; former="$(dget '{.status.apiVersion}')"; former="${former#*/}"
KUBECACHEDIR="$oldlist" K -n gate-writer get "$res" gate-writer >/dev/null || die "the list of served versions before the update"
row "$old: a gate is in force: a person without the level is refused" poll 60 refused del web-delete
row "$old: the second gate too" poll 60 refused mk shop-create
row "the refusal names the slot" grep -qE "krateo-bp-gate-slot-0[12]" "$out/refusal.txt"
row "a person with the level passes" del level

step "the rights of the installing controller"
rules() { # the rules on admission kinds of every role bound to the controller's account
  K get clusterroles,roles -A -o json > "$work/roles.json"; K get clusterrolebindings,rolebindings -A -o json > "$work/bindings.json"
  jq -n --arg sa "$1" --slurpfile r "$work/roles.json" --slurpfile b "$work/bindings.json" '[$b[0].items[] | select(any(.subjects[]?; .kind=="ServiceAccount" and .name==$sa and .namespace=="krateo-system")) | {k:.roleRef.kind,n:.roleRef.name,ns:.metadata.namespace}] as $refs
    | [$r[0].items[] | . as $o | select(any($refs[]; .k==$o.kind and .n==$o.metadata.name and ($o.kind=="ClusterRole" or .ns==$o.metadata.namespace))) | .rules[]? | select(any(.apiGroups[]?; .=="admissionregistration.k8s.io" or .=="*"))]'; }
may() { # <account> <verb> <resource> <name> [group]
  jq -n --arg u "system:serviceaccount:$1" --arg n "${1%%:*}" --arg v "$2" --arg r "$3" --arg o "$4" --arg g "${5:-admissionregistration.k8s.io}" '{apiVersion:"authorization.k8s.io/v1",kind:"SubjectAccessReview",spec:{user:$u,groups:["system:serviceaccounts","system:serviceaccounts:"+$n,"system:authenticated"],resourceAttributes:{verb:$v,group:$g,resource:$r,name:$o}}}' \
    | K create -f - -o jsonpath='{.status.allowed}'; }
rights() { # <version> [--releases]
  local sa="$res-v${1//./-}" r v wrong=""
  rules "$sa" > "$out/controller-rules-$1.json"
  python3 "$here/gate-writer/hack/check-rights.py" controller --slots 20 ${2:+"$2"} "$out/controller-rules-$1.json" > "$out/rights.txt" && ok "$1: the controller's rules on admission kinds are exactly the listed ones" || bad "$1: the controller's rules on admission kinds are exactly the listed ones"
  sed 's/^/     /' "$out/rights.txt"
  for r in validatingadmissionpolicies validatingadmissionpolicybindings; do for v in update patch delete; do
    [ "$(may "krateo-system:$sa" $v $r another-policy)" != true ] || wrong="$wrong $v/$r/another"
    [ "$(may "krateo-system:$sa" $v $r krateo-bp-gate-slot-01)" = true ] || wrong="$wrong $v/$r/slot"
  done; done
  [ -z "$wrong" ] && ok "$1: asked, the controller may change and delete the slots and no other policy" || bad "$1: asked, the controller may change and delete the slots and no other policy:$wrong"
}
cols='SLOT:.metadata.name,GATE:.metadata.annotations.krateo\.io/gate-owner,ON:.spec.matchConstraints.resourceRules[*].resources'
grep -qF -- "-o custom-columns='$cols'" "$here/docs/gate-writer.md" && K get validatingadmissionpolicies -o "custom-columns=$cols" > "$out/list.txt"
row "the documented list names both gates and what they cover" sh -c '[ "$(grep -cE "^krateo-bp-gate-slot-[0-9]+ +(web/web-delete|shop/shop-create) .*widgets" "$1")" -eq 2 ]' _ "$out/list.txt"
rights "$old"
wrong=""; for r in validatingadmissionpolicies validatingadmissionpolicybindings; do
  for v in get update; do [ "$(may gate-writer:gate-writer $v $r krateo-bp-gate-slot-20)" = true ] || wrong="$wrong $v/slot"; [ "$(may gate-writer:gate-writer $v $r another-policy)" != true ] || wrong="$wrong $v/another"; done
  for v in create delete patch list; do [ "$(may gate-writer:gate-writer $v $r krateo-bp-gate-slot-20)" != true ] || wrong="$wrong $v"; done; done
[ -z "$wrong" ] && ok "asked, the program may get and update the slots and nothing else" || bad "asked, the program may get and update the slots and nothing else:$wrong"
[ "$(may "krateo-system:$(K -n krateo-system get deploy core-provider -o jsonpath='{.spec.template.spec.serviceAccountName}')" delete validatingadmissionpolicies another-policy)" = true ] \
  && ok "control: the question is answered yes for an account that has the right" || bad "control: the question is answered yes for an account that has the right"

step "update $old -> $new and back, asked all the time whether the rule holds"
ids() { K get validatingadmissionpolicies,validatingadmissionpolicybindings -o json | jq -r '.items[] | select(.metadata.name | startswith("krateo-bp-gate-slot-")) | .kind + "/" + .metadata.name + " " + .metadata.uid' | sort; }
rule_of() { K get validatingadmissionpolicies -o json | jq -c '[.items[] | select(.metadata.annotations["krateo.io/gate-owner"]) | {n:.metadata.name, g:.metadata.generation, o:.metadata.annotations["krateo.io/gate-owner"]}]'; }
watch_rule() { ( n=0; while :; do if refused del web-delete >/dev/null 2>&1; then echo held; elif del admin >/dev/null 2>&1; then echo PASSED; else echo other; fi; sleep 0.3; done ) > "$1" & watchpid=$!; }
end_watch() { kill "$watchpid" 2>/dev/null; wait "$watchpid" 2>/dev/null; watchpid=""; echo "     $(sort "$1" | uniq -c | tr '\n' ' ')"; }
move() { # <from> <to>
  ids > "$out/ids-before.txt"; rule_of > "$out/rules-before.txt"; watch_rule "$out/watch-$2.txt"; define "$2"
  poll 480 served "$2" && poll 480 runs "$2" && ok "$1 -> $2: the program of $2 runs" || { bad "$1 -> $2: the program of $2 runs"; comp -o yaml | tail -40; }
  sleep 20; end_watch "$out/watch-$2.txt"; ids > "$out/ids-after.txt"; rule_of > "$out/rules-after.txt"
  { ! grep -q PASSED "$out/watch-$2.txt"; } && [ "$(grep -c held "$out/watch-$2.txt")" -gt 20 ] && ok "$1 -> $2: the rule held at every question" || bad "$1 -> $2: the rule held at every question"
  [ "$(wc -l < "$out/ids-before.txt")" -eq 40 ] && row "$1 -> $2: the 40 slot objects are the same ones" cmp "$out/ids-before.txt" "$out/ids-after.txt" || bad "$1 -> $2: 40 slot objects before"
  row "$1 -> $2: the rules were not rewritten" cmp "$out/rules-before.txt" "$out/rules-after.txt"
}
move "$old" "$new"; rights "$new" --releases

step "who writes a release"
REL() { level -n gate-writer patch configmap gate-writer-releases --type=merge -p "$1"; }
asked() { local o; o="$(admin -n gate-writer "$@" --dry-run=server 2>&1)" && return 1; case "$o" in *"krateo:step-up-required acr=gold capability=gate-writer.release;"*) return 0;; esac; echo "another answer: $o"; return 1; }
row "a person without the level is asked for it before writing a release" poll 60 asked patch configmap gate-writer-releases --type=merge -p '{"data":{"a.b":"c"}}'
row "and before deleting the releases" asked delete configmap gate-writer-releases
row "another ConfigMap of the namespace is not concerned" admin -n gate-writer create configmap other --dry-run=server
DENIED="krateo:step-up-required acr=gold capability=gate-writer.release;"
denied() { local o; o="$("$@" 2>&1)" && return 1; case "$o" in *"$DENIED"*) return 0;; esac; echo "another answer: $o"; return 1; }
row "deleting every ConfigMap of the namespace asks for it" denied admin -n gate-writer delete configmaps --all --dry-run=server
row "deleting them by label too" denied admin -n gate-writer delete configmaps -l app.kubernetes.io/name=gate-writer --dry-run=server
CMS=/api/v1/namespaces/gate-writer/configmaps
row "deleting them as one collection request too" denied admin delete --raw "$CMS?dryRun=All"
row "deleting the collection by label too" denied admin delete --raw "$CMS?dryRun=All&labelSelector=app.kubernetes.io%2Fname%3Dgate-writer"
row "and the ConfigMaps are all still there" K -n gate-writer get configmap gate-writer-releases gate-writer-status
machine() { K --as=system:serviceaccount:default:test-machine --as-group=system:serviceaccounts --as-group=system:serviceaccounts:default --as-group=system:authenticated "$@"; }
generated() { printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {generateName: made-, namespace: gate-writer}\n' | "$1" create --dry-run=server -f -; }
row "a ConfigMap with a generated name goes through for a person" generated admin
row "and for a service account" generated machine
row "a service account writes the releases without the level" machine -n gate-writer patch configmap gate-writer-releases --type=merge -p '{"data":{"a.b":"c"}}' --dry-run=server
row "a person with the level writes an entry" REL '{"data":{"kept.entry":"written before the way back"}}'

step "the way back to $old and forward again"
kept() { [ "$(K -n gate-writer get configmap gate-writer-releases -o jsonpath='{.data.kept\.entry}')" = "written before the way back" ]; }
guard() { K get validatingadmissionpolicies,validatingadmissionpolicybindings -o name | grep -c '/krateo-gate-releases-level$'; }
[ "$(guard)" = 2 ] && ok "control: $new has the policy for the releases and its binding" || bad "control: $new has the policy for the releases and its binding"
move "$new" "$old"
noguard() { [ "$(guard)" = 0 ]; }
row "$new -> $old: the policy for the releases and its binding are gone" poll 60 noguard
row "$new -> $old: the releases are still there with their content" kept
move "$old" "$new"
row "$old -> $new: the releases still have their content" kept
row "$old -> $new: the level is asked for again" poll 60 asked patch configmap gate-writer-releases --type=merge -p '{"data":{"a.b":"c"}}'
REL '{"data":{"kept.entry":null}}' >/dev/null || bad "the entry can be removed"

step "the ordinary ways: an approval without the action, and a release by name"
status() { K -n gate-writer get configmap gate-writer-status -o jsonpath='{.data.status}'; }
record shop '[]'; row "an approval that names no critical action lifts the rule" poll 60 allowed mk
record shop "$(gate shop-create 'Creating a widget' create)"; row "and the next approval brings it back" poll 60 refused mk shop-create
row "a person with the level writes the release" REL '{"data":{"web.web-delete":"the rule was wrong"}}'
row "the release lifts that rule" poll 60 allowed del
row "and only that one" refused mk shop-create
K -n gate-writer delete pod -l app.kubernetes.io/name=gate-writer --wait=true >/dev/null; poll 120 runs "$new"; sleep 12
row "it stays lifted after a restart of the program" allowed del
REL '{"data":{"web.web-delete":null}}' >/dev/null; row "without the release the rule comes back" poll 60 refused del web-delete

step "every rule at once"
REL '{"data":{"all":""}}' >/dev/null; sleep 12
row "the key without a reason lifts nothing" refused del web-delete
row "and is reported" sh -c 'printf "%s" "$1" | grep -q ReleaseAllWithoutReason' _ "$(status)"
REL '{"data":{"all":"platform maintenance"}}' >/dev/null
row "with a reason every rule is lifted" poll 60 allowed del
row "the other one too" poll 60 allowed mk
since() { status | jq -r '.allReleasedSince'; }; t0="$(since)"
K -n gate-writer delete pod -l app.kubernetes.io/name=gate-writer --wait=true >/dev/null; poll 120 runs "$new"; sleep 12
[ -n "$t0" ] && [ "$t0" != null ] && [ "$(since)" = "$t0" ] && ok "the status says since when, also after a restart ($t0)" || bad "the status says since when, also after a restart: $t0, $(since)"
emptied() { [ "$(status | jq -r '"\(.allReleased)|\(.used)"')" = "platform maintenance|0" ]; }
row "the status says so, with 0 slots used" poll 60 emptied
record late "$(gate late-update 'Changing a widget' update)"; sleep 12
row "a gate approved meanwhile is not written" emptied
REL '{"data":{"all":null}}' >/dev/null
row "without the key every approved gate is written again" poll 60 refused del web-delete
row "the other one too" poll 60 refused mk shop-create

step "the emergency: the program does not run"
# A change of the composition that does not arrive ends the test: the rows after it would be about another state.
spec() { poll 60 comp || die "the composition cannot be read: $(comp 2>&1 | tail -3)"
  K -n gate-writer patch "$(at)" gate-writer --type=merge -p "$1" >/dev/null || die "the composition was not changed: $1"; }
nopod() { [ -z "$(K -n gate-writer get pods -l app.kubernetes.io/name=gate-writer -o json | jq -r '.items[] | select(any(.status.containerStatuses[]?; .ready)) | .metadata.name')" ] && [ "$(K -n gate-writer get deploy gate-writer -o jsonpath='{.spec.template.spec.containers[0].image}')" = "$image:none" ]; }
EMPTY='[{"op":"replace","path":"/spec/matchConstraints/resourceRules","value":[{"apiGroups":["gate-slot.invalid"],"apiVersions":["v1"],"operations":["CREATE"],"resources":["nothing"]}]}]'
grep -qF "$EMPTY" "$here/docs/gate-writer.md" && ok "the command tested here is the one in the documentation" || bad "the command tested here is the one in the documentation"
spec '{"spec":{"image":{"tag":"none"}}}'; poll 300 nopod || die "the program is still running"; ok "the program is down"
row "the rule holds without the program" refused del web-delete
slot="$(grep -oE 'krateo-bp-gate-slot-[0-9]+' "$out/refusal.txt" | head -1)"; echo "     the refusal names $slot"
REL '{"data":{"web.web-delete":"the rule was wrong"}}' >/dev/null
row "the release alone changes nothing while the program is down" refused del web-delete
row "without the level the release is refused, also now" asked patch configmap gate-writer-releases --type=merge -p '{"data":{"a.b":"c"}}'
row "the refused administrator, without the level, empties the slot" admin patch validatingadmissionpolicy "$slot" --type=json -p "$EMPTY"
row "the rule is lifted" poll 30 allowed del
row "the other rule still holds" refused mk shop-create
row "the program was down until here" nopod
spec '{"spec":{"image":{"tag":""}}}'; row "the program runs again" poll 300 runs "$new"; sleep 12
row "with the release the rule stays lifted" allowed del
owner="$(K get validatingadmissionpolicy "$slot" -o jsonpath='{.metadata.annotations.krateo\.io/gate-owner}')"; [ -z "$owner" ] && ok "and its slot is free again" || bad "and its slot is free again: $owner"
REL '{"data":{"web.web-delete":null}}' >/dev/null; row "without the release it is written again" poll 60 refused del web-delete
slot="$(grep -oE 'krateo-bp-gate-slot-[0-9]+' "$out/refusal.txt" | head -1)"
admin patch validatingadmissionpolicy "$slot" --type=json -p "$EMPTY" >/dev/null
row "a slot emptied by hand without a release is filled again by the running program" poll 60 refused del web-delete

step "the former version is no longer served"
# core-provider keeps it for 5 minutes after the update and removes it on its next pass (seen 7 minutes after the update). Everything after
# this runs with the list kubectl made before the update, so the removal always lies between the two.
versions() { K get crd "$res.composition.krateo.io" -o json | jq -r '[.spec.versions[] | select(.served) | .name] | join(" ")'; }
gone_former() { local v; v="$(versions)" && [ -n "$v" ] && case " $v " in *" $former "*) return 1;; esac; }
echo "     served now: $(versions) ($(date -u +%H:%M:%S))"
poll "${FORMER_GONE_WITHIN:-600}" gone_former && ok "$former is no longer served" || die "$former is still served after ${FORMER_GONE_WITHIN:-600} s: $(versions)"
echo "     served now: $(versions) ($(date -u +%H:%M:%S))"
export KUBECACHEDIR="$oldlist"
echo "     control, the bare name with the old list (may fail): $(K -n gate-writer get "$res" gate-writer -o name 2>&1 | tail -1)"

step "a rule that refuses every write of everybody"
spec '{"spec":{"image":{"tag":"none"}}}'; poll 300 nopod || die "the program is still running"; ok "the program is down"
K patch validatingadmissionpolicy krateo-bp-gate-slot-20 --type=merge -p '{"spec":{"matchConstraints":{"resourceRules":[{"apiGroups":["*"],"apiVersions":["*"],"operations":["*"],"resources":["*/*"]}]},"validations":[{"expression":"false","message":"everything is refused"}]}}' >/dev/null
blocked() { local o; o="$(K create configmap probe-$RANDOM --dry-run=server 2>&1)" && return 1; case "$o" in *"everything is refused"*) return 0;; esac; return 1; }
row "everything is refused, also for the cluster's own administrator" poll 60 blocked
{ REL '{"data":{"x.y":"z"}}' 2>&1 || true; } > "$out/rel-blocked.txt"; row "the release cannot be written now" grep -q "everything is refused" "$out/rel-blocked.txt"
row "an administrator still empties the slot" admin patch validatingadmissionpolicy krateo-bp-gate-slot-20 --type=json -p "$EMPTY"
row "writes work again" poll 60 K create configmap probe-after --dry-run=server
row "every slot can be emptied with one loop" bash -c 'for s in $(kubectl --kubeconfig "$1" get validatingadmissionpolicies -o name | grep /krateo-bp-gate-slot-); do kubectl --kubeconfig "$1" --as=admin-a --as-group=test-admins --as-group=system:authenticated patch "$s" --type=json -p "$2" || exit 1; done' _ "$kc" "$EMPTY"
row "then no rule holds" poll 30 allowed del; row "none at all" allowed mk
row "the program was down until here too" nopod
spec '{"spec":{"image":{"tag":""}}}'; row "the program runs again" poll 300 runs "$new"
row "the program comes back and, without a release, fills the slots from the records" poll 60 refused del web-delete
row "the other one too" poll 60 refused mk shop-create

step "switching off"
REL '{"data":{"all":"switched off"}}' >/dev/null
off() { [ "$(status | jq -r '"\(.allReleased)|\(.used)"')" = "switched off|0" ]; }
row "first every rule is lifted and the status says 0 used" poll 60 off
spec '{"spec":{"enabled":false}}'; gone() { ! K -n gate-writer get deploy gate-writer; }
row "then the program goes" poll 300 gone
[ "$(ids | wc -l)" -eq 40 ] && ok "the 40 slot objects stay" || bad "the 40 slot objects stay"
[ -z "$(rule_of | jq -r '.[]')" ] && ok "and none holds a rule" || bad "and none holds a rule"
row "the release stays, so switching on again does not bring the rules back unnoticed" sh -c '[ "$1" = "switched off" ]' _ "$(K -n gate-writer get configmap gate-writer-releases -o jsonpath='{.data.all}')"
spec '{"spec":{"enabled":true}}'; row "switched on again" poll 300 runs "$new"; row "still released" poll 60 off
REL '{"data":{"all":null}}' >/dev/null; row "without the key the approved gates are back" poll 60 refused del web-delete
spec '{"spec":{"enabled":false}}'; row "switched off without a release" poll 300 gone
row "the rule stays in force" refused del web-delete
slot="$(grep -oE 'krateo-bp-gate-slot-[0-9]+' "$out/refusal.txt" | head -1)"
row "an administrator without the level empties its slot" admin patch validatingadmissionpolicy "$slot" --type=json -p "$EMPTY"
row "it is lifted" poll 30 allowed del; sleep 15; row "and nothing writes it again" allowed del
spec '{"spec":{"enabled":true}}'; row "switched on, the approved gate is back" poll 300 refused del web-delete

if [ -n "${PLANTED:-}" ]; then
  step "planted faults: each of these rows has to fail"
  planted "a rule that is in force passes a person without the level" allowed del
  # The installing controller puts back what is missing, so it has to stand still. A pass that had begun before can bring the binding back once more.
  [ "$(guard)" = 2 ] && ok "control: the policy for the releases and its binding are there" || bad "control: the policy for the releases and its binding are there"
  K -n gate-writer annotate "$(at)" gate-writer krateo.io/paused=true --overwrite >/dev/null || die "the composition was not paused"
  unbound() { local o; o="$(K get validatingadmissionpolicybinding krateo-gate-releases-level --ignore-not-found -o name)" && [ -z "$o" ]; }
  away() { K delete validatingadmissionpolicybinding krateo-gate-releases-level --ignore-not-found && sleep 15 && unbound; }
  row "the binding is taken away and stays away" poll 120 away
  passes() { admin -n gate-writer patch configmap gate-writer-releases --type=merge -p '{"data":{"a.b":"c"}}' --dry-run=server; }
  row "without its binding the policy asks nobody" poll 60 passes
  planted "without its binding, a person without the level is asked for it before writing a release" asked patch configmap gate-writer-releases --type=merge -p '{"data":{"a.b":"c"}}'
  row "and the binding was away until here" unbound
fi
verdict
