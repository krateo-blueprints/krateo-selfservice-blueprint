#!/usr/bin/env bash
# The levels of the consoles (docs/gate-writer.md) on a throw-away kind cluster: the program of this checkout with the rights the chart gives it writes
# blueprint-console-levels, the policy keeps everybody else from its data, and the gate check says when an answer is too old to count. Run it on a disposable
# machine or in CI, never on a person's laptop. The cluster is created and deleted inside the script (trap); every call names its own kubeconfig.
#
# Real: the image, the chart, its rights and policies, the API server. Stand-ins: the reports are written in the name of the listed controller's account, the
# records and the customers' list by hand, and the check runs on this machine with the clock moved instead of a wait of 15 minutes.
# Env: KIND_NODE_IMAGE, KEEP_OUT=<dir> (where the evidence is copied).
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
cluster="levels-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"; out="$work/out"; mkdir -p "$out"; v=0.2.9999
cleanup() { [ -n "${KEEP_OUT:-}" ] && mkdir -p "$KEEP_OUT" && cp -R "$out/." "$KEEP_OUT/"
  kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "PASS $*"; }
bad() { fail=$((fail+1)); echo "FAIL $*"; }
row() { local t="$1"; shift; if "$@" >"$out/last.txt" 2>&1; then ok "$t"; else bad "$t"; sed 's/^/     /' "$out/last.txt" | tail -8; levels; fi; }
die() { echo "FAIL (setup) $*"; K get events -A --sort-by=.lastTimestamp 2>/dev/null | tail -15; K -n gw logs deploy/gate-writer --tail=20 2>/dev/null; exit 1; }
step() { printf '\n== %s (%s)\n' "$*" "$(date -u +%H:%M:%S)"; }
poll() { local end=$((SECONDS + $1)); shift; until "$@" >/dev/null 2>&1; do [ "$SECONDS" -lt "$end" ] || return 1; sleep 2; done; }
for t in kind kubectl helm docker jq; do command -v "$t" >/dev/null || die "$t is missing"; done
L=blueprint-console-levels; rep=krateo-console-reports; acct=system:serviceaccount:krateo-system:selfservicekrateoes-v0-2-177
levels() { K -n krateo-system get configmap $L -o jsonpath='{.data.openstack}'; echo; }
says() { [ "$(levels | jq -r '[.mark // "-", .enforced, .why // "-"] | join(" ")')" = "$1" ]; }

step "cluster, the program's image, the chart"
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 180s || die kind
image=ghcr.io/krateo-blueprints/platform-writers
docker build -q -t "$image:$v" "$here/platform-writers" >/dev/null || die image
kind load docker-image "$image:$v" --name "$cluster" >/dev/null 2>&1 || die "image load"
cp -R "$here/gate-writer" "$work/gate-writer"; sed -i.bak "s/CHART_VERSION/$v/" "$work/gate-writer/Chart.yaml"; rm "$work/gate-writer/Chart.yaml.bak"
for n in krateo-system krateo-blueprint-records; do K create namespace $n >/dev/null || die namespace; done
K -n krateo-system create configmap selfservice-platform --from-literal=openstack-sso-tenants=acme.dev,other.dev >/dev/null || die list
record() { # [console mark] [submitter]
  jq -nc --arg c "${1:-}" --arg s "${2:-a}" --arg d "sha256:$(printf 'a%.0s' $(seq 64))" '{apiVersion:"v1",kind:"ConfigMap",metadata:{name:"blueprint-record-openstack",namespace:"krateo-blueprint-records"},
    data:({"approved.version":"1.4.0","approved.digest":$d,"approved.by":"b","approved.submittedBy":$s,"approved.at":"2026-01-01T00:00:00Z"} + (if $c == "" then {} else {"approved.console":$c} end))}' | K apply -f - >/dev/null; }
record || die record
cat > "$work/values.yaml" <<'Y'
enabled: true
slots: 2
interval: 5s
roundDeadline: 15s
consoleLevels: {enabled: true}
check: {enabled: true, suspend: true, consoleNamespace: krateo-console-reports}
consoleReports:
  create: true
  writers:
    - {blueprint: openstack, consoles: [keystone], namespace: krateo-system, plural: selfservicekrateoes, customers: {namespace: krateo-system, configMap: selfservice-platform, key: openstack-sso-tenants}}
Y
H install gw "$work/gate-writer" -n gw --create-namespace -f "$work/values.yaml" --wait --timeout 4m >/dev/null || die chart
for p in krateo-console-levels-writer krateo-console-reports-writers; do
  poll 60 sh -c "[ -n \"\$(kubectl --kubeconfig '$kc' get validatingadmissionpolicy $p -o jsonpath='{.status.observedGeneration}')\" ]"
  row "the API server's type check has nothing to say about $p" [ -z "$(K get validatingadmissionpolicy $p -o jsonpath='{.status.typeChecking.expressionWarnings}')" ]; done

step "what the program says, step by step"
K create clusterrole test-writer --verb=get,list,create,update,patch,delete --resource=configmaps >/dev/null
K create clusterrolebinding test-writer --clusterrole=test-writer --serviceaccount=krateo-system:selfservicekrateoes-v0-2-177 --serviceaccount=default:other >/dev/null
report() { # <owner> <found> <written> <confirmed>
  jq -nc --arg o "$1" --arg f "$2" --arg w "$3" --arg c "$4" '{apiVersion:"v1",kind:"ConfigMap",metadata:{name:("tenant-"+$o+"-dev-console-state"),namespace:"krateo-console-reports",
    labels:{"krateo.io/purpose":"console-state","selfservice.krateo.io/customer-namespace":("tenant-"+$o),"selfservice.krateo.io/cluster":"dev"}},data:{blueprint:"openstack",console:"keystone",clientId:"c",found:$f,written:$w,confirmed:$c}}' \
    | K --as "$acct" apply -f - >/dev/null; }
row "no report yet, two customers listed: not verified" poll 60 says "- notVerified missing"
K delete validatingadmissionpolicybinding krateo-console-reports-writers >/dev/null   # made again, so that the rule's first minute starts here
H upgrade gw "$work/gate-writer" -n gw -f "$work/values.yaml" >/dev/null || die upgrade
report acme yes off off && report other unused "" "" || die report
sleep 65   # a report counts when it was made more than a minute after the rule
row "both reports are from the rule's first minute: they do not count" says "- notVerified missing"
K -n $rep delete configmap -l krateo.io/purpose=console-state >/dev/null; report acme yes off off || die report
sleep 12; row "one of the two listed customers has no report: not verified" says "- notVerified missing"
report other unused "" "" || die report
row "both report, one of them unused, and nothing is approved yet: the level can be set" poll 60 says "- yes -"
record '{"clientId":"keystone","requiresAcr":"urn:krateo:loa:2"}' || die record
row "a mark is approved and not written: pending" poll 60 says "gold pending open"
report acme yes gold "not confirmed"; sleep 12; row "written and not confirmed: still pending" says "gold pending open"
report acme yes gold gold
row "confirmed: in force" poll 60 says "gold yes -"
levels | tee "$out/levels.json"
row "the key names no customer and no number of customers" sh -c '! grep -qE "acme|other|customers" "$1"' _ "$out/levels.json"
row "the names are in the program's status" sh -c "kubectl --kubeconfig '$kc' -n gw get configmap gate-writer-status -o jsonpath='{.data.status}' | jq -e '.consoles[0].customers == 1 and .consolesError == \"\"'"
row "the key says that nothing is applied" sh -c 'jq -e ".applies == \"notSet\"" "$1"' _ "$out/levels.json"
decided() { K -n gw get configmap gate-writer-status -o jsonpath='{.data.status}' | jq -r '.consoles[0].apply // "set"'; }
row "and the status says that nobody decided" [ "$(decided)" = notSet ]
report acme yes silver silver; row "every console is confirmed at another level: that one is named, and the answer is no" poll 60 says "gold no platformLevel"
row "the level that applies is named" [ "$(levels | jq -r .level)" = silver ]
report acme yes gold gold; poll 60 says "gold yes -"
record "" b; row "the submitter's own approval takes the level away: it stays, and the answer says so" poll 60 says "gold notVerified approval"
record '{"clientId":"keystone","requiresAcr":"urn:krateo:loa:2"}'; row "approved by a second person: in force again" poll 60 says "gold yes -"
report acme none "" ""; row "the client is gone: not verified" poll 60 says "gold notVerified client"
report acme yes gold gold; poll 60 says "gold yes -"
K delete validatingadmissionpolicybinding krateo-console-reports-writers >/dev/null
row "the rule for who may write a report is not bound any more: not verified" poll 60 says "gold notVerified rule"
H upgrade gw "$work/gate-writer" -n gw -f "$work/values.yaml" >/dev/null || die upgrade
row "the reports from before the rule came back do not count" poll 60 says "gold notVerified missing"
sleep 65; K -n $rep delete configmap -l krateo.io/purpose=console-state >/dev/null; report acme yes gold gold; report other unused "" ""
row "written again under the rule, they do" poll 60 says "gold yes -"
row "an upgrade of the chart leaves the data alone" says "gold yes -"
applies() { [ "$(levels | jq -r .applies)" = "$1" ]; }
H upgrade gw "$work/gate-writer" -n gw -f "$work/values.yaml" --set consoleLevels.apply=always --wait --timeout 3m >/dev/null || die upgrade
row "applying switched on: the key says so" poll 60 applies yes
is_set() { [ "$(decided)" = set ]; }
row "and the status has nothing to add" poll 30 is_set
# the setting left out again; the status is written at the end of the round that wrote the key
H upgrade gw "$work/gate-writer" -n gw -f "$work/values.yaml" --wait --timeout 3m >/dev/null || die upgrade
undecided() { [ "$(decided)" = notSet ]; }
row "left out again: the status says so" poll 60 undecided
row "and it goes on applying" applies yes
H upgrade gw "$work/gate-writer" -n gw -f "$work/values.yaml" --set consoleLevels.apply=never --wait --timeout 3m >/dev/null || die upgrade
row "switched off in so many words: applied no more" poll 60 applies no

step "who may write the levels"
other() { K --as system:serviceaccount:default:other -n krateo-system "$@" --dry-run=server 2>&1; }
refused() { local o; o="$("$@" 2>&1)"; case "$o" in *"only the gate writer writes the levels of the consoles"*) return 0;; esac; echo "another answer: $o"; return 1; }
P='{"data":{"openstack":"{\"enforced\":\"yes\"}"}}'
row "another account that may update ConfigMaps is refused" refused other patch configmap $L --type=merge -p "$P"
row "so is an administrator" refused K -n krateo-system patch configmap $L --type=merge -p "$P" --dry-run=server
row "a label may change" other label configmap $L a=b
row "another ConfigMap there is not concerned" other patch configmap selfservice-platform --type=merge -p '{"data":{"x":"y"}}'
jq '.validations[0].expression = "true" | {spec:.}' <(K get validatingadmissionpolicy krateo-console-levels-writer -o json | jq .spec) > "$work/open.json"
K get validatingadmissionpolicy krateo-console-levels-writer -o json | jq '{apiVersion,kind,metadata:{name:.metadata.name,labels:.metadata.labels,annotations:.metadata.annotations},spec}' > "$work/policy.json"
K patch validatingadmissionpolicy krateo-console-levels-writer --type=merge --patch-file "$work/open.json" >/dev/null || die "planted policy"
through() { ! refused other patch configmap $L --type=merge -p "$P"; }
row "planted: with the rule opened the same write goes through" poll 45 through
K apply -f "$work/policy.json" >/dev/null 2>&1; poll 45 refused other patch configmap $L --type=merge -p "$P" || bad "the rule is not back"

step "an answer that is too old"
export KUBECONFIG="$kc" REPORTS_POLICY; REPORTS_POLICY="$(K -n gw get deploy gate-writer -o json | jq -r '.spec.template.spec.containers[0].env[] | select(.name == "REPORTS_POLICY") | .value')"
check() { GW_NS=gw REC_NS=krateo-blueprint-records CONSOLE_NS=$rep CONSOLE_LEVELS_NS=krateo-system SLOTS=2 WORK_DIR="$work/check" EVALUATE_JQ="$here/gate-writer/files/evaluate.jq" \
  LEVELS_JSON='{"urn:krateo:loa:2":{"acr":"gold","group":"g"}}' NOW_EPOCH="$1" sh "$here/gate-writer/files/check.sh" | tee -a "$out/check.jsonl"; }
state() { [ "$(check "$1" | jq -r 'select(.event == "krateo.gate.levels") | .enforced + " " + .state')" = "$2" ]; }
row "while the program runs its answer is current" state "$(date +%s)" "yes current"
K -n gw scale deploy gate-writer --replicas=0 >/dev/null; poll 60 sh -c "[ -z \"\$(kubectl --kubeconfig '$kc' -n gw get pods -l app.kubernetes.io/name=gate-writer --field-selector=status.phase=Running -o name)\" ]" || die "the program did not stop"
before="$(levels)"; sleep 12
row "stopped, it leaves its last answer behind, which still says yes" sh -c '[ "$1" = "$2" ] && case "$1" in *"\"enforced\":\"yes\""*) ;; *) false;; esac' _ "$before" "$(levels)"
at="$(levels | jq -r '.checkedAt | fromdateiso8601')"
row "15 minutes later it still counts" state $((at + 900)) "yes current"
row "a second after that it does not" state $((at + 901)) "yes notVerified"
row "nor for a reader whose clock is more than a minute behind it" state $((at - 61)) "yes notVerified"
sa() { K auth can-i "$@" --as system:serviceaccount:gw:gate-writer 2>/dev/null; }
row "asked, the program may not create or delete the levels, nor write a report" [ "$(sa create configmaps -n krateo-system) $(sa delete configmaps/$L -n krateo-system) $(sa update configmaps -n $rep)" = "no no no" ]
row "control: asked, it may update the levels" [ "$(sa update configmaps/$L -n krateo-system)" = yes ]

H uninstall gw -n gw --wait >/dev/null
row "an uninstall keeps the ConfigMap" K -n krateo-system get configmap $L
echo; echo "== END pass=$pass fail=$fail"; [ "$fail" -eq 0 ]
