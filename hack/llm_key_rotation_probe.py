#!/usr/bin/env python3
"""Continuous probe for the LLM key rotation e2e (hack/kind-llm-key-rotation.sh). Keys are read from the cluster and only ever put in a header:
nothing derived from a key is printed.

Every tick (about 0.2 s) it sends one request to the gateway for each of three keys and records the status:
  held  the key in the host Secret the child is synced from (so: the key the child holds, or will hold within seconds)
  old   the key `held` was when the probe started
  new   the key in the next-key Secret, once it exists
Transport errors (status 0, a flaky port-forward) are retried at once and counted apart: only an answer from the gateway counts.
Usage: llm_key_rotation_probe.py KUBECONFIG CONTEXT TENANT_NS CLUSTER PORT OUTFILE   (stops on SIGTERM and writes the summary line to stderr)
"""
import base64, http.client, json, signal, subprocess, sys, time

kc, ctx, ns, cl, port, out = sys.argv[1:7]
stop = False
signal.signal(signal.SIGTERM, lambda *a: globals().__setitem__("stop", True))


def secret_key(name):
    r = subprocess.run(["kubectl", "--kubeconfig", kc, "--context", ctx, "-n", ns, "get", "secret", name, "-o", "jsonpath={.data.apiKey}"],
                       capture_output=True, text=True)
    return base64.b64decode(r.stdout).decode() if r.returncode == 0 and r.stdout else None


def status(key):
    for _ in range(3):
        try:
            c = http.client.HTTPConnection("127.0.0.1", int(port), timeout=5)
            c.request("POST", "/v1/chat/completions", body='{"model":"m","messages":[]}',
                      headers={"Host": "llm.test", "Content-Type": "application/json", "Authorization": "Bearer " + key})
            r = c.getresponse(); r.read(); c.close()
            return r.status
        except Exception:
            transport[0] += 1
            time.sleep(0.3)
    return 0


transport = [0]
old = secret_key(cl + "-llm-client")
assert old, "no host Secret to probe"
t0 = time.time()
n = 0
with open(out, "w") as f:
    while not stop:
        held = secret_key(cl + "-llm-client")
        new = secret_key(cl + "-llm-client-next")
        row = {"t": round(time.time() - t0, 3), "held": status(held) if held else None, "old": status(old), "new": status(new) if new else None}
        f.write(json.dumps(row) + "\n"); f.flush(); n += 1
print(json.dumps({"ticks": n, "transport_errors": transport[0]}), file=sys.stderr)
