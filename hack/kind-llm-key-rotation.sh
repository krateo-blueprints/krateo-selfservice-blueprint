#!/usr/bin/env bash
# Automatic rotation proof for the tenant LLM client key (docs/llm-key-rotation.md), on a throw-away kind cluster created and deleted inside this script.
# Run by .github/workflows/llm-key-rotation-kind.yaml. Keys are placeholders made on this disposable cluster; none is printed.
#
# What is real: the selfservice chart's own render (helm template --dry-run=server against the cluster, so every lookup reads real state), the
# agentgateway controller and proxy v1.8.1 (the version the platform runs) with an apiKeyAuthentication policy selecting key Secrets by label,
# External Secrets 2.14.0 with its Password generator, Kubernetes. What is a stand-in: Helm's own apply (the script applies the rendered Secrets,
# Password and ExternalSecret and deletes the ones a render stopped producing), the upstream behind the gateway (a stub), and the child (the
# key the child holds is the host Secret it is synced from; the sync itself is proven in hack/kind-llm-key-switch.sh).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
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
          image: mirror.gcr.io/library/python:3.15.3-alpine3.25@sha256:13776e2caf0d34b5e76aedb7cec8682d4912b694e2cfda15ec7391124c1d211b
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
setkey() { K -n "$bns" patch configmap selfservice-platform --type merge -p "{\"data\":{\"$1\":\"$2\"}}" >/dev/null; }
tick() { apply_render "${1:-tick}" || die "render failed ($1): $(tr '\n' ' ' < "$work/render.err" | cut -c1-400)"; }  # one composition reconcile
nextkey() { keyof "$ns" "$cl-llm-client-next"; }
until_names() { local want=$1 label=$2 i; for i in $(seq 1 60); do tick "$label"; [ "$(names)" = "$want" ] && return 0; sleep 2; done; return 1; }
changes_within() { local base=$1 secs=$2 i; for i in $(seq 1 "$secs"); do [ "$(nextkey)" != "$base" ] && return 0; sleep 1; done; return 1; }
# The generated key is not a constant between two reads: External Secrets can write the staging Secret again after the first write that a force-sync
# or a refresh caused (a status-update conflict re-runs the Password generator), so a key read once and asserted later can be a key the chart never
# staged. Render, read the key the Secret holds NOW, and wait, bounded (45 renders, 2 s apart), until the gateway accepts that very key; NEXT is it.
NEXT=""
stage_accepted() { local label=$1 k i; for i in $(seq 1 45); do tick "$label"; k="$(nextkey)"; if [ -n "$NEXT" ] && [ "$k" != "$NEXT" ]; then echo "NOTE: $label: the generated key changed again after it was read (External Secrets wrote the staging Secret twice); staging the newest"; K -n "$ns" get externalsecret "$cl-llm-client-next" -o jsonpath='{.status.refreshTime} {.status.syncedResourceVersion}{"\n"}' 2>/dev/null || true; fi; NEXT="$k"; [ "$(status_of "$k")" = 200 ] && return 0; sleep 2; done; return 1; }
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


echo "STEP 3: platform keys, install render: the chart seeds the first key once; External Secrets makes the next one by itself"
setkey llm-key-refresh-interval 0; setkey llm-key-grace-window 60s
tick install
[ "$(names)" = "$cl-llm-client-key " ] || die "after the install the accepted hashes are: $(names)"
K1="$(keyof "$ns" "$cl-llm-client")"; [ "${#K1}" -ge 40 ] || die "no first key"
wait_status "$K1" 200 || die "the gateway does not accept the first key"
[ "$(status_of "not-a-key-0123456789-0123456789-0123456789")" = 401 ] || die "control: an unknown key is not refused"
for i in $(seq 1 60); do [ -n "$(nextkey)" ] && break; sleep 1; done
[ -n "$(nextkey)" ] || die "External Secrets did not make the next key"
[ "$(K -n "$ns" get secret "$cl-llm-client-next" -o jsonpath='{.metadata.ownerReferences[0].kind}')" = ExternalSecret ] || die "the next-key Secret is not owned by its ExternalSecret"
[ "$(K -n "$ns" get secret "$cl-llm-client" -o jsonpath='{.metadata.ownerReferences[0].kind}')" = "" ] || die "the host Secret is owned by something: Helm's apply alone owns it"
[ "$(nextkey)" != "$K1" ] || die "the generated key equals the seed"
pass "STEP 3: first key accepted, an unknown key refused, the generated next key exists and is owned by its ExternalSecret (not by Helm)"

echo "STEP 4: automatic adoption with no annotation and no human: stage, promote, retire, probe running"
probe "$work/p1.jsonl"; sleep 3
G1="$(nextkey)"
tick stage
[ "$(names)" = "$cl-llm-client-key $cl-llm-client-key-b " ] || die "after stage the accepted hashes are: $(names)"
wait_status "$G1" 200 || die "the gateway does not accept the staged key"
[ "$(status_of "$K1")" = 200 ] || die "the old key stopped working at stage"
[ "$(keyof "$ns" "$cl-llm-client")" = "$K1" ] || die "at stage the child's key changed already (the gateway must accept the new key first)"
pass "STEP 4a: stage: both keys accepted, the child still holds the old key"
tick promote
[ "$(keyof "$ns" "$cl-llm-client")" = "$G1" ] || die "promote: the host Secret did not take the generated key"
[ "$(status_of "$K1")" = 200 ] && [ "$(status_of "$G1")" = 200 ] || die "in the grace window both keys must work"
stamp="$(K -n "$bns" get secret -l llm.krateo.io/client-keys=true -o json | python3 -I -c 'import json,sys; print(sorted(i["metadata"].get("annotations",{}).get("krateo.io/superseded-at","") for i in json.load(sys.stdin)["items"])[-1])')"
[ -n "$stamp" ] || die "promote: the replaced slot carries no superseded-at"
pass "STEP 4b: promote: the host Secret (the child's copy) holds the new key, both keys still accepted, the old slot is stamped"
until_names "$cl-llm-client-key-b " retire || die "the replaced key was not retired after the grace window: $(names)"
wait_status "$K1" 401 || die "the old key still works after the window"
[ "$(status_of "$G1")" = 200 ] || die "the new key does not work after retire"
pass "STEP 4c: retire: the old key is refused after the window, the new one works (hashes: $(names))"
sleep 3; probe_stop
summary "$work/p1.jsonl" "automatic rotation 1" | tee "$work/s1.txt" || die "the key the child holds was refused at some moment during rotation 1 (see the PROBE line)"
cat "$work/p1.jsonl.summary"

echo "STEP 4d: negative control: swap the current hash IN PLACE (what the design never does); the probe must see the interruption"
probe "$work/pc.jsonl"; sleep 3
cur="$(names | tr -d ' ')"
python3 -I - "$(head -c 24 /dev/urandom | base64 | tr -dc A-Za-z0-9)-0123456789-0123456789" "$bns" "$cur" "$kc" "kind-$cluster" "$work/orig-entry" <<'PY'
import base64, hashlib, json, subprocess, sys
k3, bns, name, kc, ctx, keep = sys.argv[1:7]
d = json.loads(subprocess.check_output(["kubectl", "--kubeconfig", kc, "--context", ctx, "-n", bns, "get", "secret", name, "-o", "json"]))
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
if apply_render refuse-swap; then die "the chart rendered over a swapped hash"; fi
grep -q "matches neither hash Secret" "$work/render.err" || die "wrong refusal over a swapped hash: $(cat "$work/render.err")"
read -r ek ev < "$work/orig-entry" || true
K -n "$bns" patch secret "$cur" --type merge -p "{\"data\":{\"$ek\":\"$ev\"}}" >/dev/null
tick restore; wait_status "$G1" 200 || die "the restore did not bring the key back"
pass "STEP 4d: the in-place swap made the key the child holds fail and the probe saw it; the chart refused to render over it; restored"

echo "STEP 5: on demand: the force-sync annotation makes a new key at once, and the chart adopts it"
probe "$work/p2.jsonl"; sleep 3
KH="$(keyof "$ns" "$cl-llm-client")"; V="$(nextkey)"
[ "$V" = "$KH" ] || die "before the force-sync the staging Secret and the host Secret differ: a rotation is still going on"
K -n "$ns" annotate externalsecret "$cl-llm-client-next" "force-sync=$(date +%s)" --overwrite >/dev/null
changes_within "$V" 90 || { K -n "$ns" get externalsecret "$cl-llm-client-next" -o yaml | sed -n '/^metadata:/,$p' | head -70; die "the generated value did not change after force-sync"; }
G2="$(nextkey)"; [ "$G2" != "$V" ] || die "force-sync: same value"
pass "STEP 5a: force-sync: the generated key changed"
NEXT="$G2"; stage_accepted stage2 || die "the staged key is not accepted by the gateway after 45 renders (the key of the last render; hashes: $(names))"; G2="$NEXT"
tick promote2
[ "$(keyof "$ns" "$cl-llm-client")" = "$G2" ] || die "the consumer-side copy (the host Secret the child is synced from) did not follow the force-sync"
pass "STEP 5b: the host Secret followed the force-sync (G2); hashes: $(names)"
# a second force-sync inside the first one's window: the previous key is NOT cut, the new key waits
K -n "$ns" annotate externalsecret "$cl-llm-client-next" "force-sync=$(date +%s)-b" --overwrite >/dev/null
changes_within "$G2" 90 || die "second force-sync: the generated value did not change"
G3="$(nextkey)"
tick defer
[ "$(names)" = "$cl-llm-client-key $cl-llm-client-key-b " ] || die "defer: hashes are $(names)"
[ "$(status_of "$G3")" = 401 ] || die "defer: the newest key is accepted already: the old key may have been cut"
[ "$(status_of "$V")" = 200 ] || die "defer: the previous key (inside its window) was cut"
pass "STEP 5c: a second force-sync inside the window defers: the previous key stays accepted, the newest is not staged yet"
NEXT="$G3"; stage_accepted d2 || die "after the window the deferred key was not staged and accepted after 45 renders (hashes: $(names))"; G3="$NEXT"
tick promote3; [ "$(keyof "$ns" "$cl-llm-client")" = "$G3" ] || die "promote3: the host Secret did not take the newest key"
for i in $(seq 1 60); do tick r; [ "$(names | wc -w)" = 1 ] && break; sleep 2; done
[ "$(names | wc -w)" = 1 ] || die "the replaced key was not retired: $(names)"
wait_status "$G2" 401 || die "G2 still works after its window"
[ "$(status_of "$G3")" = 200 ] || die "the newest key does not work"
sleep 3; probe_stop
summary "$work/p2.jsonl" "on-demand rotations" | tee "$work/s2.txt" || die "the key the child holds was refused during an on-demand rotation"
pass "STEP 5d: three keys in a row, the key the child holds was never refused (hashes: $(names))"

echo "STEP 6: the refresh interval makes the value change by itself; planted control: without it the same check fails"
V="$(nextkey)"
if changes_within "$V" 75; then die "CONTROL BROKEN: with refreshInterval 0 and no force-sync the value changed, so the value-changes check cannot tell a refresh from noise"; fi
pass "STEP 6a: CONTROL: refreshInterval 0, no force-sync, 75 s: the value-changes check FAILS (value unchanged), as it must"
setkey llm-key-refresh-interval 1m; tick refresh-on
[ "$(K -n "$ns" get externalsecret "$cl-llm-client-next" -o jsonpath='{.spec.refreshInterval}')" = 1m ] || die "the ExternalSecret does not carry the platform's refresh interval"
sleep 25; V="$(nextkey)"
changes_within "$V" 150 || die "refreshInterval 1m: the value did not change by itself within 150 s"
pass "STEP 6b: refreshInterval 1m, no force-sync: the generated value changed by itself"
setkey llm-key-refresh-interval 0; tick refresh-off; sleep 10

echo "STEP 7: Helm's own apply: no ownership fight between Helm and External Secrets"
hns=tenant-hv; hc=hv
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
setkey llm-key-grace-window 20s
HU || die "helm install of the chart failed"
HK1="$(keyof "$hns" "$hc-llm-client")"; wait_status "$HK1" 200 || die "helm install: the gateway does not accept the first key"
for i in $(seq 1 60); do [ -n "$(keyof "$hns" "$hc-llm-client-next")" ] && break; sleep 1; done
HG="$(keyof "$hns" "$hc-llm-client-next")"; [ -n "$HG" ] || die "helm install: External Secrets made no next key"
K -n "$hns" annotate externalsecret "$hc-llm-client-next" "force-sync=helm-$(date +%s)" --overwrite >/dev/null
sleep 8; HG="$(keyof "$hns" "$hc-llm-client-next")"
HU || die "helm upgrade 1 failed"
H -n "$hns" get manifest "$hc" | python3 -I -c '
import sys, yaml
ks = {(d["kind"], d["metadata"]["name"]) for d in yaml.safe_load_all(sys.stdin) if d}
n = "'"$hc"'-llm-client-next"
sys.exit(0 if {("Password", n), ("ExternalSecret", n)} <= ks and ("Secret", n) not in ks else 1)' || die "the Helm release must own the Password and the ExternalSecret and NOT the staging Secret"
[ "$(keyof "$hns" "$hc-llm-client-next")" = "$HG" ] || die "helm upgrade changed the generated value"
K -n "$hns" get externalsecret "$hc-llm-client-next" -o jsonpath='{.metadata.annotations.force-sync}' | grep -q '^helm-' || die "helm upgrade removed the force-sync annotation"
[ "$(K -n "$hns" get externalsecret "$hc-llm-client-next" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ] || die "the ExternalSecret is not Ready after helm upgrade"
[ "$(hnames)" = "$hc-llm-client-key $hc-llm-client-key-b " ] || die "helm upgrade 1 (stage): hashes $(hnames)"
wait_status "$HG" 200 || die "helm stage: the new key is not accepted"
HU || die "helm upgrade 2 failed"
[ "$(keyof "$hns" "$hc-llm-client")" = "$HG" ] || die "helm promote: the host Secret does not hold the new key"
[ "$(status_of "$HK1")" = 200 ] && [ "$(status_of "$HG")" = 200 ] || die "helm promote: both keys must work"
for i in $(seq 1 30); do sleep 2; HU || die "helm upgrade (retire) failed"; [ "$(hnames | wc -w)" = 1 ] && break; done
[ "$(hnames | wc -w)" = 1 ] || die "helm: the replaced hash was not removed: $(hnames)"
wait_status "$HK1" 401 || die "helm retire: the old key still works"
[ "$(status_of "$HG")" = 200 ] || die "helm retire: the new key does not work"
[ "$(keyof "$hns" "$hc-llm-client-next")" = "$HG" ] || die "helm retire changed the staging Secret"
pass "STEP 7: Helm applied the release through stage, promote and retire; the staging Secret stayed External Secrets'; force-sync survived helm upgrades; ExternalSecret Ready (hashes: $(hnames))"
echo "DONE"
