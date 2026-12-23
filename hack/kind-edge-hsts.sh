#!/usr/bin/env bash
# Strict-Transport-Security on the tenant edge (docs/configuration.md, key edge-hsts-max-age), on a throw-away kind cluster created and deleted
# inside this script. Run by .github/workflows/edge-hsts-kind.yaml.
#
# What is real: the chart's own render of templates/ingress.yaml (helm template --dry-run=server, so the lookups read the live platform ConfigMap),
# the agentgateway controller and proxy (v1.8.1, the version the platform runs), Gateway API, Kubernetes. What is a stand-in: the backends (one stub
# pod per alias Service, one of which sends a Strict-Transport-Security header of its own), cert-manager (the certificate Secret is a throw-away
# self-signed one made here), and Helm's apply (the rendered objects are applied, and an object a render stopped producing is deleted).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
stub_image="${STUB_IMAGE:-mirror.gcr.io/library/python:3.15.3-alpine3.25@sha256:13776e2caf0d34b5e76aedb7cec8682d4912b694e2cfda15ec7391124c1d211b}"
gwapi="${GATEWAY_API_VERSION:-v1.7.0}"; agw="${AGENTGATEWAY_VERSION:-v1.8.1}"
cluster="hsts-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"; ns=tenant-vc; cl=vc; bns=krateo-system
sport=18443; hport=18080
cleanup() { for p in "${pf1:-}" "${pf2:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null || true; done; kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
die() { echo "FAIL: $1"; K get pods -A 2>&1 | tail -30; exit 1; }
pass() { echo "PASS: $1"; }

cp -R "$root/chart" "$work/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
base="$cl.ci.example.test"
render() { # render <chartdir> <out> <template> : helm template does not read the cluster's served kinds into .Capabilities (an install does), so the kind is passed with --api-versions exactly when the cluster serves it; fresh Helm and discovery caches each time, so the cluster's served kinds are read now, not from a cache of an earlier call
  c="$work/cache-$RANDOM$RANDOM"; HELM_CACHE_HOME="$c" KUBECACHEDIR="$c" H template "$cl" "$1" --dry-run=server $(K get crd agentgatewaypolicies.agentgateway.dev >/dev/null 2>&1 && echo --api-versions agentgateway.dev/v1alpha1/AgentgatewayPolicy) -n "$ns" -f "$1/ci/render-values.yaml" --set instanceName="$cl" --set childAdmin.password=ci-fixed-not-a-secret --set childKrateo.agents.clientKey=ci-fixed-placeholder -s "$3" > "$2" 2> "$work/render.err"
}
setkey() { # setkey <value|-> : the platform key edge-hsts-max-age (- removes it)
  if [ "$1" = "-" ]; then K -n "$bns" patch configmap selfservice-platform --type=json -p '[{"op":"remove","path":"/data/edge-hsts-max-age"}]' >/dev/null 2>&1 || true
  else K -n "$bns" patch configmap selfservice-platform --type=merge -p "{\"data\":{\"edge-hsts-max-age\":\"$1\"}}" >/dev/null; fi
}
# probe <scheme> <host> : prints the number of Strict-Transport-Security headers, then their values joined by "|", then the status, then X-Echo-Proof
probe() { python3 -I - "$1" "$2" "$sport" "$hport" <<'PY'
import http.client, ssl, sys
scheme, host, sport, hport = sys.argv[1:5]
try:
    if scheme == "https":
        ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
        raw = http.client.HTTPSConnection("127.0.0.1", int(sport), timeout=8, context=ctx)
        # SNI must be the name: connect to the forwarded port but present the host
        raw.sock = ctx.wrap_socket(__import__("socket").create_connection(("127.0.0.1", int(sport)), 8), server_hostname=host)
        c = raw
    else:
        c = http.client.HTTPConnection("127.0.0.1", int(hport), timeout=8)
    c.request("GET", "/", headers={"Host": host}); r = c.getresponse(); r.read()
    v = [h[1] for h in r.getheaders() if h[0].lower() == "strict-transport-security"]
    print(len(v), "|".join(v), r.status, r.getheader("X-Echo-Proof") or "-")
except Exception as e:
    print("ERR", type(e).__name__, str(e)[:80])
PY
}
want() { # want <scheme> <host> <count> <value> : polls up to 90 s for that many headers, with exactly that value, on a 200
  local i out; for i in $(seq 1 90); do out="$(probe "$1" "$2")"
    [ "$(echo "$out" | cut -d' ' -f1)" = "$3" ] && [ "$(echo "$out" | cut -d' ' -f2)" = "$4" ] && [ "$(echo "$out" | cut -d' ' -f3)" = 200 ] && return 0; sleep 1; done
  echo "  last probe $1 $2: $out"; return 1; }

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
echo "STEP 1: Gateway API $gwapi, agentgateway $agw"
K apply --server-side -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/$gwapi/experimental-install.yaml" >/dev/null
H upgrade --install agentgateway-crds oci://cr.agentgateway.dev/charts/agentgateway-crds --version "$agw" -n agentgateway-system --create-namespace --wait >/dev/null
H upgrade --install agentgateway oci://cr.agentgateway.dev/charts/agentgateway --version "$agw" -n agentgateway-system --wait --timeout 6m >/dev/null
K -n agentgateway-system get deploy -o jsonpath='{..image}' | grep -q "$agw" || die "the controller is not $agw"
echo "controller image: $(K -n agentgateway-system get deploy -o jsonpath='{..image}')"
pass "STEP 1: installed"

echo "STEP 2: the chart's platform objects, the edge render, stub backends, a certificate Secret"
for f in "$root"/chart/ci/crds/*.yaml; do [ "$(basename "$f")" = rendered-kinds.yaml ] || K apply -f "$f" >/dev/null; done
# The stand-in kinds of chart/ci/crds/rendered-kinds.yaml that the cluster does not already serve for real (Gateway API and agentgateway are real
# here), so the rendered edge (a Certificate among them) can be applied.
python3 -I - "$root/chart/ci/crds/rendered-kinds.yaml" "$work/standins.yaml" "$(K get crd -o name | sed 's|.*/||' | tr '\n' ' ')" <<'PY'
import sys, yaml
have = set(sys.argv[3].split())
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d["metadata"]["name"] not in have]
yaml.safe_dump_all(docs, open(sys.argv[2], "w"))
print(len(docs), "stand-in CRDs for kinds the cluster does not serve")
PY
K apply -f "$work/standins.yaml" >/dev/null
K wait --for=condition=Established crd --all --timeout=120s >/dev/null
K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null
K create namespace "$ns" >/dev/null
setkey -
render "$work/chart" "$work/edge.yaml" templates/ingress.yaml || die "render failed: $(tr '\n' ' ' < "$work/render.err" | cut -c1-400)"
grep -q "kind: AgentgatewayPolicy" "$work/edge.yaml" || die "the default render has no policy"
# Stub backends: one Deployment per rendered alias Service, labelled with the Service's own selector. The keycloak stub sends a
# Strict-Transport-Security header of its own, as an upstream that sets one would; every stub echoes the request header X-Proof back as X-Echo-Proof.
python3 -I - "$work/edge.yaml" "$work/stubs.yaml" "$ns" "$stub_image" <<'PY'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
out = []
for d in docs:
    if d["kind"] != "Service": continue
    name = d["metadata"]["name"]
    out.append({"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "stub-" + name, "namespace": sys.argv[3]},
      "spec": {"replicas": 1, "selector": {"matchLabels": {"stub": name}},
        "template": {"metadata": {"labels": dict(d["spec"]["selector"], stub=name)},
          "spec": {"containers": [{"name": "c", "image": sys.argv[4],
            "command": ["python", "-I", "-u", "/s/s.py"], "env": [{"name": "OWN_HSTS", "value": "1" if name.endswith("-keycloak") else ""}],
            "ports": [{"name": "http", "containerPort": 8080}], "readinessProbe": {"tcpSocket": {"port": 8080}},
            "volumeMounts": [{"name": "s", "mountPath": "/s"}]}], "volumes": [{"name": "s", "configMap": {"name": "stub"}}]}}}})
yaml.safe_dump_all(out, open(sys.argv[2], "w"))
print(len(out), "stub backends")
PY
K -n "$ns" apply -f - >/dev/null <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: stub}
data:
  s.py: |
    import os
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def do_GET(self):
            b = b"ok"
            self.send_response(200); self.send_header("Content-Type", "text/plain"); self.send_header("Content-Length", str(len(b)))
            if os.environ.get("OWN_HSTS"): self.send_header("Strict-Transport-Security", "max-age=31536000; includeSubDomains")
            if self.headers.get("X-Proof"): self.send_header("X-Echo-Proof", self.headers["X-Proof"])
            self.end_headers(); self.wfile.write(b)
        def log_message(self, *a): pass
    ThreadingHTTPServer(("", 8080), H).serve_forever()
YAML
K apply -f "$work/stubs.yaml" >/dev/null
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$base" -addext "subjectAltName=DNS:$base,DNS:*.$base" -keyout "$work/tls.key" -out "$work/tls.crt" >/dev/null 2>&1
K -n "$ns" create secret tls "$cl-ingress-tls" --cert="$work/tls.crt" --key="$work/tls.key" >/dev/null
rm -f "$work/tls.key"
K apply -f "$work/edge.yaml" >/dev/null
# An existing policy on the same Gateway's route, of the kind the platform already uses: it sets a request header the stub echoes back.
K -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayPolicy
metadata: {name: $cl-existing-request-header}
spec:
  targetRefs: [{group: gateway.networking.k8s.io, kind: HTTPRoute, name: $cl-snowplow}]
  traffic:
    transformation:
      request:
        set: [{name: X-Proof, value: "'present'"}]
YAML
for d in $(K -n "$ns" get deploy -o name); do K -n "$ns" rollout status "$d" --timeout=300s >/dev/null || die "$d not ready"; done
for i in $(seq 1 60); do K -n "$ns" get deploy "$cl-edge" >/dev/null 2>&1 && break; sleep 3; done
K -n "$ns" rollout status "deploy/$cl-edge" --timeout=300s >/dev/null || die "the gateway proxy did not start"
echo "proxy image: $(K -n "$ns" get deploy "$cl-edge" -o jsonpath='{..image}')"
# a plain-HTTP listener, added here only so that "no header over http" can be seen; the policy targets the whole Gateway
K -n "$ns" patch gateway "$cl-edge" --type=json -p '[{"op":"add","path":"/spec/listeners/-","value":{"name":"http-probe","protocol":"HTTP","port":8080,"allowedRoutes":{"namespaces":{"from":"Same"}}}}]' >/dev/null
K -n "$ns" get svc "$cl-edge" >/dev/null 2>&1 || sleep 5
K -n "$ns" port-forward "svc/$cl-edge" "$sport:443" >/dev/null 2>&1 & pf1=$!
K -n "$ns" port-forward "svc/$cl-edge" "$hport:8080" >/dev/null 2>&1 & pf2=$!
sleep 5
pass "STEP 2: edge and backends up"

hosts_https="$base keycloak.$base authn.$base snowplow.$base sse.$base"
echo "STEP 3: default (key absent): one day, once, on every name, https only"
for h in $hosts_https; do
  want https "$h" 1 "max-age=86400" || die "https $h: want exactly one max-age=86400"
done
pass "STEP 3a: https $hosts_https: exactly one Strict-Transport-Security: max-age=86400 (keycloak's own header, max-age=31536000; includeSubDomains, is replaced, not added to)"
for h in $base keycloak.$base authn.$base; do
  want http "$h" 0 "" || die "http $h: a header arrived over plain HTTP"
done
pass "STEP 3b: plain http on the same Gateway: no header on the portal, keycloak and authn names"
[ "$(probe https "snowplow.$base" | cut -d' ' -f4)" = present ] || die "the existing request-header policy no longer applies"
pass "STEP 3c: the existing request transformation (route policy) still works next to the edge policy"
K -n "$ns" get agentgatewaypolicy -o name | grep -qx "agentgatewaypolicy.agentgateway.dev/$cl-prerouting" || die "no $cl-prerouting"
[ "$(K -n "$ns" get agentgatewaypolicy -o jsonpath='{range .items[?(@.spec.traffic.phase=="PreRouting")]}{.metadata.name}{"\n"}{end}' | wc -l | tr -d ' ')" = 1 ] || die "not exactly one PreRouting policy"
pass "STEP 3d: exactly one PreRouting policy on the Gateway"

echo "STEP 4: the key changes the lifetime"
setkey 3600; render "$work/chart" "$work/edge2.yaml" templates/ingress.yaml || die "render with 3600 failed"
K apply -f "$work/edge2.yaml" >/dev/null
for h in $base keycloak.$base authn.$base; do want https "$h" 1 "max-age=3600" || die "https $h: want max-age=3600"; done
pass "STEP 4: 3600 reaches the proxy on portal, keycloak and authn, once each"

echo "STEP 5: 0 turns it off"
setkey 0; render "$work/chart" "$work/edge0.yaml" templates/ingress.yaml || die "render with 0 failed"
grep -q "AgentgatewayPolicy" "$work/edge0.yaml" && die "a policy renders at 0"
K apply -f "$work/edge0.yaml" >/dev/null
K -n "$ns" delete agentgatewaypolicy "$cl-prerouting" >/dev/null   # what Helm does with an object a render stopped producing
for h in $base authn.$base; do want https "$h" 0 "" || die "https $h: a header at 0"; done
[ "$(probe https "snowplow.$base" | cut -d' ' -f4)" = present ] || die "the existing request-header policy broke at 0"
kc_out="$(probe https "keycloak.$base")"
[ "$(echo "$kc_out" | cut -d' ' -f1)" = 1 ] && echo "$kc_out" | grep -q "max-age=31536000; includeSubDomains" || die "at 0 the backend's own header on the keycloak name did not arrive once as sent ($kc_out)"
pass "STEP 5: at 0 no object, and no header of the edge on portal and authn; the existing policy still works; the keycloak backend's own header (max-age=31536000; includeSubDomains) arrives once, as sent"

echo "STEP 6: refused values stop the render"
for v in abc -1 1.5 31536001; do setkey "$v"; if render "$work/chart" "$work/bad.yaml" templates/ingress.yaml 2> /dev/null; then die "value $v rendered"; fi
  grep -q "edge-hsts-max-age" "$work/render.err" || die "value $v: error does not name the key"; done
setkey 31536000; render "$work/chart" "$work/max.yaml" templates/ingress.yaml || die "the cap itself did not render"
pass "STEP 6: abc, -1, 1.5 and 31536001 are refused naming the key; 31536000 renders"

echo "STEP 8: a cluster that does not serve AgentgatewayPolicy"
K delete crd agentgatewaypolicies.agentgateway.dev >/dev/null
for i in $(seq 1 30); do K api-resources --api-group=agentgateway.dev 2>/dev/null | grep -q agentgatewaypolicies || break; sleep 1; done
for v in - "" 0; do
  setkey "$v"; if [ "$v" = "" ]; then K -n "$bns" patch configmap selfservice-platform --type=merge -p '{"data":{"edge-hsts-max-age":""}}' >/dev/null; fi
  render "$work/chart" "$work/unserved.yaml" templates/ingress.yaml || die "unserved render with key '${v:-empty}' failed: $(tr '\n' ' ' < "$work/render.err" | cut -c1-300)"
  grep -q "AgentgatewayPolicy" "$work/unserved.yaml" && die "an object renders without the kind (key '${v:-empty}')"
  grep -q "kind: HTTPRoute" "$work/unserved.yaml" || die "the routes are missing without the kind (key '${v:-empty}')"
done
setkey 3600
if render "$work/chart" "$work/unserved.yaml" templates/ingress.yaml; then die "an explicit lifetime rendered without the kind"; fi
grep -q "can't set the header from here; set it at the gateway itself, or set edge-hsts-max-age to 0" "$work/render.err" || die "the refusal is not the expected sentence: $(tr '\n' ' ' < "$work/render.err" | cut -c1-300)"
pass "STEP 8: without the kind, key absent, empty or 0 renders the edge without the object; an explicit lifetime stops the render with the one sentence"

echo "STEP 7: the customer's control plane is untouched: templates/vcluster.yaml renders byte for byte the same whatever the key"
for v in - 0 3600 86400 31536000; do setkey "$v"; render "$work/chart" "$work/vc-$v.yaml" templates/vcluster.yaml || die "vcluster render ($v)"; done
render "$work/chart" "$work/vc-again.yaml" templates/vcluster.yaml || die "vcluster render (again)"
same() { # same <a> <b> : byte for byte, or, when two renders of the same input already differ, equal after masking long random-looking tokens
  if cmp -s "$1" "$2"; then return 0; fi
  if ! cmp -s "$work/vc--.yaml" "$work/vc-again.yaml"; then
    sed -E 's/[A-Za-z0-9+\/=_-]{24,}/<token>/g' "$1" > "$1.m"; sed -E 's/[A-Za-z0-9+\/=_-]{24,}/<token>/g' "$2" > "$2.m"; cmp -s "$1.m" "$2.m" && return 0
  fi
  diff "$1" "$2" | head -20; return 1; }
if cmp -s "$work/vc--.yaml" "$work/vc-again.yaml"; then echo "the Vcluster render is deterministic: two renders of the same input are identical"; else echo "NOTE: two renders of the same input differ (generated values); compared with long tokens masked. Differing lines, key names only: $(diff "$work/vc--.yaml" "$work/vc-again.yaml" | grep -E "^[<>]" | sed -E "s/^[<>] *//; s/:.*//" | sort | uniq -c | tr -s " " | tr "\n" ";")"; fi
for v in 0 3600 86400 31536000; do same "$work/vc--.yaml" "$work/vc-$v.yaml" || die "the Vcluster render differs with key $v"; done
if [ -n "${BASE_REF:-}" ]; then
  git -C "$root" fetch -q --depth 1 "${BASE_URL:-https://github.com/krateo-blueprints/krateo-selfservice-blueprint.git}" "$BASE_REF" || die "cannot fetch BASE_REF $BASE_REF"
  mkdir "$work/basetree"; git -C "$root" archive FETCH_HEAD chart | tar -x -C "$work/basetree"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/basetree/chart/Chart.yaml"
  setkey -; render "$work/basetree/chart" "$work/vc-base.yaml" templates/vcluster.yaml || die "base render"
  same "$work/vc-base.yaml" "$work/vc--.yaml" || die "the Vcluster render differs from the base ($BASE_REF)"
  pass "STEP 7: identical to the render of $BASE_REF ($(wc -c < "$work/vc-base.yaml") bytes)"
else
  pass "STEP 7: identical across the five key values ($(wc -c < "$work/vc--.yaml") bytes); no BASE_REF given, the base comparison was not run"
fi
echo "ALL EXPECTATIONS HELD"
