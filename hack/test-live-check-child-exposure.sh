#!/usr/bin/env bash
# Self-test of live-check-child-exposure.sh with a stub kubectl and curl: no cluster, no network.
# Edge-only passes on an edge-only namespace and fails on a legacy one; legacy does the reverse.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mk() { # name type [labels-json]
  printf '{"metadata":{"name":"%s","labels":%s},"spec":{"type":"%s"}}' "$1" "${3:-{\}}" "$2"
}
join() { local IFS=,; echo "$*"; }
edge_only="$(join "$(mk acme-edge LoadBalancer)" "$(mk authn-x-krateo-system-x-acme ClusterIP)" "$(mk frontend-x-krateo-system-x-acme ClusterIP)" \
  "$(mk snowplow-x-krateo-system-x-acme ClusterIP)" "$(mk krateo-sse-proxy-x-krateo-system-x-acme ClusterIP)" "$(mk acme-authn ClusterIP)")"
legacy="$(join "$(mk acme-edge LoadBalancer)" "$(mk authn-x-krateo-system-x-acme LoadBalancer)" "$(mk frontend-x-krateo-system-x-acme LoadBalancer)" \
  "$(mk snowplow-x-krateo-system-x-acme LoadBalancer)" "$(mk krateo-sse-proxy-x-krateo-system-x-acme LoadBalancer)")"
printf '{"items":[%s]}' "$edge_only" > "$tmp/edge-only.json"
printf '{"items":[%s]}' "$legacy" > "$tmp/legacy.json"
mkdir "$tmp/bin"
cat > "$tmp/bin/kubectl" <<'S'
#!/usr/bin/env bash
cat "$STUB_SVC_JSON"
S
cat > "$tmp/bin/curl" <<'S'
#!/usr/bin/env bash
# https edge URLs answer 200; a raw http probe answers when STUB_RAW_UP=1, else times out (exit 28).
case "$*" in
  *"-w"*) printf 200; exit 0;;
  *) [ "${STUB_RAW_UP:-0}" = 1 ] && exit 0 || exit 28;;
esac
S
chmod +x "$tmp/bin/"*
printf '203.0.113.10\n203.0.113.11:8081\n' > "$tmp/raw.txt"
export PATH="$tmp/bin:$PATH" CHILD_EXPOSURE_KUBECONFIG="$tmp/kc"
bad=0
run() { # label expected-exit json mode raw-up
  STUB_SVC_JSON="$tmp/$3.json" STUB_RAW_UP="$5" "$here/live-check-child-exposure.sh" tenant-acme --expect "$4" --domain example.test --raw-ips "$tmp/raw.txt" >"$tmp/out" 2>&1
  rc=$?
  if [ "$rc" = "$2" ]; then echo "ok   $1 (exit $rc)"; else echo "FAIL $1: wanted exit $2, got $rc"; cat "$tmp/out"; bad=1; fi
}
run "edge-only passes on an edge-only namespace" 0 edge-only edge-only 0
run "edge-only fails on a legacy namespace (planted control)" 1 legacy edge-only 0
run "edge-only fails when a raw address still answers" 1 edge-only edge-only 1
run "legacy passes on a legacy namespace" 0 legacy legacy 0
run "legacy fails on an edge-only namespace (planted control)" 1 edge-only legacy 0
exit "$bad"
