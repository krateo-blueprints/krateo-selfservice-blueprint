#!/usr/bin/env bash
# Live check of the network rules for the assistants' tool servers and their database (docs/child-assistants-network.md).
#
#   hack/check-assistants-network.sh
#
# Needs: a cluster in the current kube context whose network plugin ENFORCES NetworkPolicy (Cilium on kind; the default kind
# network plugin does not enforce, and every refusal below would then fail, which is the point), kubectl, helm, python3 with
# PyYAML, and the images below. Nothing outside the namespaces tenant-acme and tenant-globex is touched, and both are deleted at the end.
# Made-up data only: the pods are stand-ins that answer HTTP on the ports of the real servers, they carry the labels the real pods carry
# on the host (the labels of the chart sources the child installer pins, plus the two labels the syncer writes).
#
# What it proves, once with full isolation (podCIDRs set) and once with legacy isolation (podCIDRs empty):
#   control   with the assistants OFF a foreign pod of the same customer reaches the three targets (so a refusal later is the rule,
#             not a broken network), and another customer's pod does not.
#   upgrade   the ON policies are applied one document at a time in the order helm applies them, while probes run. A pod that
#             may reach a controller never loses it, the gateway never loses the tool server, a foreign pod never gets back what it lost.
#   rules     the gateway's and the controller's stand-ins connect to what they may; a foreign pod of the same customer, a pod of
#             another customer, and two tenant pods that copy the gateway's or the controller's labels without the syncer's
#             namespace label are refused; the tool server's metrics port is closed; the controller admits the gateway and the
#             assistants' pods only, the assistants' pods the controller and the gateway only, the dashboard nobody (a pod of the
#             portal's web server asking it for /agentiko/ gets no answer); pods that only look like these (part-of label alone,
#             the kagent chart's other components) keep exactly what the every-pod policy gives them; the targets keep their
#             egress (full isolation). The portal's web server is a stand-in here: what is proven is the connection, not nginx.
set -uo pipefail
cd "$(dirname "$0")/.."

IMAGE="${CHECK_IMAGE:-mirror.gcr.io/library/busybox:1.36.1}"
POD_CIDR="${CHECK_POD_CIDR:-10.244.0.0/16}"
SVC_CIDR="${CHECK_SVC_CIDR:-10.96.0.0/16}"
NODE_CIDR="${CHECK_NODE_CIDR:-172.18.0.0/16}"
A=tenant-acme
G=tenant-globex
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "PASS $*"; }
bad() { fail=$((fail+1)); echo "FAIL $*"; }

work=$(mktemp -d)
trap 'kubectl delete ns "$A" "$G" --ignore-not-found --wait=false >/dev/null 2>&1; rm -rf "$work"' EXIT

# --- render: the chart as the release image gate renders it, with the policies' inputs set -----------------------------
cp -R chart "$work/chart"
sed -i.bak 's/^version: .*/version: 0.0.1/; s/^appVersion: .*/appVersion: 0.0.1/' "$work/chart/Chart.yaml"
render() { # render <release> <agents true|false> <full|legacy>  -> NetworkPolicy documents of the release, one file per document, in helm's order
  local rel=$1 agents=$2 mode=$3 out=$4 extra=()
  [ "$mode" = full ] && extra=(--set "tenantIsolation.podCIDRs={$POD_CIDR}" --set "tenantIsolation.serviceCIDRs={$SVC_CIDR}"
    --set "tenantIsolation.nodeCIDRs={$NODE_CIDR}" --set "tenantIsolation.nodeResolverCIDRs={10.0.0.2/32}"
    --set tenantIsolation.apiServerEgress=port --set "tenantIsolation.apiServerPorts={6443}")
  helm template "$rel" "$work/chart" -n "tenant-$rel" -f "$work/chart/render-values.yaml" --set renderPreview=true \
    --set instanceName="$rel" --set childAdmin.username=a --set childAdmin.password=not-a-credential \
    --set childKrateo.agents.enabled="$agents" --set childKrateo.agents.kagentSettle.enabled="$agents" \
    "${extra[@]}" > "$work/$rel-$agents-$mode.all.yaml" || { echo "render failed: $rel $agents $mode"; exit 2; }
  python3 -I - "$work/$rel-$agents-$mode.all.yaml" "$out" <<'PY'
import sys, yaml, os
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind") == "NetworkPolicy"]
os.makedirs(sys.argv[2], exist_ok=True)
for i, d in enumerate(docs):
    yaml.safe_dump(d, open(f"{sys.argv[2]}/{i:02d}-{d['metadata']['name']}.yaml", "w"))
print("\n".join(d["metadata"]["name"] for d in docs))
PY
}

# --- stand-ins ----------------------------------------------------------------------------------------------------------
pod() { # pod <name> <ports> <label> ...   (labels as key=value); every pod also answers on its ports
  local name=$1 ports=$2; shift 2
  local labels="" l
  for l in "$@"; do labels="$labels
    ${l%%=*}: \"${l#*=}\""; done
  cat <<EOF
---
apiVersion: v1
kind: Pod
metadata:
  name: $name
  namespace: $NS
  labels:$labels
spec:
  terminationGracePeriodSeconds: 0
  containers:
    - name: c
      image: $IMAGE
      command: ["sh", "-c", "mkdir -p /www/agentiko; echo ok > /www/index.html; echo ok > /www/agentiko/index.html; for p in $ports; do httpd -f -p \$p -h /www & done; wait"]
EOF
}
svc() { # svc <name> <port> <label-key=value>
  cat <<EOF
---
apiVersion: v1
kind: Service
metadata: {name: $1, namespace: $NS}
spec:
  selector: {${3%%=*}: "${3#*=}"}
  ports: [{port: $2, targetPort: $2}]
EOF
}
SYNC="vcluster.loft.sh/managed-by=acme vcluster.loft.sh/namespace=krateo-system"
# role=<name> is the stand-ins' own handle for the Services, so a spoofing pod that copies a real pod's labels is not behind them
N=app.kubernetes.io/name; C=app.kubernetes.io/component
manifest() {
  NS=$A
  pod tools "8084 8085" role=tools $N=kagent-tools $SYNC
  pod ch 8000 role=ch $N=clickhouse-mcp-server $SYNC
  pod db 5432 role=db $N=kagentapp $C=database $SYNC
  pod controller 8083 role=controller $N=kagentapp $C=controller $SYNC
  # the other tool servers the core assistants bring: pod name, label value of app.kubernetes.io/name, Service name
  local x
  for x in "repo-mcp:repo-mcp-server:repo-mcp-server" "cfgrefs:config-refs-mcp-server:config-refs" "portal:agentiko-portal:agentiko-portal" \
           "chartgate:core-provider-chart-gate-mcp-server:core-provider-chart-gate-mcp-server" "graph:structure-graph-mcp-server:structure-graph-mcp-server" \
           "websearch:web-search-mcp-server:web-search-mcp-server"; do
    IFS=: read -r pn lab sv <<<"$x"
    pod "$pn" 8080 role="$pn" $N="$lab" $SYNC
    svc "$sv" 8080 role="$pn"
  done
  pod ui 8080 role=ui $N=kagentapp $C=ui $SYNC
  # the assistants' own pods (the kagent controller creates them), and pods that carry one of their labels or one of kagent's
  pod agent 8080 role=agent app.kubernetes.io/part-of=kagent app.kubernetes.io/managed-by=kagent $SYNC
  pod partof 8081 role=partof $N=other app.kubernetes.io/part-of=kagent $SYNC
  pod kother 8081 role=kother $N=kagentapp $C=other $SYNC
  pod kpart 8081 role=kpart $N=kagentapp $C=other app.kubernetes.io/part-of=kagent $SYNC
  pod web 8081 role=web $N=portal-web $SYNC
  pod gateway 8080 role=gateway gateway.networking.k8s.io/gateway-name=krateo-agent-gateway $SYNC
  pod foreign 8081 app=workload vcluster.loft.sh/managed-by=acme vcluster.loft.sh/namespace=default
  pod spoofgw 8082 gateway.networking.k8s.io/gateway-name=krateo-agent-gateway vcluster.loft.sh/managed-by=acme vcluster.loft.sh/namespace=default
  pod spoofctl 8082 $N=kagentapp $C=controller vcluster.loft.sh/managed-by=acme vcluster.loft.sh/namespace=default
  svc kagent-tools 8084 role=tools; svc kagent-tools-metrics 8085 role=tools
  svc clickhouse-mcp-server 8000 role=ch; svc kagent-postgresql 5432 role=db
  svc kagent-controller 8083 role=controller; svc kagent-ui 8080 role=ui; svc foreign 8081 app=workload
  svc kagent-agent 8080 role=agent; svc partof 8081 role=partof; svc kother 8081 role=kother; svc kpart 8081 role=kpart; svc web 8081 role=web
  NS=$G
  pod other 8081 app=workload vcluster.loft.sh/managed-by=globex vcluster.loft.sh/namespace=default
  svc other 8081 app=workload
}

# --- probes ---------------------------------------------------------------------------------------------------------------
# try <from-ns> <from-pod> <host.ns> <port>: 0 when the connection is answered within 2 s
# 1 when it is not answered, 2 when the name did not resolve (a failed lookup must never pass for a refusal)
try() {
  local out
  local hdr=()
  [ -n "${XHDR:-}" ] && hdr=(--header "X-Agent-Name: x" --header "X-User-Id: someone")
  out=$(kubectl -n "$1" exec "$2" -- wget -T 2 "${hdr[@]}" -O /dev/null "http://$3:$4${URLPATH:-/}" 2>&1) && return 0
  case "$out" in *"bad address"*) return 2 ;; esac
  return 1
}
# want <label> <from-ns> <from-pod> <host.ns> <port> <ok|refused>
# Policies reach the datapath a moment after the object exists, so the first answer is waited for (up to 40 s); then it must
# hold three times in a row. A refusal is a connection that is not answered, and the control phase shows the same
# pair answering when no rule is there.
want() {
  local label=$1 fns=$2 fpod=$3 host=$4 port=$5 expect=$6 i got=""
  rc_word() { try "$fns" "$fpod" "$host" "$port"; case $? in 0) echo ok ;; 2) echo "name did not resolve" ;; *) echo refused ;; esac; }
  for i in $(seq 1 20); do
    got=$(rc_word)
    [ "$got" = "$expect" ] && break
    sleep 2
  done
  if [ "$got" = "$expect" ]; then
    for i in 1 2 3; do
      got=$(rc_word)
      [ "$got" = "$expect" ] || break
    done
  fi
  if [ "$got" = "$expect" ]; then ok "$label: $expect"; else bad "$label: expected $expect, got $got"; fi
}

reset_ns() {
  kubectl delete ns "$A" "$G" --ignore-not-found --wait=true >/dev/null 2>&1
  kubectl create ns "$A" >/dev/null && kubectl create ns "$G" >/dev/null
  manifest | kubectl apply -f - >/dev/null || { echo "stand-ins failed to apply"; exit 2; }
  kubectl -n "$A" wait --for=condition=Ready pod --all --timeout=180s >/dev/null || { echo "acme pods not ready"; exit 2; }
  kubectl -n "$G" wait --for=condition=Ready pod --all --timeout=180s >/dev/null || { echo "globex pods not ready"; exit 2; }
  sleep 5
}

apply_dir() { local f; for f in "$1"/*.yaml; do kubectl apply -f "$f" >/dev/null || bad "apply $(basename "$f")"; done; }

control() { # the assistants off: nothing but the every-pod policy
  local t=$1
  want "$t control: foreign pod -> kagent-tools:8084 (no rule, same customer)" $A foreign kagent-tools.$A 8084 ok
  want "$t control: foreign pod -> clickhouse-mcp-server:8000 (no rule)" $A foreign clickhouse-mcp-server.$A 8000 ok
  want "$t control: foreign pod -> kagent-postgresql:5432 (no rule)" $A foreign kagent-postgresql.$A 5432 ok
  want "$t control: foreign pod -> config-refs:8080 (no rule)" $A foreign config-refs.$A 8080 ok
  want "$t control: foreign pod -> controller:8083" $A foreign kagent-controller.$A 8083 ok
  want "$t control: foreign pod -> assistant:8080 (no rule)" $A foreign kagent-agent.$A 8080 ok
  want "$t control: foreign pod -> dashboard:8080 (no rule)" $A foreign kagent-ui.$A 8080 ok
  want "$t control: dashboard -> controller:8083 (no rule)" $A ui kagent-controller.$A 8083 ok
  URLPATH=/agentiko/ want "$t control: portal web server -> dashboard /agentiko/ (no rule)" $A web kagent-ui.$A 8080 ok
  want "$t control: another customer -> kagent-tools:8084 (the tenant isolation holds)" $G other kagent-tools.$A 8084 refused
}

rules() {
  local t=$1
  want "$t gateway -> kagent-tools:8084" $A gateway kagent-tools.$A 8084 ok
  want "$t gateway -> clickhouse-mcp-server:8000" $A gateway clickhouse-mcp-server.$A 8000 ok
  want "$t controller -> kagent-tools:8084" $A controller kagent-tools.$A 8084 ok
  want "$t controller -> clickhouse-mcp-server:8000" $A controller clickhouse-mcp-server.$A 8000 ok
  want "$t controller -> kagent-postgresql:5432" $A controller kagent-postgresql.$A 5432 ok
  want "$t gateway -> kagent-postgresql:5432 (the database is the controller's alone)" $A gateway kagent-postgresql.$A 5432 refused
  want "$t foreign pod, same customer -> kagent-tools:8084" $A foreign kagent-tools.$A 8084 refused
  want "$t foreign pod, same customer -> clickhouse-mcp-server:8000" $A foreign clickhouse-mcp-server.$A 8000 refused
  want "$t foreign pod, same customer -> kagent-postgresql:5432" $A foreign kagent-postgresql.$A 5432 refused
  want "$t pod of another customer -> kagent-tools:8084" $G other kagent-tools.$A 8084 refused
  want "$t pod of another customer -> clickhouse-mcp-server:8000" $G other clickhouse-mcp-server.$A 8000 refused
  want "$t pod of another customer -> kagent-postgresql:5432" $G other kagent-postgresql.$A 5432 refused
  want "$t tenant pod with the gateway's label, wrong namespace label -> kagent-tools:8084" $A spoofgw kagent-tools.$A 8084 refused
  want "$t tenant pod with the controller's labels, wrong namespace label -> kagent-postgresql:5432" $A spoofctl kagent-postgresql.$A 5432 refused
  want "$t gateway -> kagent-tools-metrics:8085 (closed)" $A gateway kagent-tools-metrics.$A 8085 refused
  want "$t controller -> kagent-tools-metrics:8085 (closed)" $A controller kagent-tools-metrics.$A 8085 refused
  local x sv
  for sv in repo-mcp-server config-refs agentiko-portal core-provider-chart-gate-mcp-server structure-graph-mcp-server web-search-mcp-server; do
    want "$t gateway -> $sv:8080" $A gateway $sv.$A 8080 ok
    want "$t controller -> $sv:8080" $A controller $sv.$A 8080 ok
    want "$t foreign pod, same customer -> $sv:8080" $A foreign $sv.$A 8080 refused
    want "$t pod of another customer -> $sv:8080" $G other $sv.$A 8080 refused
  done
  # the controller: the gateway and the assistants' pods only
  want "$t gateway -> controller:8083" $A gateway kagent-controller.$A 8083 ok
  want "$t assistant -> controller:8083" $A agent kagent-controller.$A 8083 ok
  want "$t foreign pod, same customer -> controller:8083" $A foreign kagent-controller.$A 8083 refused
  XHDR=1 want "$t foreign pod, same customer -> controller:8083 with the headers X-Agent-Name and X-User-Id (no connection)" $A foreign kagent-controller.$A 8083 refused
  XHDR=1 want "$t gateway -> controller:8083 with the headers X-Agent-Name and X-User-Id (connects)" $A gateway kagent-controller.$A 8083 ok
  want "$t dashboard -> controller:8083" $A ui kagent-controller.$A 8083 refused
  want "$t kagent-tools -> controller:8083" $A tools kagent-controller.$A 8083 refused
  want "$t portal web server -> controller:8083" $A web kagent-controller.$A 8083 refused
  want "$t pod of another customer -> controller:8083" $G other kagent-controller.$A 8083 refused
  want "$t tenant pod with the gateway's label, wrong namespace label -> controller:8083" $A spoofgw kagent-controller.$A 8083 refused
  # the assistants' own pods: the controller and the gateway only
  want "$t controller -> assistant:8080" $A controller kagent-agent.$A 8080 ok
  want "$t gateway -> assistant:8080" $A gateway kagent-agent.$A 8080 ok
  want "$t foreign pod, same customer -> assistant:8080" $A foreign kagent-agent.$A 8080 refused
  want "$t dashboard -> assistant:8080" $A ui kagent-agent.$A 8080 refused
  want "$t pod of another customer -> assistant:8080" $G other kagent-agent.$A 8080 refused
  want "$t tenant pod with the controller's labels, wrong namespace label -> assistant:8080" $A spoofctl kagent-agent.$A 8080 refused
  # the dashboard: nobody
  want "$t foreign pod, same customer -> dashboard:8080" $A foreign kagent-ui.$A 8080 refused
  want "$t gateway -> dashboard:8080" $A gateway kagent-ui.$A 8080 refused
  want "$t controller -> dashboard:8080" $A controller kagent-ui.$A 8080 refused
  want "$t assistant -> dashboard:8080" $A agent kagent-ui.$A 8080 refused
  want "$t pod of another customer -> dashboard:8080" $G other kagent-ui.$A 8080 refused
  URLPATH=/agentiko/ want "$t portal web server -> dashboard:8080 /agentiko/ (no answer from the dashboard)" $A web kagent-ui.$A 8080 refused
  want "$t portal web server -> another pod of the customer:8081 (the web server itself reaches what it may)" $A web foreign.$A 8081 ok
  # what the carve-out must leave alone: pods that carry one of the labels but are none of the targets keep today's rules
  want "$t gateway -> foreign pod:8081 (as before)" $A gateway foreign.$A 8081 ok
  local sv2
  for sv2 in partof kother kpart; do
    want "$t foreign pod -> $sv2:8081 (as before)" $A foreign $sv2.$A 8081 ok
    want "$t controller -> $sv2:8081 (as before)" $A controller $sv2.$A 8081 ok
    want "$t pod of another customer -> $sv2:8081 (still refused)" $G other $sv2.$A 8081 refused
  done
}

egress() { # full isolation only: a target keeps the egress half of the every-pod policy
  local t=$1
  want "$t kagent-tools -> a pod of the customer:8081 (egress inside the customer)" $A tools foreign.$A 8081 ok
  want "$t kagent-tools -> another customer's pod:8081 (egress to others refused)" $A tools other.$G 8081 refused
  want "$t kagent-postgresql -> another customer's pod:8081 (egress to others refused)" $A db other.$G 8081 refused
  want "$t assistant -> controller:8083 (egress inside the customer)" $A agent kagent-controller.$A 8083 ok
  want "$t assistant -> another customer's pod:8081 (egress to others refused)" $A agent other.$G 8081 refused
}

# probes that run through the upgrade: <name> <pod> <host.ns> <port>; one line per try, "<epoch> 1|0"
probe_start() { kubectl -n $A exec "$2" -- sh -c "(while true; do if wget -q -T 1 -O /dev/null http://$3:$4/ >/dev/null 2>&1; then echo \"\$(date +%s) 1\"; else echo \"\$(date +%s) 0\"; fi; sleep 0.3; done) >/tmp/p-$1.log 2>&1 & echo \$! >/tmp/p-$1.pid" >/dev/null 2>&1; }
probe_stop() { kubectl -n $A exec "$2" -- sh -c "kill \$(cat /tmp/p-$1.pid) 2>/dev/null; true" >/dev/null 2>&1; }
probe_log() { kubectl -n $A exec "$2" -- cat /tmp/p-$1.log 2>/dev/null; }

upgrade() { # <mode> : the assistants go ON, document by document, in helm's order
  local t=$1 mode=$2 dirOff dirOn names
  dirOff=$work/off-$mode; dirOn=$work/on-$mode
  render acme false "$mode" "$dirOff" >/dev/null
  names=$(render acme true "$mode" "$dirOn")
  # the order claim of docs/child-assistants-network.md: the policy that is changed comes after every policy that is added
  local last; last=$(echo "$names" | grep -n '^acme-tenant-isolation$' | cut -d: -f1); local first_new
  first_new=$(echo "$names" | grep -n -e 'acme-tenant-isolation-egress' -e 'acme-tenant-isolation-part-of' -e 'acme-tenant-isolation-kagentapp' -e '-ingress$' | grep -v 'acme-edge-ingress' | cut -d: -f1 | sort -n | tail -1)
  if [ -n "$last" ] && [ -n "$first_new" ] && [ "$last" -gt "$first_new" ]; then ok "$t order: acme-tenant-isolation is document $last, after the last added policy ($first_new)"
  else bad "$t order: acme-tenant-isolation at $last, last added policy at $first_new"; fi
  apply_dir "$dirOff"
  sleep 5
  probe_start fc foreign kagent-controller.$A 8083
  probe_start gt gateway kagent-tools.$A 8084
  probe_start cd controller kagent-postgresql.$A 5432
  probe_start ft foreign kagent-tools.$A 8084
  probe_start tc tools foreign.$A 8081
  probe_start ui foreign kagent-ui.$A 8080
  probe_start gc gateway kagent-controller.$A 8083
  probe_start ac agent kagent-controller.$A 8083
  probe_start ca controller kagent-agent.$A 8080
  probe_start ga gateway kagent-agent.$A 8080
  probe_start dc ui kagent-controller.$A 8083
  sleep 3
  local f
  for f in "$dirOn"/*.yaml; do kubectl apply -f "$f" >/dev/null || bad "apply $(basename "$f")"; echo "  applied $(basename "$f") at $(date +%s)"; sleep 4; done
  sleep 10
  local never
  for never in "gt gateway gateway -> kagent-tools" "cd controller controller -> database" "gc gateway gateway -> controller" \
               "ac agent assistant -> controller" "ca controller controller -> assistant" "ga gateway gateway -> assistant"; do
    set -- $never; local n=$1 p=$2; shift 2
    local log; log=$(probe_log "$n" "$p")
    local tries zeros; tries=$(echo "$log" | grep -c .); zeros=$(echo "$log" | grep -c ' 0$')
    if [ "$tries" -ge 20 ] && [ "$zeros" -eq 0 ]; then ok "$t upgrade: $* never failed ($tries tries)"; else bad "$t upgrade: $* failed $zeros of $tries tries"; fi
  done
  if [ "$mode" = full ]; then
    local log tries zeros; log=$(probe_log tc tools); tries=$(echo "$log" | grep -c .); zeros=$(echo "$log" | grep -c ' 0$')
    if [ "$tries" -ge 20 ] && [ "$zeros" -eq 0 ]; then ok "$t upgrade: kagent-tools -> pod of the customer egress never failed ($tries tries)"; else bad "$t upgrade: kagent-tools egress failed $zeros of $tries tries"; fi
  fi
  # a way that the rules close: open first, refused after, never open again once refused
  local seq entry
  for entry in "ft foreign foreign -> kagent-tools" "fc foreign foreign -> controller" "ui foreign foreign -> dashboard" "dc ui dashboard -> controller"; do
    set -- $entry; local n=$1 p=$2; shift 2
    seq=$(probe_log "$n" "$p" | awk '{print $2}' | tr -d '\n')
    if echo "$seq" | grep -q '^1*0*$' && echo "$seq" | grep -q '0$' && echo "$seq" | grep -q '^1'; then
      ok "$t upgrade: $* went from open to refused once and stayed refused ($(echo "$seq" | tr -d 0 | wc -c | tr -d ' ') open, $(echo "$seq" | tr -d 1 | wc -c | tr -d ' ') refused tries)"
    else bad "$t upgrade: $* sequence is not open-then-refused: $seq"; fi
  done
  for p in "fc foreign" "gt gateway" "cd controller" "ft foreign" "tc tools" "ui foreign" "gc gateway" "ac agent" "ca controller" "ga gateway" "dc ui"; do set -- $p; probe_stop "$1" "$2"; done
}

for mode in full legacy; do
  echo "=== $mode isolation"
  reset_ns
  # control: only the every-pod policy of the assistants-off render
  render acme false "$mode" "$work/c-$mode" >/dev/null; render globex false "$mode" "$work/cg-$mode" >/dev/null
  apply_dir "$work/c-$mode"; apply_dir "$work/cg-$mode"
  control "$mode"
  # upgrade to the assistants on, with probes running (the globex policies stay as they are)
  upgrade "$mode" "$mode"
  rules "$mode"
  [ "$mode" = full ] && egress "$mode"
done

echo "$pass check(s) passed, $fail failed"
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
