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
#      once the collector is back, with the times of the steps, not of the arrival.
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
  k -n "$REL_NS" logs deploy/break-glass-controller --tail=-1 > "$RESULTS/controller.log" 2>&1 || true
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
policy() { h template break-glass "$S/chart" -n "$REL_NS" "${HSET[@]}" -s templates/grant-policy.yaml | yq 'select(.kind == "ValidatingAdmissionPolicy")'; }
plant() { A patch grants p1 --subresource=status --type=merge -p "{\"status\":{\"audit\":{\"times\":{\"denied\":\"$1\"}}}}" 2>&1; }
policy | yq "del(.spec.validations[] | select(.message == \"$MSG\"))" | k replace -f - >/dev/null 2>&1 && pass "(control) the policy is re-applied without the status.audit rule" || fail "could not plant the control"
for i in $(seq 1 30); do out=$(plant "2000-01-01T00:00:0${i: -1}Z"); grep -q patched <<<"$out" && break; sleep 2; done
grep -q patched <<<"$out" && pass "(control) without the rule an admin CAN write status.audit: the check has teeth" || fail "(control) still refused without the rule: $out"
policy | k replace -f - >/dev/null 2>&1 && pass "the policy is restored from the chart's render" || fail "restore"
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
