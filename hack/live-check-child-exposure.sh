#!/usr/bin/env bash
# Live check that a child's tenant edge is the only public entry (read-only: lists Services, probes URLs).
#
#   CHILD_EXPOSURE_KUBECONFIG=<file> hack/live-check-child-exposure.sh <tenant-namespace> \
#       [--expect edge-only|legacy] [--domain <edge domain>] [--owner <name>] [--raw-ips <file>]
#
# The kubeconfig is always explicit (never the shared default). Only Services are read; no Secret is read or printed.
# edge-only (default): the only LoadBalancer Service in the namespace is the <owner>-edge Gateway's; the synced authn,
#   frontend, snowplow and sse-proxy Services are ClusterIP; the edge hosts answer 200; every raw address in --raw-ips
#   (one "ip[:port]" per line, recorded BEFORE the roll; port defaults to 8082) times out or is refused.
# legacy: the planted control. It passes on a child that still exposes its own LoadBalancers and fails on an edge-only one,
#   so a green edge-only run cannot be a check that passes on anything.
set -uo pipefail
ns="${1:-}"; [ -n "$ns" ] || { echo "usage: $0 <tenant-namespace> [--expect edge-only|legacy] [--domain d] [--owner o] [--raw-ips file]" >&2; exit 2; }
shift
expect=edge-only; domain=""; owner=""; rawfile=""
while [ $# -gt 0 ]; do
  case "$1" in
    --expect) expect="$2"; shift 2;;
    --domain) domain="$2"; shift 2;;
    --owner) owner="$2"; shift 2;;
    --raw-ips) rawfile="$2"; shift 2;;
    *) echo "unknown argument $1" >&2; exit 2;;
  esac
done
case "$expect" in edge-only|legacy) ;; *) echo "--expect must be edge-only or legacy" >&2; exit 2;; esac
: "${CHILD_EXPOSURE_KUBECONFIG:?set CHILD_EXPOSURE_KUBECONFIG to the kubeconfig file to use}"
owner="${owner:-${ns#tenant-}}"
domain="${domain:-${EDGE_DOMAIN:-}}"
if [ "$expect" = edge-only ] && [ -z "$domain" ]; then echo "edge-only needs --domain (or EDGE_DOMAIN)" >&2; exit 2; fi

svc="$(kubectl --kubeconfig "$CHILD_EXPOSURE_KUBECONFIG" get services -n "$ns" -o json)" || { echo "cannot list Services in $ns" >&2; exit 2; }
fail=0
row() { printf '%-5s %s\n' "$1" "$2"; [ "$1" = FAIL ] && fail=1; return 0; }
ok() { if [ "$1" = true ]; then row PASS "$2"; else row FAIL "$2"; fi; }

echo "namespace $ns, owner $owner, expect $expect"

# Services of type LoadBalancer, split into the edge's and the rest. The edge's is named <owner>-edge or carries the
# Gateway API gateway-name label of that Gateway.
lb_other="$(jq -r --arg edge "$owner-edge" '.items[] | select(.spec.type=="LoadBalancer")
  | select(.metadata.name != $edge and (.metadata.labels["gateway.networking.k8s.io/gateway-name"] // "") != $edge)
  | .metadata.name' <<<"$svc")"
lb_edge="$(jq -r --arg edge "$owner-edge" '.items[] | select(.spec.type=="LoadBalancer")
  | select(.metadata.name == $edge or (.metadata.labels["gateway.networking.k8s.io/gateway-name"] // "") == $edge)
  | .metadata.name' <<<"$svc")"

types() { # prefix -> the type of the synced Service named <prefix>-x-...
  jq -r --arg p "$1-x-" '[.items[] | select(.metadata.name | startswith($p)) | .spec.type] | if length==0 then "absent" else join(",") end' <<<"$svc"
}
comps="authn frontend snowplow krateo-sse-proxy"

if [ "$expect" = edge-only ]; then
  ok "$([ -n "$lb_edge" ] && echo true || echo false)" "the edge Service ($owner-edge) is a LoadBalancer"
  ok "$([ -z "$lb_other" ] && echo true || echo false)" "no other LoadBalancer Service${lb_other:+ (found: $(echo $lb_other | tr ' ' ','))}"
  for c in $comps; do
    t="$(types "$c")"; ok "$([ "$t" = ClusterIP ] && echo true || echo false)" "synced $c Service is ClusterIP (is: $t)"
  done
  hostpath() { case "$1" in "$owner") echo "/";; *) echo "/health";; esac; }
  for h in "$owner" "authn.$owner" "snowplow.$owner" "sse.$owner"; do
    url="https://$h.$domain$(hostpath "$h")"
    [ "$h" = "sse.$owner" ] && url="https://$h.$domain/health"
    code="$(curl -sS -o /dev/null -m 10 -w '%{http_code}' "$url" 2>/dev/null || echo 000)"
    ok "$([ "$code" = 200 ] && echo true || echo false)" "edge $url answers 200 (got $code)"
  done
  if [ -n "$rawfile" ]; then
    n=0
    while IFS= read -r line; do
      line="${line%%#*}"; line="${line// /}"; [ -n "$line" ] || continue
      case "$line" in *:*) hp="$line";; *) hp="$line:8082";; esac
      n=$((n+1))
      curl -sS -o /dev/null --connect-timeout 5 -m 8 "http://$hp/health" >/dev/null 2>&1; rc=$?
      # 7 refused, 28 timed out, 6/52/56 no answer; 0 means something answered.
      ok "$([ "$rc" -ne 0 ] && echo true || echo false)" "raw address #$n no longer answers (curl exit $rc)"
    done < "$rawfile"
    ok "$([ "$n" -gt 0 ] && echo true || echo false)" "raw address file listed at least one address ($n)"
  else
    row SKIP "raw address probe (no --raw-ips file)"
  fi
else
  for c in $comps; do
    t="$(types "$c")"; ok "$([ "$t" = LoadBalancer ] && echo true || echo false)" "synced $c Service is LoadBalancer (is: $t)"
  done
fi
[ "$fail" -eq 0 ] && echo "RESULT PASS ($expect)" || echo "RESULT FAIL ($expect)"
exit "$fail"
