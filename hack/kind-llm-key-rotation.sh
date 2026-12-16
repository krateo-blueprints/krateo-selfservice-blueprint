#!/usr/bin/env bash
# Rotation proof for the tenant LLM client key (docs/llm-key-rotation.md), on a throw-away kind cluster created and deleted inside this script.
# Run by .github/workflows/llm-key-rotation-kind.yaml. Keys are placeholders made on this disposable cluster; none is printed.
#
# What is real: the selfservice chart's own render (helm template --dry-run=server against the cluster, so every lookup reads real state), the
# agentgateway controller and proxy v1.8.1 (the version the platform runs) with an apiKeyAuthentication policy selecting key Secrets by label,
# External Secrets 2.14.0 with its Password generator, Kubernetes. What is a stand-in: Helm's own apply (the script applies the rendered Secrets,
# Password and ExternalSecret and deletes the ones a render stopped producing), the upstream behind the gateway (a stub), and the child (the
# key the child holds is the host Secret it is synced from; the sync itself is proven in hack/kind-llm-key-switch.sh).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.36.4@sha256:099e049362a1526b2db71494e1947aae99bd16290d7c895f2b7ea312e3cbfaed}"
gwapi="${GATEWAY_API_VERSION:-v1.7.0}"; agw="${AGENTGATEWAY_VERSION:-v1.8.1}"; eso="${ESO_CHART_VERSION:-2.14.0}"
cluster="llmrot-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"; ns=tenant-vc; cl=vc; bns=krateo-system; port=18080
probe_pid=""
cleanup() { [ -n "$probe_pid" ] && kill "$probe_pid" 2>/dev/null || true; [ -n "${pf_pid:-}" ] && kill "$pf_pid" 2>/dev/null || true; kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
die() { echo "FAIL: $1"; K get pods -A 2>&1 | tail -30; exit 1; }
pass() { echo "PASS: $1"; }
keyof() { K -n "$1" get secret "$2" -o jsonpath='{.data.apiKey}' 2>/dev/null | base64 -d; }
status_of() { python3 -I - "$port" "$1" <<'PY'
import http.client, sys
try:
    c = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=5)
    c.request("POST", "/v1/chat/completions", body='{"model":"m","messages":[]}', headers={"Host": "llm.test", "Content-Type": "application/json", "Authorization": "Bearer " + sys.argv[2]})
    r = c.getresponse(); r.read(); print(r.status)
except Exception:
    print(0)
PY
}
wait_status() { local key=$1 want=$2 i; for i in $(seq 1 90); do [ "$(status_of "$key")" = "$want" ] && return 0; sleep 1; done; return 1; }

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
echo "STEP 1: Gateway API $gwapi, agentgateway $agw, External Secrets $eso"
K apply --server-side -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/$gwapi/experimental-install.yaml" >/dev/null
H upgrade --install agentgateway-crds oci://cr.agentgateway.dev/charts/agentgateway-crds --version "$agw" -n agentgateway-system --create-namespace --wait >/dev/null
H upgrade --install agentgateway oci://cr.agentgateway.dev/charts/agentgateway --version "$agw" -n agentgateway-system --wait --timeout 6m >/dev/null
H repo add external-secrets https://charts.external-secrets.io >/dev/null
H upgrade --install external-secrets external-secrets/external-secrets --version "$eso" -n external-secrets --create-namespace --set installCRDs=true --wait --timeout 6m >/dev/null
echo "gateway controller image: $(K -n agentgateway-system get deploy -o jsonpath='{..image}')"
echo "external-secrets image:   $(K -n external-secrets get deploy external-secrets -o jsonpath='{..image}')"
K -n agentgateway-system get deploy -o jsonpath='{..image}' | grep -q "$agw" || die "the controller is not $agw"
pass "STEP 1: installed"

echo "STEP 2: the chart's platform (CRDs without the stand-ins for kinds that are now real, profile, platform ConfigMap), the gateway, the policy, a stub upstream"
for f in "$root"/chart/ci/crds/*.yaml; do [ "$(basename "$f")" = rendered-kinds.yaml ] || K apply -f "$f" >/dev/null; done
K wait --for=condition=Established crd --all --timeout=120s >/dev/null
K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null
K create namespace "$ns" >/dev/null
K -n "$bns" apply -f - >/dev/null <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: stub}
data:
  s.py: |
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def do_POST(self):
            self.rfile.read(int(self.headers.get("Content-Length", 0)))
            b = b'{"id":"x","object":"chat.completion","choices":[]}'
            self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
        def log_message(self, *a): pass
    ThreadingHTTPServer(("", 8080), H).serve_forever()
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: stub}
spec:
  replicas: 1
  selector: {matchLabels: {app: stub}}
  template:
    metadata: {labels: {app: stub}}
    spec:
      containers:
        - name: c
          image: mirror.gcr.io/library/python:3.13-alpine@sha256:8451adc2cf05f2fb0c76ef80e3a9f9b6866b1d20137f6d39e9dc955c41cb7f56
          command: [python, -I, -u, /s/s.py]
          volumeMounts: [{name: s, mountPath: /s}]
          readinessProbe: {tcpSocket: {port: 8080}}
      volumes: [{name: s, configMap: {name: stub}}]
---
apiVersion: v1
kind: Service
metadata: {name: stub}
spec: {selector: {app: stub}, ports: [{port: 8080}]}
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: gw}
spec:
  gatewayClassName: agentgateway
  listeners: [{name: http, port: 8080, protocol: HTTP, allowedRoutes: {namespaces: {from: Same}}}]
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: llm}
spec:
  parentRefs: [{name: gw}]
  hostnames: [llm.test]
  rules: [{backendRefs: [{name: stub, port: 8080}]}]
---
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayPolicy
metadata: {name: client-keys}
spec:
  targetRefs: [{group: gateway.networking.k8s.io, kind: Gateway, name: gw}]
  traffic:
    apiKeyAuthentication:
      mode: Strict
      secretSelector: {matchLabels: {llm.krateo.io/client-keys: "true"}}
YAML
K -n "$bns" rollout status deploy/stub --timeout=300s >/dev/null
for i in $(seq 1 60); do K -n "$bns" get deploy gw >/dev/null 2>&1 && break; sleep 3; done
K -n "$bns" rollout status deploy/gw --timeout=300s >/dev/null || die "the gateway proxy did not start"
echo "proxy image: $(K -n "$bns" get deploy gw -o jsonpath='{..image}')"
K -n "$bns" port-forward svc/gw "$port:8080" >/dev/null 2>&1 & pf_pid=$!
sleep 3
pass "STEP 2: platform and gateway up"

render() { # render <out> -> renders the chart (templates/vcluster.yaml) against the live cluster; the first call is an install, later ones upgrades
  local out=$1 up=""; [ -n "${installed:-}" ] && up="--is-upgrade"
  H template "$cl" "$work/chart" --dry-run=server -n "$ns" $up -f "$work/chart/ci/render-values.yaml" --set instanceName="$cl" -s templates/vcluster.yaml > "$out" 2> "$work/render.err"
}
apply_render() { # apply_render <label> : what Helm's apply of the release does for the objects this feature owns
  render "$work/r.yaml" || { echo "RENDER FAILED ($1): $(tr '\n' ' ' < "$work/render.err" | cut -c1-400)"; return 1; }
  installed=1
  python3 -I - "$work/r.yaml" "$work/apply.yaml" "$work/delete.txt" "$cl" "$ns" "$bns" <<'PY'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
cl, ns, bns = sys.argv[4:7]
owned = {("Secret", bns, cl + "-llm-client-key"), ("Secret", bns, cl + "-llm-client-key-b"), ("Secret", ns, cl + "-llm-client"),
         ("Password", ns, cl + "-llm-client-next"), ("ExternalSecret", ns, cl + "-llm-client-next")}
keep = [d for d in docs if (d["kind"], d["metadata"].get("namespace"), d["metadata"]["name"]) in owned]
have = {(d["kind"], d["metadata"].get("namespace"), d["metadata"]["name"]) for d in keep}
yaml.safe_dump_all(keep, open(sys.argv[2], "w"))
open(sys.argv[3], "w").write("".join("%s %s %s\n" % (k.lower(), n, name) for k, n, name in sorted(owned - have)))
PY
  K apply -f "$work/apply.yaml" >/dev/null
  while read -r kind n name; do [ -n "$kind" ] && K -n "$n" delete "$kind" "$name" --ignore-not-found >/dev/null; done < "$work/delete.txt"
  return 0
}
names() { K -n "$bns" get secret -l llm.krateo.io/client-keys=true -o name 2>/dev/null | sed 's|secret/||' | sort | tr '\n' ' '; }
phase() { K annotate namespace "$ns" "krateo.io/llm-key-rotation=$1" --overwrite >/dev/null; }
cp -R "$root/chart" "$work/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
probe() { python3 -I "$root/hack/llm_key_rotation_probe.py" "$kc" "kind-$cluster" "$ns" "$cl" "$port" "$1" 2> "$1.summary" & probe_pid=$!; }
probe_stop() { kill "$probe_pid" 2>/dev/null; wait "$probe_pid" 2>/dev/null || true; probe_pid=""; }
summary() { python3 -I - "$1" "$2" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
def first(k, ok):
    return next((r["t"] for r in rows if r[k] is not None and ok(r[k])), None)
held = [r["held"] for r in rows if r["held"] is not None]
bad = [r for r in rows if r["held"] not in (None, 200)]
print("PROBE %s: %d ticks over %.0fs; the key the child holds: %d answers, %d not 200 (%s); old key first 401 at %s; new key first 200 at %s; old key non-200 before its first 401: %d" % (
      sys.argv[2], len(rows), rows[-1]["t"] if rows else 0, len(held), len(bad), sorted(set(r["held"] for r in bad)),
      first("old", lambda s: s == 401), first("new", lambda s: s == 200),
      sum(1 for r in rows if r["old"] not in (200, None) and (first("old", lambda s: s == 401) is None or r["t"] < first("old", lambda s: s == 401)))))
sys.exit(1 if bad else 0)
PY
}

echo "STEP 3: install render: the chart makes the tenant's first key; the gateway accepts it"
apply_render install || die "the install render failed"
[ "$(names)" = "$cl-llm-client-key " ] || die "after the install the accepted hashes are: $(names)"
K1="$(keyof "$ns" "$cl-llm-client")"; [ "${#K1}" -ge 40 ] || die "no first key"
wait_status "$K1" 200 || die "the gateway does not accept the first key"
[ "$(status_of "not-a-key-0123456789-0123456789-0123456789")" = 401 ] || die "control: an unknown key is not refused"
pass "STEP 3: first key accepted, an unknown key refused (hashes: $(names))"

echo "STEP 4: rotation 1, every phase with the probe running"
probe "$work/p1.jsonl"; sleep 3
phase overlap; apply_render overlap-1 || die "overlap render failed"
for i in $(seq 1 60); do [ -n "$(keyof "$ns" "$cl-llm-client-next")" ] && break; sleep 1; done
[ -n "$(keyof "$ns" "$cl-llm-client-next")" ] || die "External Secrets did not make the next key"
[ "$(K -n "$ns" get secret "$cl-llm-client-next" -o jsonpath='{.metadata.ownerReferences[0].kind}')" = ExternalSecret ] || die "the next-key Secret is not owned by its ExternalSecret"
apply_render overlap-2 || die "the second overlap render (the new hash) failed"
[ "$(names)" = "$cl-llm-client-key $cl-llm-client-key-b " ] || die "in overlap the accepted hashes are: $(names)"
K2="$(keyof "$ns" "$cl-llm-client-next")"; [ "$K2" != "$K1" ] || die "the next key equals the first"
wait_status "$K2" 200 || die "the gateway does not accept the new key in overlap"
[ "$(status_of "$K1")" = 200 ] || die "the old key stopped working in overlap"
[ "$(keyof "$ns" "$cl-llm-client")" = "$K1" ] || die "in overlap the child's key changed"
pass "STEP 4a: overlap: both keys accepted (hashes: $(names)); the child still holds the old key"
# External Secrets: the generated value is stable
sleep 20; [ "$(keyof "$ns" "$cl-llm-client-next")" = "$K2" ] || die "the generator output changed on its own (refreshInterval 0)"
K -n external-secrets rollout restart deploy external-secrets >/dev/null; K -n external-secrets rollout status deploy external-secrets --timeout=180s >/dev/null; sleep 15
[ "$(keyof "$ns" "$cl-llm-client-next")" = "$K2" ] || die "the generator output changed after a controller restart"
pass "STEP 4b: the next key is unchanged after 20 s and after an External Secrets controller restart"
apply_render overlap-3 || die "a repeated overlap render failed"
# refusals against the real cluster
phase done; if apply_render skip-done; then die "overlap -> done was not refused"; else grep -q "asks for \"done\"" "$work/render.err" && pass "STEP 4c: overlap -> done refused: $(tr '\n' ' ' < "$work/render.err" | grep -o 'in state[^;]*asks for "done"' | head -1)" || die "wrong refusal: $(cat "$work/render.err")"; fi
phase overlap
phase switch; apply_render switch || die "switch render failed"
for i in $(seq 1 30); do [ "$(keyof "$ns" "$cl-llm-client")" = "$K2" ] && break; sleep 1; done
[ "$(keyof "$ns" "$cl-llm-client")" = "$K2" ] || die "the host Secret did not take the new key"
[ "$(names)" = "$cl-llm-client-key $cl-llm-client-key-b " ] || die "in switch the accepted hashes are: $(names)"
sleep 10
[ "$(status_of "$K1")" = 200 ] && [ "$(status_of "$K2")" = 200 ] || die "in switch both keys must still work"
pass "STEP 4d: switch: the host Secret holds the new key; both keys still accepted"
phase done; apply_render done || die "done render failed"
wait_status "$K1" 401 || die "the old key still works after done"
[ "$(names)" = "$cl-llm-client-key-b " ] || die "after done the accepted hashes are: $(names)"
[ "$(status_of "$K2")" = 200 ] || die "the new key does not work after done"
for i in $(seq 1 30); do K -n "$ns" get secret "$cl-llm-client-next" >/dev/null 2>&1 || break; sleep 1; done
K -n "$ns" get secret "$cl-llm-client-next" >/dev/null 2>&1 && die "the next-key Secret was not removed by done"
sleep 3; probe_stop
pass "STEP 4e: done: the old key is refused, the new one works, the generator and its Secret are gone (hashes: $(names))"
summary "$work/p1.jsonl" "rotation 1" | tee "$work/s1.txt" || die "the key the child holds was refused at some moment during rotation 1 (see the PROBE line)"
cat "$work/p1.jsonl.summary"

echo "STEP 5: negative control: swap the hash IN PLACE (what the design refuses to do); the probe must see the interruption"
probe "$work/pc.jsonl"; sleep 3
K3="negctl-$(head -c 24 /dev/urandom | base64 | tr -dc A-Za-z0-9)-0123456789"
python3 -I - "$K3" "$bns" "$cl-llm-client-key-b" "$kc" "kind-$cluster" "$work/orig-entry" <<'PY'
import base64, hashlib, json, subprocess, sys
k3, bns, name, kc, ctx, keep = sys.argv[1:7]
raw = subprocess.check_output(["kubectl", "--kubeconfig", kc, "--context", ctx, "-n", bns, "get", "secret", name, "-o", "json"])
d = json.loads(raw)
(entry_key, entry), = d["data"].items()
open(keep, "w").write(entry_key + " " + entry)
doc = json.loads(base64.b64decode(entry))
doc["keyHash"] = "sha256:" + hashlib.sha256(k3.encode()).hexdigest()
d["data"][entry_key] = base64.b64encode(json.dumps(doc).encode()).decode()
subprocess.run(["kubectl", "--kubeconfig", kc, "--context", ctx, "apply", "-f", "-"], input=json.dumps(d).encode(), check=True, capture_output=True)
PY
sleep 8; probe_stop
if summary "$work/pc.jsonl" "negative control (in-place swap)" > "$work/sc.txt"; then cat "$work/sc.txt"; die "the negative control did not interrupt the key the child holds: the probe could not have seen an interruption"; fi
cat "$work/sc.txt"
pass "STEP 5: the in-place swap made the key the child holds fail, and the probe saw it (so a clean rotation 1 is a real result)"
# put the original hash back (the chart REFUSES to render over a hash that does not match the host key, which is itself the guard against this swap)
if apply_render refuse-swap; then die "the chart rendered over a swapped hash"; fi
grep -q "does not match the key in the host Secret" "$work/render.err" || die "wrong refusal over a swapped hash: $(cat "$work/render.err")"
read -r ek ev < "$work/orig-entry" || true
K -n "$bns" patch secret "$cl-llm-client-key-b" --type merge -p "{\"data\":{\"$ek\":\"$ev\"}}" >/dev/null
apply_render restore || die "restore render failed"
wait_status "$K2" 200 || die "the restore did not bring the key back"

echo "STEP 6: a lookup miss never creates a key"
phase overlap; apply_render overlap-r2a || die "rotation 2 overlap failed"
for i in $(seq 1 60); do [ -n "$(keyof "$ns" "$cl-llm-client-next")" ] && break; sleep 1; done
apply_render overlap-r2b || die "rotation 2 second overlap render failed"
[ "$(names)" = "$cl-llm-client-key $cl-llm-client-key-b " ] || die "rotation 2 overlap: accepted hashes are: $(names)"
pass "STEP 6a: a second rotation starts clean after done (the new hash went to slot a, the old stayed on slot b: $(names))"
KN2="$(keyof "$ns" "$cl-llm-client-next")"
K -n external-secrets scale deploy external-secrets --replicas=0 >/dev/null; sleep 5
K -n "$ns" delete secret "$cl-llm-client-next" >/dev/null
before="$(K -n "$ns" get secrets -o name | wc -l)"
if apply_render miss; then die "a render with the next-key Secret missing succeeded"; fi
grep -q "next key Secret .* is missing" "$work/render.err" || die "wrong failure for the miss: $(cat "$work/render.err")"
[ "$(K -n "$ns" get secrets -o name | wc -l)" = "$before" ] || die "the failed render created or removed a Secret"
[ "$(names)" = "$cl-llm-client-key $cl-llm-client-key-b " ] || die "the failed render changed the accepted hashes: $(names)"
pass "STEP 6b: lookup miss: the render fails ($(tr '\n' ' ' < "$work/render.err" | grep -o 'the next key Secret [^.]*' | head -1)); no key was created and nothing was removed"
K -n external-secrets scale deploy external-secrets --replicas=1 >/dev/null; K -n external-secrets rollout status deploy external-secrets --timeout=180s >/dev/null
for i in $(seq 1 60); do [ -n "$(keyof "$ns" "$cl-llm-client-next")" ] && break; sleep 1; done
KN3="$(keyof "$ns" "$cl-llm-client-next")"
echo "External Secrets after the target Secret was deleted made a $([ "$KN3" = "$KN2" ] && echo SAME || echo DIFFERENT) value"
if apply_render after-delete; then [ "$KN3" = "$KN2" ] || die "the value changed and the render did not refuse"; pass "STEP 6c: the regenerated value is the same: the render proceeds"
else grep -q "changed since the overlap began" "$work/render.err" || die "wrong failure after the regenerated value: $(cat "$work/render.err")"; [ "$KN3" != "$KN2" ] || die "refused although the value is unchanged"; pass "STEP 6c: the regenerated value differs and the render REFUSES (changed since the overlap began); the gateway still accepts: $(names)"; fi

echo "STEP 7: one recovery for every stuck state, probe running, nothing refused"
# parse the failure message: names only
recovery_names() { # prints "<keep> <drop>" from the last render failure
  python3 -I - "$work/render.err" <<'PY'
import re, sys
t = " ".join(open(sys.argv[1]).read().split())
k = re.search(r"matches the key in the host Secret \S+ is (\S+): keep it", t)
d = re.search(r"delete the other hash Secret, \S+/(\S+?),", t)
print(k.group(1), d.group(1)) if k and d else sys.exit(1)
PY
}
recover() { # recover <expected keep> <expected drop>
  read -r keep drop < <(recovery_names) || die "the failure message does not name the hash Secret to keep and to delete: $(cat "$work/render.err")"
  [ "$keep $drop" = "$1 $2" ] || die "the message names keep=$keep drop=$drop, expected $1 $2"
  grep -qE "sha256|$(keyof "$ns" "$cl-llm-client" | cut -c1-12)" "$work/render.err" && die "the failure message carries a key or a hash"
  K -n "$bns" delete secret "$drop" >/dev/null
  phase done
  apply_render recovered || die "the render after the recovery failed"
  [ "$(names)" = "$keep " ] || die "after the recovery the accepted hashes are: $(names)"
}
probe "$work/p7.jsonl"; sleep 2
# (a) the overlap of rotation 2 is stuck (the next key changed): host key is the one on slot b
recover "$cl-llm-client-key-b" "$cl-llm-client-key"
pass "STEP 7a: recovery from a changed next key during overlap: kept $(names)"
gone_next() { for i in $(seq 1 60); do K -n "$ns" get secret "$cl-llm-client-next" >/dev/null 2>&1 || return 0; sleep 1; done; die "the next-key Secret of the cancelled rotation is still there"; }
# rotation 3, so the other two cases start from a healthy state
gone_next
phase overlap; apply_render r3a || die "rotation 3 overlap failed"
for i in $(seq 1 60); do [ -n "$(keyof "$ns" "$cl-llm-client-next")" ] && break; sleep 1; done
apply_render r3b || die "rotation 3 second overlap render failed"
phase switch; apply_render r3s || die "rotation 3 switch failed"
# (b) done applied only partly: generator and next-key Secret gone, old hash still there
K -n "$ns" delete externalsecret "$cl-llm-client-next" >/dev/null; K -n "$ns" delete passwords.generators.external-secrets.io "$cl-llm-client-next" --ignore-not-found >/dev/null; K -n "$ns" delete secret "$cl-llm-client-next" --ignore-not-found >/dev/null
phase done
if apply_render partial; then die "a partly applied done was rendered"; fi
recover "$cl-llm-client-key" "$cl-llm-client-key-b"
pass "STEP 7b: recovery from a partly applied done: kept $(names)"
# (c) the next-key Secret deleted during switch
gone_next
phase overlap; apply_render r4a || die "rotation 4 overlap failed"
for i in $(seq 1 60); do [ -n "$(keyof "$ns" "$cl-llm-client-next")" ] && break; sleep 1; done
apply_render r4b || die "rotation 4 second overlap failed"
phase switch; apply_render r4s || die "rotation 4 switch failed"
K -n "$ns" delete externalsecret "$cl-llm-client-next" >/dev/null; K -n "$ns" delete secret "$cl-llm-client-next" --ignore-not-found >/dev/null
if apply_render sw-miss; then die "a switch without the next-key Secret rendered"; fi
recover "$cl-llm-client-key-b" "$cl-llm-client-key"
pass "STEP 7c: recovery from a deleted next key during switch: kept $(names)"
# annotation left at switch after recovery: refused with the hint
phase switch; if apply_render idle-switch; then die "idle + switch rendered"; fi
grep -q "set it to done" "$work/render.err" || die "idle + switch: no hint: $(cat "$work/render.err")"
phase done; apply_render idle-done || die "idle + done failed"
sleep 3; probe_stop
summary "$work/p7.jsonl" "recoveries" | tee "$work/s7.txt" || die "the key the child holds was refused during a recovery"

echo "STEP 8: Helm's own apply: helm upgrade through every phase with the real chart templates"
hns=tenant-hv; hc=hv
# Helm installs the whole chart, so every kind it renders needs a CRD; the stand-ins of the render gate fill in only those the cluster does not have
python3 -I - "$root/chart/ci/crds/rendered-kinds.yaml" "$work/missing-crds.yaml" "$(K get crd -o name | sed 's|.*/||' | tr '\n' ' ')" <<'PY'
import sys, yaml
have = set(sys.argv[3].split())
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d["metadata"]["name"] not in have]
yaml.safe_dump_all(docs, open(sys.argv[2], "w"))
print("stand-in CRDs for kinds this cluster does not run:", ", ".join(d["metadata"]["name"] for d in docs))
PY
K apply -f "$work/missing-crds.yaml" >/dev/null; K wait --for=condition=Established crd --all --timeout=60s >/dev/null
K create namespace "$hns" >/dev/null
HU() { H upgrade --install "$hc" "$work/chart" -n "$hns" -f "$work/chart/ci/render-values.yaml" --set instanceName="$hc" > "$work/helm.out" 2>&1 || { tail -5 "$work/helm.out" | cut -c1-400; return 1; }; }
hnames() { K -n "$bns" get secret -l llm.krateo.io/client-keys=true -o name | sed 's|secret/||' | grep "^$hc-" | sort | tr '\n' ' '; }
hphase() { K annotate namespace "$hns" "krateo.io/llm-key-rotation=$1" --overwrite >/dev/null; }
HU || die "helm install of the chart failed"
[ "$(hnames)" = "$hc-llm-client-key " ] || die "helm install: hashes $(hnames)"
HK1="$(keyof "$hns" "$hc-llm-client")"; wait_status "$HK1" 200 || die "helm install: the gateway does not accept the first key"
hphase overlap; HU || die "helm upgrade overlap failed"
for i in $(seq 1 60); do [ -n "$(keyof "$hns" "$hc-llm-client-next")" ] && break; sleep 1; done
HU || die "helm upgrade overlap 2 failed"
[ "$(hnames)" = "$hc-llm-client-key $hc-llm-client-key-b " ] || die "helm overlap: hashes $(hnames)"
HK2="$(keyof "$hns" "$hc-llm-client-next")"; wait_status "$HK2" 200 || die "helm overlap: new key not accepted"
hphase switch; HU || die "helm upgrade switch failed"
[ "$(keyof "$hns" "$hc-llm-client")" = "$HK2" ] || die "helm switch: the host Secret does not hold the new key"
[ "$(status_of "$HK1")" = 200 ] && [ "$(status_of "$HK2")" = 200 ] || die "helm switch: both keys must work"
hphase done; HU || die "helm upgrade done failed"
wait_status "$HK1" 401 || die "helm done: the old key still works"
[ "$(status_of "$HK2")" = 200 ] || die "helm done: the new key does not work"
[ "$(hnames)" = "$hc-llm-client-key-b " ] || die "helm done: hashes $(hnames)"
K -n "$hns" get secret "$hc-llm-client-next" >/dev/null 2>&1 && die "helm done: the next-key Secret is still there"
K -n "$hns" get externalsecret "$hc-llm-client-next" >/dev/null 2>&1 && die "helm done: the ExternalSecret is still there"
echo "helm history: $(H -n "$hns" history "$hc" -o json | python3 -c 'import json,sys; print(len(json.load(sys.stdin)), "revisions")')"
pass "STEP 8: helm created and removed the hash Secrets, generator and next-key Secret itself through install, overlap, switch, done (hashes: $(hnames))"
echo "DONE"
