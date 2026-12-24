#!/usr/bin/env python3
"""Two clients write the same record at the same moment: one approves a digest, the other rejects it.

usage: kind-race.py <kubeconfig> <context> <namespace> <rounds> <digest>

Run by hack/kind-race.sh against a throw-away kind cluster that has the real Kyverno and the record guard. Both writers are
released together on two connections that are already open (a barrier), each acting as a person (Impersonate-User and
Impersonate-Group headers; the connection's own client certificate is that of the throw-away cluster). Four write shapes:

  patch      merge patch of the keys, no resourceVersion
  patch-rv   the same with metadata.resourceVersion of the state both writers read
  put        full replace built from the state both writers read, no resourceVersion
  put-rv     the same with that resourceVersion

Per round: never both approved.digest and rejected.digest for the same digest at the end, and never two accepted writes. A
loser must be refused (403/422, the guard) or conflicted (409). Then in each shape, sequentially, both orders with the second
writer holding the stale read. Prints what refused each loser, so the run shows which rule or which conflict did it.
"""
import base64, collections, random, http.client, json, os, ssl, subprocess, sys, tempfile, threading, time

kc, ctx_name, ns, rounds, D = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), sys.argv[5]
cfg = json.loads(subprocess.check_output(["kubectl", "--kubeconfig", kc, "--context", ctx_name, "config", "view", "--raw", "--minify", "-o", "json"]))
cl, us = cfg["clusters"][0]["cluster"], cfg["users"][0]["user"]
host, port = cl["server"].split("//")[1].split(":")
tmp = tempfile.mkdtemp()
os.chmod(tmp, 0o700)
files = {}
for k, v in (("ca", cl["certificate-authority-data"]), ("crt", us["client-certificate-data"]), ("key", us["client-key-data"])):
    files[k] = os.path.join(tmp, k)
    with open(files[k], "wb") as f:
        f.write(base64.b64decode(v))
sslctx = ssl.create_default_context(cafile=files["ca"])
sslctx.load_cert_chain(files["crt"], files["key"])
for p in files.values():
    os.remove(p)
os.rmdir(tmp)

APPROVER = ("admin-b", ["admins", "krateo:loa:2", "system:authenticated"])
REJECTER = ("admin-c", ["admins", "krateo:loa:2", "system:authenticated"])


def conn():
    c = http.client.HTTPSConnection(host, int(port), context=sslctx, timeout=120)
    c.connect()
    return c


def call(c, method, path, body, who=None, ctype="application/json"):
    c.putrequest(method, path)
    c.putheader("Accept", "application/json")
    c.putheader("Content-Type", ctype)
    if who:
        c.putheader("Impersonate-User", who[0])
        for g in who[1]:
            c.putheader("Impersonate-Group", g)
    data = json.dumps(body).encode() if body is not None else b""
    c.putheader("Content-Length", str(len(data)))
    c.endheaders(data)
    r = c.getresponse()
    raw = r.read()
    try:
        j = json.loads(raw)
    except Exception:
        j = {"message": raw[:200].decode("utf8", "replace")}
    return r.status, j


def cm_path(name):
    return "/api/v1/namespaces/%s/configmaps/blueprint-record-%s" % (ns, name)


def read(name):
    c = conn()
    st, j = call(c, "GET", cm_path(name), None)
    c.close()
    assert st == 200, (name, st, j)
    return j


def changes():
    a = {"approved.by": APPROVER[0], "approved.at": "2026-12-10T10:00:00Z", "approved.version": "1.2.0", "approved.digest": D}
    r = {"rejected.by": REJECTER[0], "rejected.at": "2026-12-10T10:00:00Z", "rejected.version": "1.2.0", "rejected.digest": D,
         "rejected.reason": "The chart runs a privileged pod."}
    return a, r


def request(mode, name, base, chg):
    rv = base["metadata"]["resourceVersion"]
    if mode.startswith("patch"):
        body = {"data": chg}
        if mode == "patch-rv":
            body["metadata"] = {"resourceVersion": rv}
        return "PATCH", cm_path(name), body, "application/merge-patch+json"
    meta = {"name": "blueprint-record-" + name, "namespace": ns}
    if mode == "put-rv":
        meta["resourceVersion"] = rv
    data = dict(base.get("data", {}))
    data.update(chg)
    return "PUT", cm_path(name), {"apiVersion": "v1", "kind": "ConfigMap", "metadata": meta, "data": data}, "application/json"


def short(st, j):
    if st in (200, 201):
        return "accepted"
    m = (j.get("message") or "").replace("\n", " ")
    m = m.split("\u0001")[-1]
    if " failed: " in m:
        m = m.split(" failed: ", 1)[1]
    return "%d %s" % (st, m[:130])


def final_ok(name):
    d = read(name).get("data", {})
    both = d.get("approved.digest") == D and d.get("rejected.digest") == D
    return (not both), d


bad = 0
total = collections.OrderedDict()
for mode in ("patch", "patch-rv", "put", "put-rv"):
    tally = collections.Counter()
    refusals = collections.Counter()
    overlap = 0
    for i in range(rounds):
        name = "%s%d" % (mode.replace("-", ""), i)
        base = read(name)
        a, r = changes()
        reqs = {"A": request(mode, name, base, a), "R": request(mode, name, base, r)}
        who = {"A": APPROVER, "R": REJECTER}
        conns = {k: conn() for k in reqs}
        bar = threading.Barrier(2)
        out = {}
        # the approval is slower to admit than the rejection (it reads the test result), so by itself the rejection always arrives first:
        # one of the two, chosen at random, is held back by up to 120 ms, so that either can arrive first
        late = random.choice("AR")
        delay = {late: random.uniform(0, 0.12)}

        def go(k):
            m, p, b, ct = reqs[k]
            bar.wait()
            time.sleep(delay.get(k, 0))
            t0 = time.monotonic()
            st, j = call(conns[k], m, p, b, who[k], ct)
            out[k] = (st, j, t0, time.monotonic())

        ts = [threading.Thread(target=go, args=(k,)) for k in reqs]
        [t.start() for t in ts]
        [t.join() for t in ts]
        [c.close() for c in conns.values()]
        if max(out["A"][2], out["R"][2]) < min(out["A"][3], out["R"][3]):
            overlap += 1
        acc = [k for k in out if out[k][0] in (200, 201)]
        ok, d = final_ok(name)
        if len(acc) == 2 or not ok:
            bad += 1
            print("VIOLATION %s %s: statuses %s final approved=%s rejected=%s" % (mode, name, {k: out[k][0] for k in out}, d.get("approved.digest", "-"), d.get("rejected.digest", "-")))
        for k in out:
            if out[k][0] not in (200, 201, 400, 403, 409, 422):
                bad += 1
                print("UNEXPECTED %s %s %s: %s" % (mode, name, k, short(out[k][0], out[k][1])))
        tally["approve won" if acc == ["A"] else "reject won" if acc == ["R"] else "neither" if not acc else "both"] += 1
        for k in out:
            if k not in acc:
                refusals[("approve" if k == "A" else "reject") + " lost: " + short(out[k][0], out[k][1])] += 1
    print("== %s: %d rounds, %d truly overlapping in time; %s" % (mode, rounds, overlap, dict(tally)))
    for k, v in sorted(refusals.items()):
        print("     %3d x %s" % (v, k))
    total[mode] = (overlap, dict(tally))

# Sequential, both orders, the second writer holding the stale read.
print("== sequential, second writer holds the stale read")
for mode in ("patch", "patch-rv", "put", "put-rv"):
    for order in ("AR", "RA"):
        name = "sq%s%s" % (mode.replace("-", ""), order.lower())
        base = read(name)
        a, r = changes()
        reqs = {"A": request(mode, name, base, a), "R": request(mode, name, base, r)}
        who = {"A": APPROVER, "R": REJECTER}
        res = []
        for k in order:
            m, p, b, ct = reqs[k]
            c = conn()
            st, j = call(c, m, p, b, who[k], ct)
            c.close()
            res.append((k, st, j))
        ok, d = final_ok(name)
        second = res[1]
        refused = second[1] in (400, 403, 409, 422)
        if not ok or not refused or res[0][1] not in (200, 201):
            bad += 1
            print("VIOLATION sequential %s %s: %s final approved=%s rejected=%s" % (mode, order, [(k, s) for k, s, _ in res], d.get("approved.digest", "-"), d.get("rejected.digest", "-")))
        print("     %-9s %s: first %s ok, second refused by: %s" % (mode, order, "approve" if order[0] == "A" else "reject", short(second[1], second[2])))

print("race result: %d violations" % bad)
sys.exit(1 if bad else 0)
