#!/usr/bin/env bash
# Does the real kagent roll an agent's pod BY ITSELF when the Secret holding its model key changes (what the rotation's `switch` does inside the child)?
# Real: kagent controller and agent runtime at the version the child platform pins. Stand-in: the model (an OpenAI-compatible server that records a hash
# of the Authorization header of every call, nothing else). Placeholder keys, created and deleted on a disposable kind cluster.
# Measured: whether and when a new pod appears, whether the agent has a ready pod at every sample, and which key the new pod sends.
# Run by .github/workflows/llm-key-kagent-kind.yaml.
set -euo pipefail
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
kagent="${KAGENT_VERSION:-0.10.1}"
cluster="llmkagent-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"; ns=kagent
cleanup() { [ -n "${pf_pid:-}" ] && kill "$pf_pid" 2>/dev/null || true; kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
die() { echo "FAIL: $1"; K -n "$ns" get pods,agents,modelconfigs 2>&1 | head -30; K -n "$ns" logs deploy/kagent-controller --tail=60 2>&1 | tail -60; K -n "$ns" logs deploy/llm --tail=30 2>&1|tail -30; exit 1; }
pass() { echo "PASS: $1"; }
sha() { sha256sum | cut -c1-16; }
now() { date +%s.%N; }
el() { python3 -c "print('%.1f' % ($(now) - $1))"; }

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
K create namespace "$ns" >/dev/null
K1="client-key-one-$(head -c 24 /dev/urandom | base64 | tr -dc A-Za-z0-9)"; K2="client-key-two-$(head -c 24 /dev/urandom | base64 | tr -dc A-Za-z0-9)"
S1="$(printf %s "Bearer $K1" | sha)"; S2="$(printf %s "Bearer $K2" | sha)"
K -n "$ns" create secret generic llm-client-credential --from-literal=apiKey="$K1" >/dev/null

echo "STEP 1: the stand-in model: records a hash of the Authorization header, answers like a chat completion"
K -n "$ns" apply -f - >/dev/null <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: llm}
data:
  s.py: |
    import hashlib, json, sys, time
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def _send(self, code, body, ctype="application/json"):
            self.send_response(code); self.send_header("Content-Type", ctype); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
        def do_GET(self):
            self._send(200, b'{"object":"list","data":[]}')
        def do_POST(self):
            raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            auth = self.headers.get("Authorization", "")
            print("AUTH %s %s" % (hashlib.sha256(auth.encode()).hexdigest()[:16], self.path), flush=True)
            try: stream = json.loads(raw or b"{}").get("stream")
            except Exception: stream = False
            msg = {"role": "assistant", "content": "ok"}
            base = {"id": "x", "object": "chat.completion", "created": int(time.time()), "model": "m"}
            if stream:
                c1 = dict(base, object="chat.completion.chunk", choices=[{"index": 0, "delta": msg, "finish_reason": None}])
                c2 = dict(base, object="chat.completion.chunk", choices=[{"index": 0, "delta": {}, "finish_reason": "stop"}])
                body = ("data: %s\n\ndata: %s\n\ndata: [DONE]\n\n" % (json.dumps(c1), json.dumps(c2))).encode()
                self._send(200, body, "text/event-stream")
            else:
                self._send(200, json.dumps(dict(base, choices=[{"index": 0, "message": msg, "finish_reason": "stop"}], usage={"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2})).encode())
        def log_message(self, *a): pass
    ThreadingHTTPServer(("", 8080), H).serve_forever()
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: llm}
spec:
  replicas: 1
  selector: {matchLabels: {app: llm}}
  template:
    metadata: {labels: {app: llm}}
    spec:
      containers:
        - name: c
          image: mirror.gcr.io/library/python:3.15.3-alpine3.25@sha256:13776e2caf0d34b5e76aedb7cec8682d4912b694e2cfda15ec7391124c1d211b
          command: [python, -I, -u, /s/s.py]
          volumeMounts: [{name: s, mountPath: /s}]
          readinessProbe: {tcpSocket: {port: 8080}}
      volumes: [{name: s, configMap: {name: llm}}]
---
apiVersion: v1
kind: Service
metadata: {name: llm}
spec: {selector: {app: llm}, ports: [{port: 8080}]}
YAML
K -n "$ns" rollout status deploy/llm --timeout=240s >/dev/null

echo "STEP 2: kagent $kagent (public chart), its default model config pointed at the stand-in and at the key Secret; no bundled agents"
H upgrade --install kagent-crds oci://ghcr.io/kagent-dev/kagent/helm/kagent-crds --version "$kagent" -n "$ns" --wait >/dev/null
args=()
for a in k8s-agent kgateway-agent istio-agent promql-agent observability-agent argo-rollouts-agent helm-agent cilium-policy-agent cilium-manager-agent cilium-debug-agent grafana-mcp kagent-tools kmcp; do args+=(--set "$a.enabled=false"); done
H upgrade --install kagent oci://ghcr.io/kagent-dev/kagent/helm/kagent --version "$kagent" -n "$ns" "${args[@]}" \
  --set ui.enabled=false --set providers.default=openAI --set providers.openAI.model=stand-in \
  --set providers.openAI.apiKeySecretRef=llm-client-credential --set providers.openAI.apiKeySecretKey=apiKey \
  --set providers.openAI.config.baseUrl=http://llm."$ns".svc:8080/v1 --wait --timeout 8m >/dev/null || die "kagent did not install"
echo "kagent controller image: $(K -n "$ns" get deploy kagent-controller -o jsonpath='{..image}')"
K -n "$ns" get modelconfig default-model-config -o jsonpath='{.spec}' | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print("modelconfig apiKeySecret =", d.get("apiKeySecret"), "key =", d.get("apiKeySecretKey"), "baseUrl set =", bool(d.get("openAI",{}).get("baseUrl")))'
K -n "$ns" apply -f - >/dev/null <<'YAML'
apiVersion: kagent.dev/v1alpha2
kind: Agent
metadata: {name: probe-agent}
spec:
  description: stand-in agent for the key switch
  type: Declarative
  declarative:
    modelConfig: default-model-config
    systemMessage: Answer in one word.
YAML
for i in $(seq 1 60); do K -n "$ns" get deploy probe-agent >/dev/null 2>&1 && break; sleep 3; done
K -n "$ns" rollout status deploy/probe-agent --timeout=420s >/dev/null || die "the agent did not become ready"
echo "agent env source: $(K -n "$ns" get deploy probe-agent -o jsonpath='{.spec.template.spec.containers[0].env}' | python3 -I -c 'import json,sys; print([ (e["name"], e["valueFrom"]["secretKeyRef"]["name"]) for e in json.load(sys.stdin) if "valueFrom" in e and "secretKeyRef" in e["valueFrom"]])')"
pass "STEP 2: the agent is ready"

K -n "$ns" port-forward svc/kagent-controller 18083:8083 >/dev/null 2>&1 & pf_pid=$!
sleep 4
invoke() { curl -s -m 60 -o "$work/inv.out" -w '%{http_code}' -X POST "http://127.0.0.1:18083/api/a2a/$ns/probe-agent/" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":"1","method":"message/send","params":{"message":{"kind":"message","messageId":"m'"$RANDOM$RANDOM"'","role":"user","parts":[{"kind":"text","text":"hi"}]}}}' || echo 000; }
llm_auths() { K -n "$ns" logs deploy/llm 2>/dev/null | grep '^AUTH ' | awk '{print $2}'; }
echo "STEP 3: the agent calls the model with the first key"
got=""; for i in $(seq 1 20); do c="$(invoke)"; llm_auths | grep -q "$S1" && { got=1; break; }; echo "invoke $i: http $c: $(head -c 200 "$work/inv.out")"; sleep 3; done
[ -n "$got" ] || die "the stand-in never saw the first key from the agent"
llm_auths | grep -vq "$S1" && die "the stand-in saw a key hash that is not the first key"
pass "STEP 3: the agent's calls carry the first key (hash $S1)"

echo "STEP 4: the switch: the key Secret changes in place; nothing else is touched"
uid1="$(K -n "$ns" get pod -l app.kubernetes.io/name=probe-agent -o jsonpath='{.items[0].metadata.uid}' 2>/dev/null || true)"
[ -n "$uid1" ] || uid1="$(K -n "$ns" get pods -o json | python3 -I -c 'import json,sys; print([p["metadata"]["uid"] for p in json.load(sys.stdin)["items"] if p["metadata"]["name"].startswith("probe-agent")][0])')"
t=$(now)
K -n "$ns" patch secret llm-client-credential --type merge -p "{\"stringData\":{\"apiKey\":\"$K2\"}}" >/dev/null
rolled=""; minready=9; samples=0; newready=""
: > "$work/samples"
while [ "$(python3 -c "print(1 if $(now) - $t < 240 else 0)")" = 1 ]; do
  snap="$(K -n "$ns" get pods -o json | python3 -I -c '
import json,sys
ps=[p for p in json.load(sys.stdin)["items"] if p["metadata"]["name"].startswith("probe-agent")]
ready=[p for p in ps if p["status"].get("phase")=="Running" and any(c.get("type")=="Ready" and c.get("status")=="True" for c in p["status"].get("conditions",[])) and not p["metadata"].get("deletionTimestamp")]
print(len(ready), " ".join(sorted(p["metadata"]["uid"] for p in ps)))')"
  r="${snap%% *}"; uids="${snap#* }"; samples=$((samples+1))
  [ "$r" -lt "$minready" ] && minready=$r
  echo "$(el $t) ready=$r" >> "$work/samples"
  case " $uids " in *" $uid1 "*) other="$(echo "$uids" | tr ' ' '\n' | grep -vc "^$uid1$" || true)";; *) other=1;; esac
  [ -z "$rolled" ] && [ "${other:-0}" -ge 1 ] && { rolled="$(el $t)"; echo "SWITCH a new agent pod appeared ${rolled}s after the Secret changed"; }
  if [ -n "$rolled" ] && [ "$r" -ge 1 ] && ! echo " $uids " | grep -q " $uid1 "; then newready="$(el $t)"; echo "SWITCH the old pod is gone and a new pod is ready ${newready}s after the Secret changed"; break; fi
  sleep 0.5
done
echo "SWITCH $samples samples every ~0.5s; the lowest number of ready agent pods at any sample: $minready"
[ -n "$rolled" ] || { echo "FINDING: kagent did NOT roll the agent pod within 240s of the key Secret changing"; K -n "$ns" get modelconfig default-model-config -o jsonpath='{.status}'; echo; die "no roll: the agent keeps the old key until something restarts it"; }
[ -n "$newready" ] || die "the roll did not complete within 240s"
echo "STEP 5: the new pod calls the model with the new key"
got=""; for i in $(seq 1 20); do invoke >/dev/null; if llm_auths | grep -q "$S2"; then got=1; break; fi; sleep 3; done
[ -n "$got" ] || die "the stand-in never saw the new key after the roll"
pass "STEP 5: after the roll the agent's calls carry the new key (hash $S2); lowest ready count during the roll: $minready"
echo "DONE"
