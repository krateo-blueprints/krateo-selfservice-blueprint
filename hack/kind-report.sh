#!/usr/bin/env bash
# The report for approvers (docs/gate-writer.md) on a throw-away kind cluster: the program of this checkout with the rights its chart gives it, the kind and the
# approvers' right from gate-writer-crd, and the API server's own checks. Run it on a disposable machine or in CI, never on a person's laptop. The cluster is created
# and deleted inside the script (trap); every call names its own kubeconfig; people are impersonated, nobody signs in.
# Stand-ins: the record, and the ConfigMap in which blueprint-rollout names its approver groups, are written by hand.
# Env: KIND_NODE_IMAGE, KEEP_OUT=<dir> (where the evidence is copied).
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
cluster="report-$$"; work="$(mktemp -d)" || exit 1; kc="$work/kubeconfig"; out="$work/out"; mkdir -p "$out"; v=0.2.9999
cleanup() { [ -n "${KEEP_OUT:-}" ] && mkdir -p "$KEEP_OUT" && cp -R "$out/." "$KEEP_OUT/"
  kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "${work:?}"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "PASS $*"; }
bad() { fail=$((fail+1)); echo "FAIL $*"; }
report() { K -n krateo-system get criticalactionreports critical-actions -o json; }
row() { local t="$1"; shift; if "$@" >"$out/last.txt" 2>&1; then ok "$t"; else bad "$t"; sed 's/^/     /' "$out/last.txt" | tail -8; report 2>/dev/null | jq -c .status; fi; }
die() { echo "FAIL (setup) $*"; K get events -A --sort-by=.lastTimestamp 2>/dev/null | tail -15; K -n gw logs deploy/gate-writer --tail=20 2>/dev/null; exit 1; }
step() { printf '\n== %s (%s)\n' "$*" "$(date -u +%H:%M:%S)"; }
poll() { local end=$((SECONDS + $1)); shift; until "$@" >/dev/null 2>&1; do [ "$SECONDS" -lt "$end" ] || return 1; sleep 1; done; }
for t in kind kubectl helm docker jq; do command -v "$t" >/dev/null || die "$t is missing"; done
# the report in one line: complete, then per record its name, declaration, the digest's last character and each action
says() { [ "$(report | jq -r '.status | [(.complete | tostring)] + [.records[] | .name, .declaration, ((.approvedDigest // "-") | .[-1:]), (.actions[] | .name + "=" + .state)] | join(" ")')" = "$1" ]; }
answers() { local want="$1" o; shift; o="$("$@" 2>&1)"; case "$o" in *"$want"*) return 0;; esac; echo "another answer: $o"; return 1; }
approver() { K --as ann --as-group platform:approvers --as-group system:authenticated "$@"; }
SA=system:serviceaccount:gw:gate-writer
confirmed() { K --as adm --as-group kubeadm:cluster-admins --as-group krateo:loa:2 --as-group system:authenticated "$@"; }   # an administrator with the level a release needs

step "cluster, the program's image, the kind and the approvers' right"
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 180s || die kind
image=ghcr.io/krateo-blueprints/platform-writers
docker build -q -t "$image:$v" "$here/platform-writers" >/dev/null || die image
kind load docker-image "$image:$v" --name "$cluster" >/dev/null 2>&1 || die "image load"
for c in gate-writer gate-writer-crd; do
  cp -R "$here/$c" "$work/$c" && sed "s/CHART_VERSION/$v/" "$here/$c/Chart.yaml" > "$work/$c/Chart.yaml" || die "copy of $c"
done
for n in krateo-system krateo-blueprint-records; do K create namespace $n >/dev/null || die namespace; done
H install gwcrd "$work/gate-writer-crd" -n gw --create-namespace --set 'approverGroups={platform:approvers}' --wait >/dev/null || die "gate-writer-crd"
K wait --for=condition=Established crd/criticalactionreports.blueprints.krateo.io --timeout=60s >/dev/null || die "the kind"
K -n krateo-system create configmap blueprint-rollout-settings --from-literal='approverGroups=["admins","platform:approvers"]' >/dev/null || die settings
record() { # <digest character> <declaration>
  jq -nc --arg d "sha256:$(printf "$1%.0s" $(seq 64))" --arg g "$2" '{apiVersion:"v1",kind:"ConfigMap",metadata:{name:"blueprint-record-shop",namespace:"krateo-blueprint-records"},
    data:{"chart.url":"oci://example.test/c/shop","approved.version":"1.0.0","approved.digest":$d,"approved.by":"b","approved.submittedBy":"a","approved.at":"2026-01-01T00:00:00Z","approved.gate":$g,"approved.resource":"shops"}}' | K apply -f - >/dev/null; }
action() { jq -nc --arg n "$1" --arg l "${2:-Deleting a shop}" '{capability:$n,acr:"urn:krateo:loa:2",label:$l,operations:[{group:"composition.krateo.io",resource:"shops",verbs:["delete"]}]}'; }
record a "[$(action delete-shop)]" || die record
cat > "$work/values.yaml" <<'Y'
enabled: true
slots: 1
interval: 5s
roundDeadline: 15s
Y
gw() { H upgrade --install gw "$work/gate-writer" -n gw -f "$work/values.yaml" "$@" --wait --timeout 4m >/dev/null; }

step "the kind is there, the report is off"
gw || die chart
row "an approver's read answers that there is none, not that it is forbidden" answers NotFound approver -n krateo-system get criticalactionreports critical-actions
row "control: somebody else's read is forbidden" answers Forbidden K --as bob --as-group system:authenticated -n krateo-system get criticalactionreports critical-actions

step "the report is on"
gw --set report.enabled=true || die upgrade
checked() { [ -n "$(K get validatingadmissionpolicy krateo-critical-action-report -o jsonpath='{.status.observedGeneration}')" ]; }
row "the API server has checked the policy" poll 60 checked
row "and has nothing to say about it" [ -z "$(K get validatingadmissionpolicy krateo-critical-action-report -o jsonpath='{.status.typeChecking.expressionWarnings}')" ]
row "the action is in force" poll 90 says "true shop Usable a delete-shop=InForce"
report | tee "$out/report.json" | jq -c .status
row "an approver may read it" approver -n krateo-system get criticalactionreports critical-actions -o name
row "but not list the kind" answers Forbidden approver -n krateo-system get criticalactionreports
row "nor read the program's status" answers Forbidden approver -n gw get configmap gate-writer-status
t1="$(jq -r .status.endedAt "$out/report.json")"
newer() { [[ "$(report | jq -r .status.endedAt)" > "$1" ]]; }
row "it is written again although nothing changed" poll 30 newer "$t1"
record b "[$(action delete-shop)]"; row "another version is approved with the same action: its digest is there, in force" poll 30 says "true shop Usable b delete-shop=InForce"
record b "[$(action delete-shop "Another label")]"; row "its rule changes: pending for the round that writes it" poll 30 says "true shop Usable b delete-shop=Pending"
row "then in force" poll 30 says "true shop Usable b delete-shop=InForce"
K patch validatingadmissionpolicybinding krateo-bp-gate-slot-01 --type=merge -p '{"spec":{"validationActions":["Audit"]}}' >/dev/null
row "somebody makes the rule toothless: it is not reported as in force while it is put right" poll 30 says "true shop Usable b delete-shop=Pending"
poll 30 says "true shop Usable b delete-shop=InForce" || bad "the rule is not back in force"
record c "[$(action delete-shop "Another label"),$(action wipe-shop)]"; row "one action more than there is room for" poll 30 says "true shop Usable c delete-shop=InForce wipe-shop=SlotsFull"
confirmed -n gw patch configmap gate-writer-releases --type=merge -p '{"data":{"all":"a test"}}' >/dev/null || bad "the release could not be written"
row "everything is released" poll 30 says "true shop Usable c delete-shop=Released wipe-shop=Released"
row "and the report says so" [ "$(report | jq -r .status.allReleased)" = true ]
confirmed -n gw patch configmap gate-writer-releases --type=merge -p '{"data":{"all":null}}' >/dev/null || bad "the release could not be taken back"
poll 40 says "true shop Usable c delete-shop=InForce wipe-shop=SlotsFull" || bad "the actions are not back in force"
binding="$(K -n krateo-blueprint-records get rolebinding gate-writer-records -o json | jq 'del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp, .metadata.managedFields)')"
K -n krateo-blueprint-records delete rolebinding gate-writer-records >/dev/null
row "the records cannot be read: half a report, and nothing in it" poll 40 says "false"
K create -f - <<< "$binding" >/dev/null || die "the binding"
row "the right is back: in force again" poll 60 says "true shop Usable c delete-shop=InForce wipe-shop=SlotsFull"

step "who may write it, and what"
put() { # <jq change> [kubectl options]
  local f="$1"; shift
  report | jq "$f" | K "$@" replace --raw '/apis/blueprints.krateo.io/v1alpha1/namespaces/krateo-system/criticalactionreports/critical-actions/status?dryRun=All&fieldValidation=Strict' -f - 2>&1; }
row "an administrator's write of the status is refused" answers "only the gate writer writes the report" put '.status.complete = false'
K -n gw scale deploy gate-writer --replicas=0 >/dev/null
stopped() { [ -z "$(K -n gw get pods -l app.kubernetes.io/name=gate-writer --field-selector=status.phase=Running -o name)" ]; }
poll 60 stopped || die "the program did not stop"
row "control: the same write with the program's account passes" answers '"complete":false' put '.status.complete = false' --as "$SA"
row "a field the kind does not know is refused, not dropped" answers 'unknown field' put '.status.note = "x"' --as "$SA"
row "so is a word it does not know" answers 'Unsupported value' put '.status.records[0].actions[0].state = "Fine"' --as "$SA"
row "and a digest that is none" answers 'should match' put '.status.records[0].approvedDigest = "latest"' --as "$SA"
row "an object of another name is refused" answers 'the one object of this kind is called critical-actions' K -n krateo-system create --dry-run=server -f - <<< '{"apiVersion":"blueprints.krateo.io/v1alpha1","kind":"CriticalActionReport","metadata":{"name":"another"}}'
t2="$(report | jq -r .status.endedAt)"; sleep 12
row "the program is stopped: the time stands still" [ "$(report | jq -r .status.endedAt)" = "$t2" ]
can() { K auth can-i "$@" --as "$SA" 2>/dev/null; }
R=criticalactionreports.blueprints.krateo.io
row "asked, the program may neither create nor delete a report, nor write anything but the status" [ "$(can create $R -n krateo-system) $(can delete $R/critical-actions -n krateo-system) $(can update $R/critical-actions -n krateo-system)" = "no no no" ]
row "control: asked, it may write the status" [ "$(can update $R/critical-actions --subresource=status -n krateo-system)" = yes ]

step "the two lists of approver groups"
lists() { bash "$here/hack/check-approver-groups.sh" --kubeconfig "$kc" --context "kind-$cluster"; }
row "they differ: the group that approves and cannot read is named" answers "DIFFERENT admins may approve and not read the report" lists
H upgrade gwcrd "$work/gate-writer-crd" -n gw --set 'approverGroups={platform:approvers,admins}' >/dev/null || die upgrade
row "they are the same" answers "SAME 2 group(s)" lists

step "the way back"
slot() { K get validatingadmissionpolicy krateo-bp-gate-slot-01 -o json | jq -cS .spec; }
before="$(slot)"; gw || die upgrade
none() { local o; o="$(K get "$@" --ignore-not-found -o name)" && [ -z "$o" ]; }
row "the object is gone" none -n krateo-system criticalactionreports critical-actions
row "the policy is gone" none validatingadmissionpolicy krateo-critical-action-report
row "the program's right is gone" none -n krateo-system role gate-writer-report
row "no rule changed" [ "$(slot)" = "$before" ]
row "an approver's read answers NotFound again" answers NotFound approver -n krateo-system get criticalactionreports critical-actions
H uninstall gwcrd -n gw --wait >/dev/null || die uninstall
row "the kind goes with its chart" poll 30 none crd criticalactionreports.blueprints.krateo.io
row "and so does the approvers' right" none -n krateo-system role critical-action-report-reader
echo; echo "== END pass=$pass fail=$fail"; [ "$fail" -eq 0 ]
