#!/usr/bin/env bash
# The break-glass audit records, live: this chart from the working tree on a disposable kind cluster, with a real OpenTelemetry collector
# (public image, OTLP/HTTP receiver, file exporter) as the controller's endpoint.
#
#   usage: SCRATCH=<empty dir> [RESULTS=<dir>] bash hack/kind-audit-test.sh
#
# It proves, with numbers:
#   1. one record per step for all five steps (requested, approved, denied, revoked, expired), with the people, the scope, the times;
#   2. the policy refuses status.audit to everybody but the controller (system:masters included);
#   3. a restart in the middle: the controller is scaled to zero, a revoke, an approval and an expiry happen while it is down, and after it
#      comes back every step is recorded once (nothing lost, nothing recorded twice);
#   4. the collector down (first a collector that accepts the connection and never answers, then none at all): expiry and revocation still
#      happen in time (measured against the same run with the collector up), the unsent count in the pass summary rises, and the records arrive
#      once the collector is back, with the times of the steps, not of the arrival;
#   5. a grant is deleted only after it has ended and every step is recorded: real deletions, the collector away and the controller's pod
#      replaced, every case as a table with one planted fault per protection, a collection deletion, the garbage collector, the records
#      switched off and on again, and an uninstall that ends although grants wait.
# RESULTS gets the collector's file (OTLP/JSON, one export request per line), the controller's log and a summary of the measures.
# Like hack/kind-test.sh: ONE script owns the cluster (created, checked, deleted in a trap); every call names --kubeconfig and --context; people
# are impersonated; no Secret is read.
set -uo pipefail
: "${SCRATCH:?an empty scratch directory}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
NAME=${NAME:-bg-audit}
REL_NS=krateo-system TNS=audit-test
RESULTS=${RESULTS:-$SCRATCH/results}; mkdir -p "$RESULTS"
KC="$SCRATCH/kubeconfig"; CTX="kind-$NAME"
k() { kubectl --kubeconfig "$KC" --context "$CTX" "$@"; }
h() { helm --kubeconfig "$KC" --kube-context "$CTX" "$@"; }
A() { k --as=admin-a --as-group=admins "$@"; }
B() { k --as=admin-b --as-group=admins --as-group=krateo:loa:2 "$@"; }
C() { k --as=admin-c --as-group=admins "$@"; }
ROOT() { k --as=root --as-group=system:masters "$@"; }
N=0 FAILS=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
step() { echo; echo "== $* =="; }
measure() { echo "$*" | tee -a "$RESULTS/measures.txt"; }
cleanup() {
  rc=$?
  k -n "$REL_NS" logs deploy/break-glass-controller --tail=-1 > "$RESULTS/controller.log" 2>/dev/null || true
  [ -s "$RESULTS/controller.log" ] || cat "$SCRATCH"/controller-*.log > "$RESULTS/controller.log" 2>/dev/null || true
  fetch >/dev/null 2>&1 || true
  echo; echo "== delete the cluster $NAME =="
  kind delete cluster --name "$NAME" 2>&1 | tail -2
  if kind get clusters 2>/dev/null | grep -qx "$NAME"; then echo "FAIL  cluster $NAME still exists"; rc=1; else echo "PASS  cluster $NAME is gone"; fi
  [ "$FAILS" = 0 ] || rc=1
  echo; echo "$N checks, $FAILS failed"
  exit "$rc"
}
trap cleanup EXIT
for t in kind helm kubectl jq yq; do command -v $t >/dev/null || { echo "need $t"; exit 2; }; done
S=$(mktemp -d); export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
cp -R "$HERE" "$S/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$S/chart/Chart.yaml"
NAMES="$HERE/files/audit-names.json"
KEY() { jq -r --arg k "$1" '.keys[$k]' "$NAMES"; }
REASON="AUDIT-LIVE-REASON-TEXT checking the payroll job"
COLLECTOR_IMAGE=${COLLECTOR_IMAGE:-docker.io/otel/opentelemetry-collector-contrib:0.158.0@sha256:c5918f78992ee73b0d6f0e599423ac5ec52dd5d9726733114d6eca53d5a32ed5}
BUSYBOX_IMAGE=${BUSYBOX_IMAGE:-docker.io/library/busybox:1.36.1@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662}
PYTHON_IMAGE=${PYTHON_IMAGE:-docker.io/library/python:3.13-alpine@sha256:2dafa4c95926379dcc636436837cce19e084c7c42cf65f141e011529febca06e}

grant_yaml() { printf 'apiVersion: breakglass.krateo.io/v1alpha1\nkind: Grant\nmetadata: {name: %s}\nspec: {requester: admin-a, reason: "%s", scope: %s, duration: %s}\n' "$1" "$REASON" "${3:-view}" "$2"; }
file_grant() { grant_yaml "$1" "$2" "${3:-view}" | A create -f - >/dev/null; }
approve() { B patch grants "$1" --subresource=status --type=merge -p '{"status":{"phase":"Approved","approvedBy":"admin-b"}}' >/dev/null; }
deny() { B patch grants "$1" --subresource=status --type=merge -p '{"status":{"phase":"Denied","deniedBy":"admin-b"}}' >/dev/null; }
revoke() { C patch grants "$1" --subresource=status --type=merge -p '{"status":{"phase":"Revoked","revokedBy":"admin-c"}}' >/dev/null; }
phase() { k get grants "$1" -o jsonpath='{.status.phase}' 2>/dev/null; }
uid() { k get grants "$1" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
field() { k get grants "$1" -o json 2>/dev/null | jq -r "$2"; }
bound() { [ -n "$(k get clusterrolebindings -l "breakglass.krateo.io/grant=$1" -o name 2>/dev/null)" ]; }
recorded() { k get grants "$1" -o json 2>/dev/null | jq -r '(.status.audit.recorded // []) | sort | join(",")'; }
epoch() { jq -rn --arg t "$1" '$t | sub("\\.[0-9]+";"") | fromdateiso8601'; }
# until_true <seconds> <cmd...>: polls every second; prints the seconds it took
until_true() { local t=$1 i; shift; for ((i = 0; i < t; i++)); do "$@" >/dev/null 2>&1 && { echo "$i"; return 0; }; sleep 1; done; echo "$t"; return 1; }
is_phase() { [ "$(phase "$1")" = "$2" ]; }
not_bound() { ! bound "$1"; }
has_recorded() { [ "$(recorded "$1")" = "$2" ]; }
# the collector's file, and the records in it: {id, t, o, a: {key: value}}
fetch() { k -n "$TNS" exec deploy/collector -c reader -- cat /data/logs.jsonl > "$RESULTS/collector.jsonl" 2>/dev/null; }
# a record's id here: <request id>/<action> (the request id is shared by every step of a grant; the action tells the step)
records() { fetch; jq -c --arg k "$(KEY recordId)" --arg ka "$(KEY action)" '.resourceLogs[]?.scopeLogs[]?.logRecords[]?
  | {id: "\([.attributes[] | select(.key == $k) | .value.stringValue] | first)/\([.attributes[] | select(.key == $ka) | .value.stringValue] | first)",
     e: (.eventName // ""), t: .timeUnixNano, o: .observedTimeUnixNano,
     a: (.attributes | map({key: .key, value: (.value.stringValue // .value.intValue // .value.boolValue)}) | from_entries)}' "$RESULTS/collector.jsonl"; }
# rid <uid>: the request id as the audit schema owner specified it, computed independently (Python's hashlib); key <uid> <step>: a record's id
rid() { python3 -I -c 'import hashlib,base64,sys; print(base64.urlsafe_b64encode(hashlib.sha256(("grant:" + sys.argv[1]).encode()).digest()[:16]).decode().rstrip("="))' "$1"; }
key() { echo "$(rid "$1")/$(jq -r --arg s "$2" '.actions[$s]' "$NAMES")"; }
count_id() { records | jq -s --arg id "$1" '[.[] | select(.id == $id)] | length'; }
rec() { records | jq -s -c --arg id "$1" '[.[] | select(.id == $id)] | last // {}'; }
ra() { jq -r --arg k "$(KEY "$1")" '.a[$k] // "ABSENT" | tostring'; }
ns() { echo "$(epoch "$1")000000000"; }
unsent_max() { k -n "$REL_NS" logs deploy/break-glass-controller --tail=-1 --since="${1}s" 2>/dev/null | sed -n 's/.*errors, \([0-9]*\) audit records unsent.*/\1/p' | sort -n | tail -1; }
# expect one record per step for each <grant>:<steps comma list>, and no other step of that grant
expect_once() { local g=$1 want=$2 u s c got
  u=$(uid "$g")
  for s in requested approved denied revoked expired; do
    c=$(count_id "$(key "$u" "$s")")
    if [[ ",$want," == *",$s,"* ]]; then [ "$c" = 1 ] && pass "$g: exactly one $s record" || fail "$g: $c $s record(s), want 1"
    else [ "$c" = 0 ] || fail "$g: $c $s record(s), want none"; fi
  done; }

step "0. The cluster, a real collector, the chart with the records on"
kind create cluster --name "$NAME" --kubeconfig "$KC" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 180s > "$S/kind.log" 2>&1 || { tail -5 "$S/kind.log"; exit 1; }
k create namespace "$TNS" >/dev/null
measure "the API server: $(k version -o json 2>/dev/null | jq -r .serverVersion.gitVersion)"
k apply -f - >/dev/null <<Y
apiVersion: v1
kind: ConfigMap
metadata: {name: collector, namespace: $TNS}
data:
  config.yaml: |
    receivers:
      otlp:
        protocols:
          http: {endpoint: "0.0.0.0:4318"}
    exporters:
      file: {path: /data/logs.jsonl, flush_interval: 500ms}
    service:
      pipelines:
        logs: {receivers: [otlp], exporters: [file]}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: collector, namespace: $TNS}
spec:
  replicas: 1
  selector: {matchLabels: {app: collector}}
  template:
    metadata: {labels: {app: collector}}
    spec:
      securityContext: {fsGroup: 10001}
      containers:
        - name: otelcol
          image: $COLLECTOR_IMAGE
          args: ["--config=/etc/otel/config.yaml"]
          volumeMounts: [{name: cfg, mountPath: /etc/otel}, {name: data, mountPath: /data}]
        - name: reader
          image: $BUSYBOX_IMAGE
          command: ["sh", "-c", "sleep 86400"]
          volumeMounts: [{name: data, mountPath: /data}]
      volumes: [{name: cfg, configMap: {name: collector}}, {name: data, emptyDir: {}}]
---
# accepts every connection and never answers: a collector that hangs (keeps each socket open, reads nothing back)
apiVersion: apps/v1
kind: Deployment
metadata: {name: hang, namespace: $TNS}
spec:
  replicas: 1
  selector: {matchLabels: {app: hang}}
  template:
    metadata: {labels: {app: hang}}
    spec:
      containers:
        - name: hang
          image: $PYTHON_IMAGE
          command: ["python3", "-c", "import socket\ns = socket.socket()\ns.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)\ns.bind(('', 4318))\ns.listen(128)\nkept = []\nwhile True:\n    kept.append(s.accept()[0])"]
---
apiVersion: v1
kind: Service
metadata: {name: collector, namespace: $TNS}
spec:
  selector: {app: collector}
  ports: [{port: 4318, targetPort: 4318}]
Y
k -n "$TNS" rollout status deploy/collector --timeout=240s >/dev/null && k -n "$TNS" rollout status deploy/hang --timeout=240s >/dev/null \
  && pass "the collector ($COLLECTOR_IMAGE) and the hanging stand-in run" || { fail "the collector did not start"; k -n "$TNS" get pods; exit 1; }
HSET=(--set pamHop.serviceAccount.name=gw-pam-hop --set testing.allowShortDurations=true --set controller.intervalSeconds=3
      --set controller.audit.endpoint="http://collector.$TNS.svc:4318" --set controller.audit.timeoutSeconds=3
      --set controller.audit.backoffMaxSeconds=10)   # the doubling itself is unit-tested; here the waits stay short
h upgrade --install break-glass "$S/chart" -n "$REL_NS" --create-namespace --wait --timeout 5m "${HSET[@]}" > "$S/bg.log" 2>&1 \
  && pass "break-glass installed with controller.audit.endpoint=http://collector.$TNS.svc:4318, timeout 3s, interval 3s" || { tail -8 "$S/bg.log"; fail "install"; exit 1; }
k -n "$REL_NS" rollout status deploy/break-glass-controller --timeout=240s >/dev/null && pass "the controller is rolled out" || { fail "controller"; exit 1; }
out=$(k -n "$REL_NS" exec deploy/break-glass-controller -- sh -c 'command -v curl && curl --version | head -1' 2>&1)
[ -n "$out" ] && grep -q curl <<<"$out" && pass "curl is in the controller's image: $(tail -1 <<<"$out" | cut -c1-60)" || fail "no curl in the image: $out"
# what the real collector answers for a full success: the controller accepts only a JSON object with nothing rejected
ans=$(k -n "$REL_NS" exec deploy/break-glass-controller -- curl -sS -m 5 -H 'Content-Type: application/json' --data-binary '{"resourceLogs":[]}' "http://collector.$TNS.svc:4318/v1/logs" 2>&1)
measure "the collector's answer to a full success: $ans"
jq -e 'type == "object" and ((.partialSuccess.rejectedLogRecords // 0) | tonumber) == 0' <<<"$ans" >/dev/null 2>&1 && pass "that answer is a JSON object rejecting nothing" || fail "unexpected answer to a full success: $ans"
for _ in $(seq 1 60); do out=$(grant_yaml probe 1m | A create --dry-run=server -f - 2>&1); grep -q created <<<"$out" && break; sleep 2; done
for _ in $(seq 1 60); do out=$(grant_yaml probe 1m | sed 's/requester: admin-a/requester: admin-b/' | A create --dry-run=server -f - 2>&1); grep -qF "spec.requester must be the authenticated user" <<<"$out" && break; sleep 2; done
grep -qF "spec.requester must be the authenticated user" <<<"$out" && pass "the grant policy is in force" || { fail "the grant policy is not in force: $out"; exit 1; }

step "1. All five steps, the collector up"
file_grant e1 12s; approve e1
t=$(until_true 60 is_phase e1 Active) && pass "e1 Active after ${t}s"
exp=$(epoch "$(field e1 .status.expiresAt)")
until_true 90 not_bound e1 >/dev/null; gone=$(date +%s)
measure "expiry lateness, collector UP: e1 binding gone $((gone - exp))s after expiresAt"
file_grant d1 1m; deny d1
file_grant r1 1m; approve r1; until_true 60 is_phase r1 Active >/dev/null; sleep 2
t0=$(date +%s); revoke r1; until_true 60 not_bound r1 >/dev/null; t1=$(date +%s)
measure "revoke latency, collector UP: r1 binding gone $((t1 - t0))s after the revoke"
for g in "e1 approved,expired,requested" "d1 denied,requested" "r1 approved,requested,revoked"; do
  set -- $g; t=$(until_true 60 has_recorded "$1" "$2") && pass "$1: status.audit.recorded = $2 after ${t}s" || fail "$1: recorded '$(recorded "$1")', want $2"
done
expect_once e1 requested,approved,expired; expect_once d1 requested,denied; expect_once r1 requested,approved,revoked
u=$(uid e1); r=$(rec "$(key "$u" requested)")
[ "$(jq -r .t <<<"$r")" = "$(ns "$(field e1 .metadata.creationTimestamp)")" ] && pass "requested: the record's time is the grant's creationTimestamp" || fail "requested time $(jq -r .t <<<"$r")"
[ "$(ra actor <<<"$r")/$(ra actorClass <<<"$r")/$(ra affectedUser <<<"$r")/$(ra actedBy <<<"$r")/$(ra actedBySource <<<"$r")" = "system:serviceaccount:$REL_NS:break-glass-controller/controller/admin-a/admin-a/admission" ] \
  && pass "requested: the controller is the actor, admin-a affected and acted (admission)" || fail "requested attributes: $(jq -c .a <<<"$r")"
[ "$(ra scope <<<"$r")/$(ra scopeName <<<"$r")/$(ra targetNamespace <<<"$r")/$(ra justificationGiven <<<"$r")/$(ra timeSource <<<"$r")" = "view/view/ABSENT/true/stored" ] && pass "requested: scope view, scope_name view, cluster-wide, a justification given, time source stored" || fail "requested: $(jq -c .a <<<"$r")"
[ "$(jq -r '.o != null' <<<"$r")" = true ] && pass "requested: observedTimeUnixNano set" || fail "no observedTimeUnixNano"
[ "$(ra recordId <<<"$r")" = "$(rid "$u")" ] && pass "the request id is SHA-256(grant:uid)[:16] base64url ($(ra recordId <<<"$r"))" || fail "request id $(ra recordId <<<"$r"), want $(rid "$u")"
[ "$(jq -r .e <<<"$r")" = audit ] && pass "the collector kept the LogRecord's EventName" || measure "the collector did NOT keep the LogRecord's EventName (event.name attribute only): $COLLECTOR_IMAGE"
r=$(rec "$(key "$u" approved)")
[ "$(ra actedBy <<<"$r")/$(ra affectedUser <<<"$r")/$(ra recordId <<<"$r")" = "admin-b/admin-a/$(rid "$u")" ] && pass "approved: acted by admin-b, admin-a affected, the same request id" || fail "approved: $(jq -c .a <<<"$r")"
[ "$(ra notBefore <<<"$r")/$(ra expiresAt <<<"$r")" = "$(field e1 .status.approvedAt)/$(field e1 .status.expiresAt)" ] && pass "approved: not_before = approvedAt, expires_at = expiresAt (RFC 3339 text)" || fail "approved not_before/expires_at $(ra notBefore <<<"$r")/$(ra expiresAt <<<"$r")"
r=$(rec "$(key "$u" expired)")
[ "$(ra actor <<<"$r")/$(ra actedBy <<<"$r")/$(ra timeSource <<<"$r")" = "system:serviceaccount:$REL_NS:break-glass-controller/ABSENT/stored" ] && pass "expired: the controller is the actor, nobody acted, time source stored" || fail "expired: $(jq -c .a <<<"$r")"
[ "$(jq -r .t <<<"$r")" = "$(ns "$(field e1 .status.audit.times.expired)")" ] && pass "expired: time = the time the controller wrote with the end" || fail "expired time"
measure "expired: written $(( $(epoch "$(field e1 .status.audit.times.expired)") - exp ))s after expiresAt"
r=$(rec "$(key "$(uid d1)" denied)")
[ "$(ra actedBy <<<"$r")/$(ra affectedUser <<<"$r")/$(ra notBefore <<<"$r")/$(ra timeSource <<<"$r")" = "admin-b/admin-a/ABSENT/observed" ] && pass "denied: acted by admin-b, admin-a affected, no not_before, observed" || fail "denied: $(jq -c .a <<<"$r")"
r=$(rec "$(key "$(uid r1)" revoked)"); rt=$(( $(jq -r .t <<<"$r") / 1000000000 ))
[ "$(ra actedBy <<<"$r")/$(ra actedBySource <<<"$r")/$(ra timeSource <<<"$r")" = "admin-c/admission/observed" ] && pass "revoked: acted by admin-c (admission), observed" || fail "revoked: $(jq -c .a <<<"$r")"
measure "revoked: the record's time is $((rt - t0))s after the revoke was sent (observation)"
grep -qF "AUDIT-LIVE-REASON-TEXT" "$RESULTS/collector.jsonl" && fail "the reason's text reached the collector" || pass "the reason's text is in no record"

step "2. Only the controller writes status.audit"
for who in A B ROOT; do
  out=$($who patch grants e1 --subresource=status --type=merge -p '{"status":{"audit":{"recorded":["requested"]}}}' 2>&1)
  grep -qF "status.audit is written by the break-glass controller only" <<<"$out" && pass "$who cannot rewrite status.audit.recorded" || fail "$who: $out"
done
file_grant p1 1m
out=$(B patch grants p1 --subresource=status --type=merge -p '{"status":{"phase":"Approved","approvedBy":"admin-b","audit":{"recorded":["requested","approved"]}}}' 2>&1)
grep -qF "status.audit is written by the break-glass controller only" <<<"$out" && pass "an approval that also marks steps recorded is refused" || fail "approval with audit: $out"
# planted control: the same write with the rule removed from the policy goes through, so the refusals above come from that rule
MSG="status.audit is written by the break-glass controller only"
# own: writes the policy as Helm does, with Helm's own field manager. A write with kubectl's own (kubectl replace, edit) makes kubectl an owner of what it
# changed, and Helm 4 does not remove what another manager owns: switching the records off (step 7) would then fail (README, "The policy changed by hand")
own() { k apply --server-side --field-manager=helm --force-conflicts -f -; }
policy() { h template break-glass "$S/chart" -n "$REL_NS" "${HSET[@]}" -s templates/grant-policy.yaml | yq 'select(.kind == "ValidatingAdmissionPolicy")'; }
plant() { A patch grants p1 --subresource=status --type=merge -p "{\"status\":{\"audit\":{\"times\":{\"denied\":\"$1\"}}}}" 2>&1; }
policy | yq "del(.spec.validations[] | select(.message == \"$MSG\"))" | own >/dev/null 2>&1 && pass "(control) the policy is re-applied without the status.audit rule" || fail "could not plant the control"
for i in $(seq 1 30); do out=$(plant "2000-01-01T00:00:0${i: -1}Z"); grep -q patched <<<"$out" && break; sleep 2; done
grep -q patched <<<"$out" && pass "(control) without the rule an admin CAN write status.audit: the check has teeth" || fail "(control) still refused without the rule: $out"
policy | own >/dev/null 2>&1 && pass "the policy is restored from the chart's render" || fail "restore"
for i in $(seq 1 30); do out=$(plant "2000-01-02T00:00:0${i: -1}Z"); grep -qF "$MSG" <<<"$out" && break; sleep 2; done
grep -qF "$MSG" <<<"$out" && pass "restored: the admin's write to status.audit is refused again" || fail "not refused after the restore: $out"

step "2b. Only a person files or decides a grant: the four writes with the delegated group, each beside the same write without it"
DG=$(jq -r '.delegatedGroup // empty' <(yq -o=json '.' "$HERE/values.yaml")); DG=${DG:-krateo:principal:delegated}
# admin-d is an admin with the step-up group who is not the requester: only the delegated group can make the policy refuse these writes
D() { k --as=admin-d --as-group=admins --as-group=krateo:loa:2 --as-group="$DG" "$@"; }
DN() { k --as=admin-d --as-group=admins --as-group=krateo:loa:2 "$@"; }
person_rule() { # person_rule <label> <the refusal's text> <write with the group...> -- <same write without it...>
  local label=$1 msg=$2; shift 2; local with=() without=()
  while [ "$1" != -- ]; do with+=("$1"); shift; done; shift; without=("$@")
  out=$("${with[@]}" 2>&1); grep -qF "$msg" <<<"$out" && pass "$label: refused with the delegated group (Forbidden: $(grep -o 'Forbidden' <<<"$out" | head -1))" || fail "$label with the group: $out"
  grep -q "step-up-required" <<<"$out" && fail "$label: the refusal carries the step-up marker" || true
  out=$("${without[@]}" 2>&1); grep -qE "created|patched" <<<"$out" && pass "$label: the same write without the group passes (server dry run)" || fail "$label without the group: $out"
}
fy() { grant_yaml "$1" 1m | sed 's/requester: admin-a/requester: admin-d/'; }
person_rule "file" "only a member of the group admins may file a grant" D create --dry-run=server -f <(fy q0) -- DN create --dry-run=server -f <(fy q0)
file_grant q1 1m
person_rule "approve" "approving needs membership of the group admins" D patch grants q1 --subresource=status --type=merge -p '{"status":{"phase":"Approved","approvedBy":"admin-d"}}' \
  -- DN patch grants q1 --dry-run=server --subresource=status --type=merge -p '{"status":{"phase":"Approved","approvedBy":"admin-d"}}'
person_rule "deny" "denying needs the admin group" D patch grants q1 --subresource=status --type=merge -p '{"status":{"phase":"Denied","deniedBy":"admin-d"}}' \
  -- DN patch grants q1 --dry-run=server --subresource=status --type=merge -p '{"status":{"phase":"Denied","deniedBy":"admin-d"}}'
file_grant q2 2m; approve q2; until_true 60 is_phase q2 Active >/dev/null
person_rule "revoke" "revoking needs membership of the group admins" D patch grants q2 --subresource=status --type=merge -p '{"status":{"phase":"Revoked","revokedBy":"admin-d"}}' \
  -- DN patch grants q2 --dry-run=server --subresource=status --type=merge -p '{"status":{"phase":"Revoked","revokedBy":"admin-d"}}'
out=$(D patch grants q2 --subresource=status --type=merge -p '{"status":{"approvedBy":"admin-d"}}' 2>&1)
grep -qF "a status write that moves no phase changes no field" <<<"$out" && pass "a write that changes a field without moving the phase is refused (the existing rule)" || fail "no-phase write by a delegated admin: $out"
out=$(D patch grants q2 --subresource=status --type=merge -p '{"status":{"audit":{"recorded":["requested","approved","revoked"]}}}' 2>&1)
grep -qF "status.audit is written by the break-glass controller only" <<<"$out" && pass "nor can it mark steps recorded" || fail "audit mark by a delegated admin: $out"
[ "$(phase q1)/$(phase q2)" = "Requested/Active" ] && pass "after all of it q1 is still Requested and q2 still Active" || fail "q1 $(phase q1), q2 $(phase q2)"
revoke q2

step "3. A restart in the middle: steps while the controller is down"
file_grant s1 3m; approve s1; file_grant s2 75s; approve s2
# "approved" is recorded as soon as approvedBy is set, before the controller activates: wait for Active, which is when expiresAt is written.
until_true 60 is_phase s1 Active >/dev/null && until_true 60 is_phase s2 Active >/dev/null || fail "s1 is $(phase s1), s2 is $(phase s2): not both Active"
until_true 60 has_recorded s1 approved,requested >/dev/null && until_true 60 has_recorded s2 approved,requested >/dev/null && pass "s1 and s2 active and recorded before the stop"
s2exp=$(epoch "$(field s2 .status.expiresAt)")
k -n "$REL_NS" logs deploy/break-glass-controller --tail=-1 > "$SCRATCH/controller-1.log" 2>&1
k -n "$REL_NS" scale deploy/break-glass-controller --replicas=0 >/dev/null
no_pod() { out=$(k -n "$REL_NS" get pods -l app=break-glass-controller -o name 2>&1) && [ -z "$out" ]; }
t=$(until_true 120 no_pod) && pass "the controller is stopped (no pod, ${t}s after the scale-down)" || fail "a controller pod is still there: $out"
stopped=$(date +%s)
[ "$(phase s2)" = Active ] && [ "$stopped" -lt "$s2exp" ] && pass "at the stop s2 is Active, $((s2exp - stopped))s before its expiresAt" || fail "s2 is $(phase s2) at the stop ($((s2exp - stopped))s to its expiresAt): the restart case does not test an expiry while down"
revoke s1; file_grant s3 1m; approve s3
while [ "$(date +%s)" -lt $((s2exp + 10)) ] || [ "$(date +%s)" -lt $((stopped + 20)) ]; do sleep 2; done
bound s2 && pass "while it is down s2 is past expiresAt and still bound (nothing acts)" || fail "s2 already unbound while the controller is down"
k -n "$REL_NS" scale deploy/break-glass-controller --replicas=1 >/dev/null; started=$(date +%s)
measure "controller down for $((started - stopped))s"
t=$(until_true 120 not_bound s2) && measure "after the restart: s2 torn down ${t}s after the scale-up, $(( $(date +%s) - s2exp ))s after its expiresAt"
until_true 60 not_bound s1 >/dev/null && pass "after the restart: s1's binding is gone"
for g in "s1 approved,requested,revoked" "s2 approved,expired,requested" "s3 approved,requested"; do
  set -- $g; t=$(until_true 90 has_recorded "$1" "$2") && pass "$1: recorded = $2, ${t}s after waiting" || fail "$1: recorded '$(recorded "$1")', want $2"
done
expect_once s1 requested,approved,revoked; expect_once s2 requested,approved,expired; expect_once s3 requested,approved
r=$(rec "$(key "$(uid s1)" revoked)")
[ "$(ra timeSource <<<"$r")/$(jq -r '.t // "none"' <<<"$r")" = "unknown/none" ] && pass "s1: a revoke made while the controller was down (a new pod, no memory) has no time, never the restart's" || fail "s1 revoked: time source $(ra timeSource <<<"$r"), t $(jq -r .t <<<"$r")"
r=$(rec "$(key "$(uid s3)" approved)")
[ "$(ra timeSource <<<"$r")" = stored ] && [ "$(jq -r .t <<<"$r")" = "$(ns "$(field s3 .status.approvedAt)")" ] && pass "s3: approved while down, timed by its activation after the restart (approvedAt)" || fail "s3 approved: $(jq -c . <<<"$r")"
r=$(rec "$(key "$(uid s2)" expired)")
[ "$(ra timeSource <<<"$r")" = stored ] && pass "s2: its end, written after the restart, carries the time the controller wrote it" || fail "s2 expired: $(jq -c .a <<<"$r")"

step "4. The collector hangs (accepts, never answers), then is gone: access still ends in time"
k -n "$TNS" patch service collector --type=merge -p '{"spec":{"selector":{"app":"hang"}}}' >/dev/null
down_at=$(date +%s); sleep 4
file_grant h1 12s; approve h1
t=$(until_true 60 is_phase h1 Active) && measure "collector HUNG: h1 Active ${t}s after the approval"
exp=$(epoch "$(field h1 .status.expiresAt)")
until_true 90 not_bound h1 >/dev/null; gone=$(date +%s)
measure "expiry lateness, collector HUNG: h1 binding gone $((gone - exp))s after expiresAt"
file_grant h2 1m; approve h2; until_true 60 is_phase h2 Active >/dev/null; sleep 2
t0=$(date +%s); revoke h2; until_true 60 not_bound h2 >/dev/null; t1=$(date +%s)
measure "revoke latency, collector HUNG: h2 binding gone $((t1 - t0))s after the revoke"
h2_revoke_sent=$t0
file_grant h3 1m; deny h3
sleep 8
[ "$(recorded h1)" = "" ] && [ "$(recorded h2)" = "" ] && pass "while hung nothing is marked recorded (h1 '$(recorded h1)', h2 '$(recorded h2)')" || fail "marked while hung: h1 '$(recorded h1)' h2 '$(recorded h2)'"
m=$(unsent_max $(( $(date +%s) - down_at + 2 )))
[ -n "$m" ] && [ "$m" -ge 8 ] && pass "the pass summary shows the unsent count rising, up to $m" || fail "unsent count while hung: '$m'"
measure "unsent records while hung, highest count in the summary: $m"
line=$(k -n "$REL_NS" logs deploy/break-glass-controller --since=$(( $(date +%s) - down_at + 2 ))s 2>/dev/null | grep -m1 "did not accept")
echo "$line" | cut -c1-260 | sed 's/^/      /'
grep -q "did not accept [0-9]* record(s): no answer accepted (curl rc=28" <<<"$line" && pass "hung: the ERROR names the collector and the reason (curl's time limit)" || fail "hung: the ERROR line does not name the reason: $line"
k -n "$TNS" patch service collector --type=merge -p '{"spec":{"selector":{"app":"nobody"}}}' >/dev/null; gone_at=$(date +%s)
file_grant h4 1m; deny h4; sleep 20
line=$(k -n "$REL_NS" logs deploy/break-glass-controller --since=$(( $(date +%s) - gone_at + 2 ))s 2>/dev/null | grep -m1 "did not accept")
echo "$line" | cut -c1-260 | sed 's/^/      /'
grep -q "did not accept [0-9]* record(s): no answer accepted (curl rc=" <<<"$line" && pass "gone: a new ERROR line names the new reason" || fail "gone: no ERROR line naming the reason: $line"
m2=$(unsent_max 22)
waits=$(k -n "$REL_NS" logs deploy/break-glass-controller --since=$(( $(date +%s) - down_at + 2 ))s 2>/dev/null | sed -n 's/.*failures in a row, next send in \([0-9]*\)s.*/\1/p' | sort -n | uniq | tr '\n' ' ')
measure "back-off waits logged while the collector was away (cap 10s here): ${waits:-none}"
measure "unsent records with no collector at all, highest count: $m2"
k -n "$TNS" patch service collector --type=merge -p '{"spec":{"selector":{"app":"collector"}}}' >/dev/null; up_at=$(date +%s)
measure "collector away for $((up_at - down_at))s"
for g in "h1 approved,expired,requested" "h2 approved,requested,revoked" "h3 denied,requested" "h4 denied,requested"; do
  set -- $g; t=$(until_true 90 has_recorded "$1" "$2") && pass "$1: recorded = $2, ${t}s after the collector came back" || fail "$1: recorded '$(recorded "$1")', want $2"
done
expect_once h1 requested,approved,expired; expect_once h2 requested,approved,revoked; expect_once h3 requested,denied; expect_once h4 requested,denied
r=$(rec "$(key "$(uid h2)" revoked)"); rt=$(( $(jq -r .t <<<"$r") / 1000000000 )); ro=$(( $(jq -r .o <<<"$r") / 1000000000 ))
[ $((rt - h2_revoke_sent)) -le 15 ] && [ "$ro" -ge "$up_at" ] && pass "h2: the revoke's record carries the time it was seen ($((rt - h2_revoke_sent))s after the revoke), sent after the collector came back ($((ro - rt))s later)" \
  || fail "h2 revoked: time $rt (revoke sent $h2_revoke_sent), observed $ro (collector back $up_at)"
r=$(rec "$(key "$(uid h1)" expired)"); [ "$(ra timeSource <<<"$r")" = stored ] && [ $(( $(jq -r .t <<<"$r") / 1000000000 - exp )) -le 15 ] && pass "h1: the end's record carries the time of the end, not of the arrival" || fail "h1 expired: $(jq -c . <<<"$r")"
sleep 3
measure "unsent after the collector came back: $(k -n "$REL_NS" logs deploy/break-glass-controller --tail=5 2>/dev/null | sed -n 's/.*errors, \([0-9]*\) audit records unsent.*/\1/p' | tail -1)"

step "4b. The program ends a grant itself (its role is deleted): recorded as a revoke by the program, after the access is read back as gone"
file_grant p1 5m; approve p1
until_true 60 is_phase p1 Active >/dev/null && until_true 60 has_recorded p1 approved,requested >/dev/null && pass "p1 active and recorded" || fail "p1: $(phase p1), recorded '$(recorded p1)'"
ROOT delete clusterrole krateo-break-glass-view >/dev/null
t=$(until_true 60 has_recorded p1 approved,expired,requested) && pass "p1: the end recorded ${t}s after the role was deleted" || fail "p1: recorded '$(recorded p1)'"
not_bound p1 && pass "p1: no binding left" || fail "p1 is still bound"
expect_once p1 requested,approved,revoked
r=$(rec "$(key "$(uid p1)" revoked)")
[ "$(ra actedByProgram <<<"$r")/$(ra actedBy <<<"$r")/$(ra incomplete <<<"$r")" = true/ABSENT/ABSENT ] && pass "p1: the program key, no name, no marker" || fail "p1 revoked: $(jq -c .a <<<"$r")"
fetch; [ "$(jq -c --arg k "$(KEY actedByProgram)" '.resourceLogs[]?.scopeLogs[]?.logRecords[]?.attributes[] | select(.key == $k) | .value' "$RESULTS/collector.jsonl" | sort -u)" = '{"boolValue":true}' ] && pass "p1: at the collector the key is a boolean true" || fail "the program key at the collector is not a boolean true"
n=$(k -n "$REL_NS" logs deploy/break-glass-controller --tail=-1 2>/dev/null | grep -c "not confirmed as removed")
[ "$n" = 0 ] && pass "the access was confirmed as removed at the first try" || fail "$n line(s) say the access was not confirmed as removed"

step "5. The whole file"
records > "$RESULTS/records.jsonl"
total=$(jq -s length "$RESULTS/records.jsonl"); dup=$(jq -s '[group_by(.id)[] | select(length > 1)] | length' "$RESULTS/records.jsonl")
measure "records at the collector: $total, ids received more than once: $dup"
[ "$dup" = 0 ] && pass "no record id arrived twice in this run" || fail "$dup record id(s) arrived more than once (allowed by at-least-once, but not expected here)"
jq -s -r 'group_by(.a["'"$(KEY action)"'"]) | map("\(.[0].a["'"$(KEY action)"'"]): \(length)") | join(", ")' "$RESULTS/records.jsonl" | sed 's/^/      by action: /' | tee -a "$RESULTS/measures.txt"
jq -s -r 'group_by(.a["'"$(KEY timeSource)"'"]) | map("\(.[0].a["'"$(KEY timeSource)"'"]): \(length)") | join(", ")' "$RESULTS/records.jsonl" | sed 's/^/      by time source: /' | tee -a "$RESULTS/measures.txt"

step "6. A grant is deleted only after it has ended and its records are accepted: real deletions, the collector up"
ENDED="a grant is deleted only after it has ended"; RECMSG="a grant is deleted only after the audit records of all its steps are accepted"
CTRL() { k --as="system:serviceaccount:$REL_NS:break-glass-controller" --as-group=system:serviceaccounts "$@"; }
del() { ROOT delete grants "$1" --timeout=30s 2>&1; }          # as system:masters: no right is missing, only the policy can refuse
is_gone() { local o; o=$(k get grants "$1" 2>&1); grep -q NotFound <<<"$o"; }
refused() { # refused <label> <grant> <the refusal's text>: the deletion is refused with that text and the grant is still there
  local o; o=$(del "$2"); if grep -qF "$3" <<<"$o" && [ -n "$(uid "$2")" ]; then pass "$1: refused ($3)"; else fail "$1: $o"; fi; }
deleted() { local o; o=$(del "$2"); is_gone "$2" && pass "$1: deleted" || fail "$1: $o"; }
collector() { k -n "$TNS" patch service collector --type=merge -p "{\"spec\":{\"selector\":{\"app\":\"$1\"}}}" >/dev/null; }   # collector | nobody
ended_all() { local g=$1 want=$2 t; t=$(until_true 90 has_recorded "$g" "$want") && pass "$g: recorded = $want after ${t}s" || fail "$g: recorded '$(recorded "$g")', want $want"; }
# step 4b deleted the role of the scope view: it comes back from the chart's render
h template break-glass "$S/chart" -n "$REL_NS" "${HSET[@]}" -s templates/view-clusterrole.yaml | ROOT apply -f - >/dev/null 2>&1 && pass "the role of the scope view is back" || fail "the role of the scope view could not be restored"
measure "the policy's type check: $(k get validatingadmissionpolicy krateo-break-glass-grants -o json | jq -c '.status.typeChecking.expressionWarnings // [] | length') warning(s)"
file_grant x1 30m; refused "x1, right after its creation" x1 "$ENDED"
until_true 60 is_phase x1 Requested >/dev/null; refused "x1, Requested" x1 "$ENDED"
approve x1; until_true 60 is_phase x1 Active >/dev/null; refused "x1, Active" x1 "$ENDED"
revoke x1; ended_all x1 approved,requested,revoked; expect_once x1 requested,approved,revoked
deleted "x1, Revoked with every step recorded" x1

step "6b. Every case of the rule, and a planted fault for each protection (deletions as a server dry run, the controller stopped)"
for g in t-den u-den; do file_grant $g 1m; deny $g; done
for g in t-rev u-rev n-app n-req t-act t-act0; do file_grant $g 30m; approve $g; done
for g in t-exp u-exp; do file_grant $g 12s; approve $g; done
file_grant t-req 1m
for g in t-rev u-rev n-app n-req t-act t-act0; do until_true 90 is_phase $g Active >/dev/null || fail "$g is $(phase $g), want Active"; done
for g in t-rev u-rev n-app n-req; do revoke $g; done
for g in t-den u-den; do ended_all $g denied,requested; done
for g in t-rev u-rev n-app n-req; do ended_all $g approved,requested,revoked; done
for g in t-exp u-exp; do ended_all $g approved,expired,requested; done
ended_all t-req requested; ended_all t-act approved,requested
k -n "$REL_NS" logs deploy/break-glass-controller --tail=-1 > "$SCRATCH/controller-2.log" 2>&1
k -n "$REL_NS" scale deploy/break-glass-controller --replicas=0 >/dev/null
until_true 120 no_pod >/dev/null && pass "the controller is stopped: nothing changes the grants below" || fail "a controller pod is still there"
file_grant t-new 1m; file_grant t-app 30m; approve t-app
# the Grant's definition refuses a changed spec too, before the policy is asked: without that rule the row below sees the policy's own answer
SPECV=/spec/versions/0/schema/openAPIV3Schema/properties/spec/x-kubernetes-validations
specrule=$(k get crd grants.breakglass.krateo.io -o json | jq -c '.spec.versions[0].schema.openAPIV3Schema.properties.spec["x-kubernetes-validations"]')
ROOT patch crd grants.breakglass.krateo.io --type=json -p "[{\"op\":\"remove\",\"path\":\"$SPECV\"}]" >/dev/null || fail "the definition's own spec rule could not be taken out"
bad_spec() { ROOT patch grants t-req --dry-run=server --type=merge -p '{"spec":{"reason":"another reason"}}' 2>&1; }
by_policy() { local o; o=$(bad_spec); grep -qF "denied request: a grant's spec is immutable" <<<"$o"; }
until_true 60 by_policy >/dev/null || fail "a changed spec is not refused by the policy: $(bad_spec)"
# mark <grant> <steps json>: what is recorded, written as the controller (the only identity the policy lets write it)
mark() { CTRL patch grants "$1" --subresource=status --type=merge -p "{\"status\":{\"audit\":{\"recorded\":$2}}}" >/dev/null || fail "could not prepare $1"; }
mark t-app '["requested","approved"]'; mark t-act0 '[]'
mark u-den '["requested"]'; mark u-rev '["requested","approved"]'; mark u-exp '["requested","approved"]'
mark n-app '["requested","revoked"]'; mark n-req '["approved","revoked"]'
# row | grant | write | expected: allow, or the text of the refusal
ROWS="new|t-new|delete|$ENDED
requested|t-req|delete|$ENDED
approved|t-app|delete|$ENDED
active|t-act|delete|$ENDED
denied-recorded|t-den|delete|allow
revoked-recorded|t-rev|delete|allow
expired-recorded|t-exp|delete|allow
ended-by-program|p1|delete|allow
denied-unrecorded|u-den|delete|$RECMSG
revoked-unrecorded|u-rev|delete|$RECMSG
expired-unrecorded|u-exp|delete|$RECMSG
approval-unrecorded|n-app|delete|$RECMSG
request-unrecorded|n-req|delete|$RECMSG
revoke-unrecorded|t-act0|revoke|allow
bad-spec|t-req|spec|denied request: a grant's spec is immutable
bad-transition|t-act|transition|denied request: that status transition is not permitted
bad-reason|t-act|reason|denied request: status.reason and status.scopeReadsSecrets are written by the break-glass controller only
bad-audit|t-act|audit|denied request: status.audit is written by the break-glass controller only"
status_as_c() { C patch grants "$1" --dry-run=server --subresource=status --type=merge -p "{\"status\":$2}" 2>&1 </dev/null; }
# red_rows: the names of the rows that do not come out as expected, in order; what each answered goes to RESULTS/delete-rows.txt
red_rows() { local row g op want o rc red=""
  while IFS='|' read -r row g op want; do
    case "$op" in
      delete) o=$(ROOT delete grants "$g" --dry-run=server 2>&1 </dev/null); rc=$?;;
      revoke) o=$(status_as_c "$g" '{"phase":"Revoked","revokedBy":"admin-c"}'); rc=$?;;
      spec) o=$(bad_spec </dev/null); rc=$?;;
      transition) o=$(status_as_c "$g" '{"phase":"Requested"}'); rc=$?;;
      reason) o=$(status_as_c "$g" '{"reason":"written by an admin"}'); rc=$?;;
      audit) o=$(status_as_c "$g" '{"audit":{"recorded":["requested"]}}'); rc=$?;;
      *) o="unknown write $op"; rc=99;;
    esac
    echo "$1 | $row | rc=$rc | $o" >> "$RESULTS/delete-rows.txt"
    if [ "$want" = allow ]; then [ $rc = 0 ] || red="$red $row"; else [ $rc != 0 ] && grep -qF "$want" <<<"$o" || red="$red $row"; fi
  done <<<"$ROWS"; echo "${red# }"; }
# put_policy <n> [<old> <new>]...: the chart's policy with literal replacements (each must apply exactly once) and a rule of its own, "sentinel-<n>",
# that refuses a grant of that name: once that refusal is seen the API server enforces this version of the policy, not the one before
put_policy() { local n=$1 o; shift
  h template break-glass "$S/chart" -n "$REL_NS" "${HSET[@]}" -s templates/grant-policy.yaml > "$S/policy.yaml" || return 1
  python3 -I -c '
import sys
p, n, a = sys.argv[1], sys.argv[2], sys.argv[3:]; s = open(p).read()
a += ["  validations:\n", "  validations:\n    - {expression: \"variables.op != \\\"CREATE\\\" || object.metadata.name != \\\"sentinel-%s\\\"\", message: \"sentinel-%s\", reason: Invalid}\n" % (n, n)]
for o, n in zip(a[::2], a[1::2]):
    if s.count(o) != 1: sys.exit("the fault does not apply (%d matches): %s" % (s.count(o), o))
    s = s.replace(o, n)
open(p, "w").write(s)' "$S/policy.yaml" "$n" "$@" || return 1
  yq 'select(.kind == "ValidatingAdmissionPolicy")' "$S/policy.yaml" | own >/dev/null || return 1
  for _ in $(seq 1 60); do o=$(grant_yaml "sentinel-$n" 1m | A create --dry-run=server -f - 2>&1); grep -qF "denied request: sentinel-$n" <<<"$o" && return 0; sleep 1; done
  echo "sentinel-$n never answered: $o"; return 1; }
SEQ=0
fault() { # fault <label> <the rows that must turn red, and no other> <old> <new>...
  local label=$1 want=$2 got; shift 2; SEQ=$((SEQ+1))
  put_policy "$SEQ" "$@" || { fail "(fault) $label: could not be planted"; return; }
  got=$(red_rows "$label"); [ "$got" = "$want" ] && pass "(fault) $label: exactly these rows turn red: $got" || fail "(fault) $label: red rows '$got', want '$want'"; }
SEQ=$((SEQ+1)); put_policy "$SEQ" || fail "the unchanged policy could not be put back in force"
got=$(red_rows "unchanged"); [ -z "$got" ] && pass "all $(wc -l <<<"$ROWS" | tr -d ' ') rows come out as expected" || fail "rows not as expected: $got"
# the reason rule and the status.audit rule need no exception for a DELETE: p1 carries both a reason and step times, and its row above is allowed
exc=$(k get validatingadmissionpolicy krateo-break-glass-grants -o json | jq -r '[.spec.validations[] | select(.expression | startswith("variables.isDelete ||")) | .message] | join(" + ")')
[ "$exc" = "a grant's spec is immutable + that status transition is not permitted" ] && pass "exactly two rules let a DELETE through: $exc" || fail "rules that let a DELETE through: $exc"
[ -n "$(field p1 '.status.reason // ""')" ] && [ -n "$(field p1 '.status.audit.times.expired // ""')" ] && [ -z "$got" ] && pass "a grant with a status.reason and status.audit.times may go without an exception in their rules" || fail "p1 does not show it: reason '$(field p1 .status.reason)', red rows '$got'"
E='variables.lastPhase in ["Denied","Expired","Revoked"]'
fault "the policy does not match DELETE" "new requested approved active denied-unrecorded revoked-unrecorded expired-unrecorded approval-unrecorded request-unrecorded" "operations: [CREATE, UPDATE, DELETE]" "operations: [CREATE, UPDATE]"
fault "a grant that has not ended may go" "new requested approved active" "'!variables.isDelete || variables.hasEnded'" "'true'"
fault "Requested counts as ended" "requested" "$E" 'variables.lastPhase in ["Denied","Expired","Revoked","Requested"]'
fault "Approved counts as ended" "approved" "$E" 'variables.lastPhase in ["Denied","Expired","Revoked","Approved"]'
fault "Active counts as ended" "active" "$E" 'variables.lastPhase in ["Denied","Expired","Revoked","Active"]'
fault "an unrecorded request is not asked for" "request-unrecorded" '"requested" in variables.recordedSteps' 'true'
fault "an unrecorded approval is not asked for" "approval-unrecorded" '"approved" in variables.recordedSteps' 'true'
fault "an unrecorded denial is not asked for" "denied-unrecorded" '"denied" in variables.recordedSteps' 'true'
fault "an unrecorded revoke is not asked for" "revoked-unrecorded" '"revoked" in variables.recordedSteps' 'true'
fault "an unrecorded end is not asked for" "expired-unrecorded" '"expired" in variables.recordedSteps' 'true'
fault "a revoke waits for the records too" "revoke-unrecorded" "'!(variables.isDelete && variables.hasEnded) || variables.allRecorded'" "'!((variables.isDelete && variables.hasEnded) || variables.isRevoke) || variables.allRecorded'"
# on a DELETE there is no object: these two older rules refuse every deletion if they do not let a DELETE through. ALL deletion rows turn red then, not
# only the allowed ones: the refused ones are still refused, but by the wrong rule, and a row counts a refusal only with the text of its own rule
ALL_DELETES=$(awk -F'|' '$3 == "delete" {printf "%s%s", s, $1; s = " "}' <<<"$ROWS")
fault "the spec rule judges a DELETE" "$ALL_DELETES" 'variables.isDelete || variables.op == "CREATE" || object.spec' 'variables.op == "CREATE" || object.spec'
fault "the transition rule judges a DELETE" "$ALL_DELETES" 'variables.isDelete || variables.op == "CREATE" || variables.noPhaseChange' 'variables.op == "CREATE" || variables.noPhaseChange'
# the four older rules a DELETE passes (two by their exception, two without one) must still refuse what they are there for: opened one by one, exactly the bad write of that rule gets through
fault "the spec rule is open" "bad-spec" 'variables.isDelete || variables.op == "CREATE" || object.spec' 'true || variables.op == "CREATE" || object.spec'
fault "the transition rule is open" "bad-transition" 'variables.isDelete || variables.op == "CREATE" || variables.noPhaseChange' 'true || variables.op == "CREATE" || variables.noPhaseChange'
fault "the reason rule is open" "bad-reason" 'variables.isController || (variables.n_reason' 'true || variables.isController || (variables.n_reason'
fault "the status.audit rule is open" "bad-audit" 'variables.isController || variables.auditSame' 'true || variables.isController || variables.auditSame'
SEQ=$((SEQ+1)); put_policy "$SEQ" && got=$(red_rows "restored") && [ -z "$got" ] && pass "the policy is restored: every row as expected again" || fail "after the restore: rows '$got'"
policy | own >/dev/null 2>&1 || fail "the policy without the sentinel rule"
ROOT patch crd grants.breakglass.krateo.io --type=json -p "[{\"op\":\"add\",\"path\":\"$SPECV\",\"value\":$specrule}]" >/dev/null && pass "the definition's own spec rule is back" || fail "the definition's own spec rule could not be put back"

step "6c. The other ways an object goes: a collection deletion, the garbage collector"
ROOT label grants t-den u-den coll=mixed >/dev/null; ROOT label grants t-rev t-exp coll=recorded >/dev/null
API=/apis/breakglass.krateo.io/v1alpha1/grants
out=$(ROOT delete --raw "$API?labelSelector=coll%3Dmixed" 2>&1)
grep -qF "$RECMSG" <<<"$out" && [ -n "$(uid u-den)" ] && pass "a collection deletion is judged grant by grant: the unrecorded one is refused and stays" || fail "collection deletion: $out"
measure "the recorded grant of the same collection deletion: $(is_gone t-den && echo deleted || echo 'still there')"
out=$(ROOT delete --raw "$API?labelSelector=coll%3Drecorded" 2>&1)
is_gone t-rev && is_gone t-exp && pass "a collection of recorded grants is deleted" || fail "collection of recorded grants: $(cut -c1-300 <<<"$out")"
ROOT create clusterrole gc-owner --verb=get --resource=configmaps >/dev/null
OWN="[{\"apiVersion\":\"rbac.authorization.k8s.io/v1\",\"kind\":\"ClusterRole\",\"name\":\"gc-owner\",\"uid\":\"$(k get clusterrole gc-owner -o jsonpath='{.metadata.uid}')\"}]"
grant_yaml g-gc 1m | yq ".metadata.ownerReferences = $OWN" | A create -f - >/dev/null || fail "g-gc could not be created"
ROOT create clusterrole gc-control --verb=get --resource=configmaps --dry-run=client -o yaml | yq ".metadata.ownerReferences = $OWN" | ROOT create -f - >/dev/null || fail "gc-control could not be created"
ROOT delete clusterrole gc-owner >/dev/null
control_gone() { local o; o=$(k get clusterrole gc-control 2>&1); grep -q NotFound <<<"$o"; }
t=$(until_true 120 control_gone) && pass "(control) the garbage collector removed the other object of the same owner after ${t}s" || fail "(control) the garbage collector did not act"
sleep 15; [ -n "$(uid g-gc)" ] && pass "the garbage collector cannot delete a grant that has not ended either" || fail "the garbage collector deleted g-gc"
measure "lines of the garbage collector about g-gc: $(k -n kube-system logs "kube-controller-manager-$NAME-control-plane" --tail=-1 2>/dev/null | grep -c 'g-gc')"
k -n "$REL_NS" scale deploy/break-glass-controller --replicas=1 >/dev/null
k -n "$REL_NS" rollout status deploy/break-glass-controller --timeout=240s >/dev/null || fail "the controller did not come back"
deny g-gc; t=$(until_true 300 is_gone g-gc) && measure "the garbage collector removed g-gc by itself ${t}s after its denial (recorded first)" || measure "g-gc not yet removed by the garbage collector 300s after its denial (recorded '$(recorded g-gc)')"

step "6d. The collector away and the controller's pod replaced: the grant stays until its records have arrived"
collector nobody
file_grant k1 30m; approve k1; until_true 60 is_phase k1 Active >/dev/null || fail "k1 is $(phase k1)"
# bindings_of <grant>: how many bindings of either kind carry its label; empty when they could not be read (never taken for none)
bindings_of() { local a b; a=$(k get clusterrolebindings -l "breakglass.krateo.io/grant=$1" -o json) && b=$(k get rolebindings -A -l "breakglass.krateo.io/grant=$1" -o json) && jq -s '[.[].items[]] | length' <<<"$a$b"; }
no_binding() { [ "$(bindings_of "$1" 2>/dev/null)" = 0 ]; }
[ "$(bindings_of k1)" = 1 ] && pass "the collector away: k1 is Active with one binding" || fail "k1 has '$(bindings_of k1)' bindings before the revoke"
t0=$(date +%s); revoke k1; until_true 60 no_binding k1 >/dev/null && is_phase k1 Revoked && pass "the collector away: k1 is Revoked and its binding is really gone, $(( $(date +%s) - t0 ))s after the revoke" || fail "k1 is $(phase k1) with '$(bindings_of k1)' bindings"
sleep 8; [ -z "$(recorded k1)" ] && refused "k1, Revoked, nothing recorded" k1 "$RECMSG" || fail "k1 has recorded '$(recorded k1)' with the collector away"
ctl_pod() { k -n "$REL_NS" get pods -l app=break-glass-controller --field-selector=status.phase=Running -o json | jq -r '[.items[] | select(.metadata.deletionTimestamp == null) | .metadata.uid] | first // ""'; }
old=$(ctl_pod); k -n "$REL_NS" logs deploy/break-glass-controller --tail=-1 > "$SCRATCH/controller-3.log" 2>&1
k -n "$REL_NS" delete pods -l app=break-glass-controller --wait=true >/dev/null
new_pod() { local u; u=$(ctl_pod); [ -n "$u" ] && [ "$u" != "$old" ]; }
[ -n "$old" ] && until_true 120 new_pod >/dev/null && pass "the controller's pod is replaced: its own copy of the waiting records is gone" || fail "the controller's pod was not replaced (before: '$old')"
refused "k1 after the pod was replaced" k1 "$RECMSG"
collector collector; ended_all k1 approved,requested,revoked; expect_once k1 requested,approved,revoked
deleted "k1 once every step is recorded" k1

step "6e. An early end by the program: the grant stays while its access is not confirmed as gone"
hold_binding() { ROOT patch clusterrolebinding "pam-w1-$wu" --type=merge -p "{\"metadata\":{\"finalizers\":$1}}" >/dev/null; }   # with a finalizer a binding cannot go
since_log() { k -n "$REL_NS" logs deploy/break-glass-controller --since=$(( $(date +%s) - $1 + 1 ))s 2>/dev/null; }
said() { local o; o=$(since_log "$1"); grep -qF "$2" <<<"$o"; }   # said <since, epoch> <text>
file_grant w1 30m; approve w1; until_true 60 is_phase w1 Active >/dev/null || fail "w1 is $(phase w1)"
ended_all w1 approved,requested; wu=$(uid w1)
# (a) the binding cannot go when the program ends the grant: the controller does not write the end at all
hold_binding '["audit-test.krateo.io/hold"]' || fail "w1's binding could not be held"
collector nobody; at=$(date +%s)
ROOT delete clusterrole krateo-break-glass-view >/dev/null
until_true 120 said "$at" "grant w1: teardown failed" >/dev/null && is_phase w1 Active && pass "the program wants to end w1 (its role is gone) and cannot remove its binding: w1 stays Active" || fail "w1 is $(phase w1)"
refused "w1, its binding still there" w1 "$ENDED"
hold_binding null; until_true 120 is_phase w1 Expired >/dev/null && no_binding w1 && pass "once the binding could go w1 is Expired by the program" || fail "w1 is $(phase w1) with '$(bindings_of w1)' bindings"
[ -n "$(field w1 '.status.reason // ""')" ] && [ "$(recorded w1)" = approved,requested ] && pass "w1's end is not recorded (the collector is away)" || fail "w1: reason '$(field w1 .status.reason)', recorded '$(recorded w1)'"
# (b) a binding of w1 is there again after the end: the controller reads the access back before it sends the record, and holds the record. The
# collector comes back only after the controller has said so: in a pass that read the access back earlier the record would rightly go out
at=$(date +%s)
ROOT create -f - >/dev/null <<Y || fail "the left-over binding could not be made"
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: pam-w1-$wu, labels: {breakglass.krateo.io/grant: w1, breakglass.krateo.io/grant-uid: $wu}, finalizers: [audit-test.krateo.io/hold]}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: krateo-break-glass-view}
subjects: [{apiGroup: rbac.authorization.k8s.io, kind: Group, name: audit-test-nobody}]
Y
HELD="grant w1: its access is not confirmed as removed, the record of its end waits"
until_true 180 said "$at" "$HELD" >/dev/null && pass "the controller reads the binding back and says that the record waits" || fail "no line says that w1's record waits"
collector collector; at=$(date +%s)
file_grant w2 1m; t=$(until_true 180 has_recorded w2 requested) && pass "(control) the collector takes records again: w2 recorded after ${t}s" || fail "w2 is not recorded"
until_true 180 said "$at" "$HELD" >/dev/null && [ "$(recorded w1)" = approved,requested ] && pass "with the collector back the record of w1's end still waits" || fail "w1 has recorded '$(recorded w1)'"
[ "$(count_id "$(key "$wu" revoked)")" = 0 ] && pass "no record of w1's end has reached the collector" || fail "a record of w1's end is at the collector"
refused "w1, Expired, its end held back" w1 "$RECMSG"
hold_binding null
t=$(until_true 180 has_recorded w1 approved,expired,requested) && no_binding w1 && pass "w1: the end is recorded ${t}s after the left-over binding could go" || fail "w1: recorded '$(recorded w1)', '$(bindings_of w1)' bindings"
expect_once w1 requested,approved,revoked; deleted "w1 once its end is recorded" w1
k -n "$REL_NS" logs deploy/break-glass-controller --tail=-1 > "$SCRATCH/controller-3b.log" 2>&1

step "7. The records switched off and on again"
# policy_is <values...>: the stored policy is exactly the chart's render with these values: the operations, every rule, every variable in its order
policy_is() { local n='{ops: .spec.matchConstraints.resourceRules[0].operations, fail: .spec.failurePolicy, variables: .spec.variables, validations: .spec.validations}'
  h template break-glass "$S/chart" -n "$REL_NS" "${HSET[@]}" "$@" -s templates/grant-policy.yaml | yq -o=json 'select(.kind == "ValidatingAdmissionPolicy")' | jq -S "$n" > "$S/want.json"
  k get validatingadmissionpolicy krateo-break-glass-grants -o json | jq -S "$n" > "$S/live.json"
  [ -s "$S/want.json" ] && cmp -s "$S/want.json" "$S/live.json" || { diff "$S/want.json" "$S/live.json" | head -10 | cut -c1-200; return 1; }; }
own_by=$(k get validatingadmissionpolicy krateo-break-glass-grants -o json --show-managed-fields | jq -r '[.metadata.managedFields[].manager] | unique | join(", ")')
[ -n "$own_by" ] && ! grep -q kubectl <<<"$own_by" && pass "before the switch no kubectl owns a part of the policy ($own_by)" || fail "owners of the policy: $own_by"
bg() { h upgrade --install break-glass "$S/chart" -n "$REL_NS" --wait --timeout 5m "${HSET[@]}" "$@" > "$S/bg.log" 2>&1 || { tail -5 "$S/bg.log"; return 1; }; }
bg --set controller.audit.endpoint= && pass "upgraded with no endpoint" || fail "upgrade with no endpoint"
[ "$(k get validatingadmissionpolicy krateo-break-glass-grants -o json | jq -c '.spec.matchConstraints.resourceRules[0].operations')" = '["CREATE","UPDATE"]' ] && pass "off: the policy does not match DELETE" || fail "off: the policy still matches DELETE"
policy_is --set controller.audit.endpoint= && pass "off: the stored policy is exactly the chart's" || fail "off: the stored policy is not the chart's"
may_delete() { ROOT delete grants "$1" --dry-run=server; }
until_true 60 may_delete t-req >/dev/null
file_grant a7 30m; approve a7; until_true 60 is_phase a7 Active >/dev/null && deleted "off: a7, Active, as before" a7 || fail "a7 is $(phase a7)"
file_grant o1 1m; deleted "off: o1, right after its creation, as before" o1
file_grant o2 1m; deny o2; [ -z "$(recorded o2)" ] && pass "off: o2 ended and nothing is recorded" || fail "o2 has recorded '$(recorded o2)'"
collector nobody
judged() { local o; o=$(ROOT delete grants "$1" --dry-run=server 2>&1); grep -qF "$RECMSG" <<<"$o"; }
matches_delete() { local o; o=$(k get validatingadmissionpolicy krateo-break-glass-grants -o jsonpath='{.spec.matchConstraints.resourceRules[0].operations}' 2>/dev/null); grep -q DELETE <<<"$o"; }
ms() { python3 -I -c 'import time; print(int(time.time() * 1000))'; }
# within <seconds> <cmd...>: polls without a pause, so the figure is as fine as one kubectl call
within() { local end=$(( $(date +%s) + $1 )); shift; while [ "$(date +%s)" -lt "$end" ]; do "$@" >/dev/null 2>&1 && return 0; done; return 1; }
t0=$(ms); bg & bgpid=$!
within 300 matches_delete && t1=$(ms) && within 60 judged o2 && t2=$(ms) && pass "the rule is enforced after switching on" || { fail "the rule was not enforced after switching on"; t1=0 t2=0; }
measure "switching on: the changed policy stored $((t1 - t0))ms after the upgrade began, enforced $((t2 - t1))ms after that"
wait "$bgpid" && pass "upgraded with the endpoint again, the collector away" || fail "upgrade with the endpoint"
policy_is && pass "on again: the stored policy is exactly the chart's" || fail "on again: the stored policy is not the chart's"
until_true 60 judged o2 >/dev/null; refused "o2, ended before the records were on" o2 "$RECMSG"
collector collector; ended_all o2 denied,requested; deleted "o2, recorded by the controller by itself" o2

step "8. The Grant definition is removed and comes back"
no_crd() { local o; o=$(k get crd grants.breakglass.krateo.io 2>&1); grep -q NotFound <<<"$o"; }
collector nobody
file_grant y1 1m; deny y1; sleep 4; refused "y1, Denied, nothing recorded" y1 "$RECMSG"
left=$(k get grants -o name | wc -l | tr -d ' '); t0=$(date +%s)
ROOT delete crd grants.breakglass.krateo.io --wait=false >/dev/null
until_true 120 no_crd >/dev/null && pass "the definition and its $left grants are gone $(( $(date +%s) - t0 ))s after its deletion" || fail "the definition is still there after 120s"
matches_delete && pass "the policy that refused y1's deletion was there all the time" || fail "the policy is not there: this proves nothing"
measure "deleting the definition with $left grants, some waiting for records: $(( $(date +%s) - t0 ))s"
bg && pass "the chart puts the definition back" || fail "upgrade after the definition was deleted"
can_file() { grant_yaml probe2 1m | A create --dry-run=server -f -; }
until_true 60 can_file >/dev/null || fail "no grant can be filed after the definition came back"

step "9. An uninstall ends although grants wait for their records"
file_grant z1 30m; approve z1; until_true 60 is_phase z1 Active >/dev/null; file_grant z2 1m; deny z2; sleep 4
refused "z1, Active" z1 "$ENDED"; refused "z2, Denied, nothing recorded" z2 "$RECMSG"
bound z1 && pass "z1 is bound before the uninstall" || fail "z1 is not bound"
k -n "$REL_NS" logs deploy/break-glass-controller --tail=-1 > "$SCRATCH/controller-4.log" 2>&1
left=$(k get grants -o name | wc -l | tr -d ' ')
t0=$(date +%s); h uninstall break-glass -n "$REL_NS" --wait --timeout 5m > "$S/un.log" 2>&1 && pass "helm uninstall ended with success" || { tail -5 "$S/un.log"; fail "helm uninstall"; }
measure "helm uninstall with $left grants, Active and unrecorded ones among them: $(( $(date +%s) - t0 ))s"
t=$(until_true 120 no_crd) && pass "the Grant definition and its grants are gone (${t}s after the uninstall returned)" || fail "the definition is still there: $(k get crd grants.breakglass.krateo.io -o json | jq -c '[.status.conditions[] | select(.type == "Terminating")]')"
t=$(until_true 120 not_bound z1) && pass "z1's binding is gone (${t}s)" || fail "z1 is still bound after the uninstall"
out=$(k get grants 2>&1); grep -qE "doesn't have a resource type|the server could not find the requested resource" <<<"$out" && pass "no grant can be listed any more" || fail "grants after the uninstall: $out"
for p in krateo-break-glass-grants krateo-break-glass-bindings; do for r in validatingadmissionpolicy validatingadmissionpolicybinding; do
  out=$(k get $r $p 2>&1); grep -q NotFound <<<"$out" && pass "$r $p is gone" || fail "$r $p: $out"
done; done
