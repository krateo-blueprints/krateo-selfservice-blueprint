#!/usr/bin/env python3
"""Every tool server and database of the assistants is covered by a rule, and the inventory is the pinned charts'.

usage: check-assistants-tool-servers.py <inventory.yaml> <rendered-network-policies.yaml> <installer-component-pins.yaml> [--self-test]

 1. The inventory (chart/ci/assistants-tool-servers.yaml, written by hack/gen-assistants-tool-servers.py from the charts the child
    installer pins) names the same components, at the same versions, as the child installer's pins: every MCP backend the pins carry
    is in it, and no version differs. A pin that moves fails here until the inventory is generated again.
 2. For every server of the inventory the rendered policies (assistants on) have
      - a policy whose selector is a subset of the server's pod labels, on the server's port, with exactly the callers the server
        may have (gateway and controller; for a database the controller alone), and
      - the server left out of the every-pod ingress policy (its name label in the NotIn list, and for a component of a chart that
        has other pods, the sibling policy that excludes that component).
    every target policy selects some server of the inventory, and every name the every-pod policy leaves out has a rule.
 3. Planted controls, each of which must make the check fail: for each server, the policy that covers it removed; its name taken out
    of the every-pod policy's exclusion; its port changed; one more caller added; a name added to the exclusion without a rule; and a server that no rule names added.
"""
import copy, sys
import yaml

GATEWAY = {"gateway.networking.k8s.io/gateway-name": "krateo-agent-gateway"}
CONTROLLER = {"app.kubernetes.io/name": "kagentapp", "app.kubernetes.io/component": "controller"}
NAME = "app.kubernetes.io/name"
COMP = "app.kubernetes.io/component"


def callers(policy):
    """The caller label sets of a target policy's single ingress rule (without the syncer's two labels), or None."""
    ing = policy["spec"].get("ingress", [])
    if len(ing) != 1:
        return None
    out = []
    for peer in ing[0].get("from", []):
        sel = peer.get("podSelector", {}).get("matchLabels")
        if sel is None or "namespaceSelector" in peer or "ipBlock" in peer:
            return None
        out.append({k: v for k, v in sel.items() if not k.startswith("vcluster.loft.sh/")})
    return out


SYNCER = {"vcluster.loft.sh/managed-by", "vcluster.loft.sh/namespace"}
PART_OF = "app.kubernetes.io/part-of"
MANAGED_BY = "app.kubernetes.io/managed-by"
AGENTS = {PART_OF: "kagent", MANAGED_BY: "kagent"}


def selects(sel, labels):
    """Kubernetes label-selector semantics: matchLabels and matchExpressions (In, NotIn, Exists, DoesNotExist) all hold.
    NotIn and DoesNotExist hold for a pod that does not have the label; In needs it."""
    for k, v in (sel.get("matchLabels") or {}).items():
        if labels.get(k) != v:
            return False
    for e in sel.get("matchExpressions") or []:
        k, op, vals = e["key"], e["operator"], e.get("values") or []
        if op == "In" and labels.get(k) not in vals:
            return False
        if op == "NotIn" and k in labels and labels[k] in vals:
            return False
        if op == "Exists" and k not in labels:
            return False
        if op == "DoesNotExist" and k in labels:
            return False
    return True


def allowed(policy):
    """What a policy's ingress lets in, as a comparable value: a sorted list of (sources, ports). The syncer labels are
    dropped from pod sources; any other kind of source (namespace, ipBlock) is kept whole."""
    out = []
    for rule in policy["spec"].get("ingress") or []:
        src = []
        for peer in rule.get("from") or [{"__all__": True}]:
            sel = peer.get("podSelector")
            if sel is not None and set(peer) == {"podSelector"} and not sel.get("matchExpressions"):
                src.append(("pods", tuple(sorted((k, v) for k, v in (sel.get("matchLabels") or {}).items() if k not in SYNCER))))
            else:
                src.append(("other", yaml.safe_dump(peer, sort_keys=True)))
        ports = tuple(sorted((x.get("protocol", "TCP"), x.get("port")) for x in rule.get("ports") or [{"__all__": True}]))
        out.append((tuple(sorted(src)), ports))
    return sorted(out)


def want_rule(kind, port):
    gw, ct = ("pods", tuple(sorted(GATEWAY.items()))), ("pods", tuple(sorted(CONTROLLER.items())))
    ag = ("pods", tuple(sorted(AGENTS.items())))
    if kind == "ui":
        return []
    src = {"mcp": [gw, ct], "database": [ct], "controller": [gw, ag], "agents": [ct, gw]}[kind]
    return [(tuple(sorted(src)), (("TCP", port),))]


def pod_universe(inv):
    """Every pod label set the rules are held to: the real ones of the inventory, with the labels a pod carries besides those the
    Service selects, and planted ones around the edges of each selector. kind None = an ordinary pod: ruled as the broad policy
    rules it."""
    pods = []
    for s in inv["servers"]:
        l = dict(s["podLabels"])
        l.setdefault("app.kubernetes.io/instance", "x")
        pods.append((f"{s['component']}/{s['service']}", l, s["kind"], s["port"]))
    n = "other"
    plant = {
        "no labels": {},
        "another name": {NAME: n},
        "part-of kagent only": {NAME: n, PART_OF: "kagent"},
        "part-of kagent, no name": {PART_OF: "kagent"},
        "managed-by kagent only": {NAME: n, MANAGED_BY: "kagent"},
        "managed-by kagent, part-of other": {NAME: n, PART_OF: "other", MANAGED_BY: "kagent"},
        "kagentapp without a component": {NAME: "kagentapp"},
        "kagentapp, another component": {NAME: "kagentapp", COMP: "other"},
        "kagentapp, another component, part-of kagent": {NAME: "kagentapp", COMP: "other", PART_OF: "kagent"},
        "kagentapp, another component, part-of and managed-by kagent": {NAME: "kagentapp", COMP: "other", **AGENTS},
        "component controller of another name": {NAME: n, COMP: "controller"},
        "component ui of another name": {NAME: n, COMP: "ui"},
        "component database of another name": {NAME: n, COMP: "database"},
        "another name, part-of and managed-by kagent": {NAME: n, **AGENTS},
    }
    for label, l in plant.items():
        kind = "agents" if l.get(PART_OF) == "kagent" and l.get(MANAGED_BY) == "kagent" else None
        pods.append((f"planted: {label}", l, kind, 8080))
    return pods


def check(inv, policies, pins):
    errs = []
    comps = inv["generatedFrom"]["components"]
    backends = {n for n, c in pins.items() if c.get("mcpBackend")}
    for n in sorted(backends - set(comps)):
        errs.append(f"the installer pins the MCP backend {n}, which the inventory does not list: generate it again")
    for n, v in sorted(comps.items()):
        if n not in pins:
            errs.append(f"the inventory lists {n}, which the installer does not pin")
        elif str(pins[n]["version"]) != str(v):
            errs.append(f"{n}: the installer pins {pins[n]['version']}, the inventory was generated from {v}: generate it again")
    ingress = [p for p in policies if "Ingress" in (p["spec"].get("policyTypes") or [])]
    broad = [p for p in ingress if p["metadata"]["name"].endswith("-tenant-isolation")]
    if len(broad) != 1:
        errs.append(f"{len(broad)} every-pod policies, expected 1")
        return errs
    ordinary = allowed(broad[0])
    known = {s["podLabels"][NAME] for s in inv["servers"] if NAME in s["podLabels"]}
    for e in broad[0]["spec"]["podSelector"].get("matchExpressions", []):
        if e["key"] == NAME:
            for n in e["values"]:
                if n not in known:
                    errs.append(f"{n} is left out of the every-pod policy and no server of the inventory has that name: it would be open")
    syncer = {k: "x" for k in SYNCER}
    for label, labels, kind, port in pod_universe(inv):
        pl = {**labels, **syncer}
        hit = [p for p in ingress if selects(p["spec"]["podSelector"], pl)]
        if not hit:
            errs.append(f"{label}: no ingress policy selects it, so it is open")
            continue
        if len(hit) > 1:
            errs.append(f"{label}: {len(hit)} ingress policies select it ({', '.join(p['metadata']['name'] for p in hit)}); policies add up")
            continue
        got = allowed(hit[0])
        want = ordinary if kind is None else want_rule(kind, port)
        if got != want:
            errs.append(f"{label}: {hit[0]['metadata']['name']} lets in {got}, expected {want}")
    for p in ingress:
        if p["metadata"].get("labels", {}).get("app.kubernetes.io/component") != "containment":
            continue
        if not any(selects(p["spec"]["podSelector"], {**l, **syncer}) for _, l, k, _ in pod_universe(inv) if k is not None):
            errs.append(f"the rule {p['metadata']['name']} selects no server of the inventory")
    return errs


def main():
    inv = yaml.safe_load(open(sys.argv[1]))
    docs = [d for d in yaml.safe_load_all(open(sys.argv[2])) if d and d.get("kind") == "NetworkPolicy"]
    pins = {c["name"]: c for c in yaml.safe_load(open(sys.argv[3]))["components"]}
    errs = check(inv, docs, pins)
    for e in errs:
        print("FAIL", e)
    if errs:
        sys.exit(1)
    print(f"ok: {len(inv['servers'])} servers covered, {len(inv['generatedFrom']['components'])} components at the installer's pins")
    # planted controls
    bad = 0

    def must_fail(label, i2, d2):
        nonlocal bad
        if check(i2, d2, pins):
            print(f"ok (control fails as it must): {label}")
        else:
            print(f"FAIL planted control did not fail: {label}")
            bad += 1

    syncer = {k: "x" for k in SYNCER}
    tgt = [p for p in docs if p["metadata"].get("labels", {}).get("app.kubernetes.io/component") == "containment"]
    for s in inv["servers"]:
        pl = {**s["podLabels"], **syncer}
        covering = [p["metadata"]["name"] for p in tgt if selects(p["spec"]["podSelector"], pl)]
        must_fail(f"the rule for {s['service']} removed", inv, [p for p in docs if p["metadata"]["name"] not in covering])
        if s["kind"] == "agents":
            continue
        d2 = copy.deepcopy(docs)
        for p in d2:
            if p["metadata"]["name"].endswith("-tenant-isolation"):
                for e in p["spec"]["podSelector"]["matchExpressions"]:
                    if e["key"] == NAME:
                        e["values"] = [v for v in e["values"] if v != s["podLabels"][NAME]]
        if s["kind"] in ("mcp",):
            must_fail(f"{s['podLabels'][NAME]} taken out of the every-pod policy's exclusion", inv, d2)
        if s["kind"] != "ui":
            d3 = copy.deepcopy(docs)
            for p in d3:
                if p["metadata"]["name"] in covering:
                    p["spec"]["ingress"][0]["ports"][0]["port"] += 1
            must_fail(f"the port of the rule for {s['service']} changed", inv, d3)
        d4 = copy.deepcopy(docs)
        for p in d4:
            if p["metadata"]["name"] in covering:
                if p["spec"].get("ingress"):
                    p["spec"]["ingress"][0]["from"].append({"podSelector": {"matchLabels": {"app": "anything"}}})
                else:
                    p["spec"]["ingress"] = [{"from": [{"podSelector": {"matchLabels": {"app": "anything"}}}]}]
        must_fail(f"one more caller on the rule for {s['service']}", inv, d4)
    for s in inv["servers"]:
        if s["kind"] not in ("controller", "agents", "database"):
            continue
        pl = {**s["podLabels"], **syncer}
        covering = [p["metadata"]["name"] for p in tgt if selects(p["spec"]["podSelector"], pl)]
        d5 = copy.deepcopy(docs)
        for p in d5:
            if p["metadata"]["name"] in covering:
                p["spec"]["ingress"][0]["from"].pop()
        must_fail(f"one caller less on the rule for {s['service']}", inv, d5)
    # the broad policies: each one removed, or widened to select what another rule selects
    for p in docs:
        n = p["metadata"]["name"]
        if "Ingress" in (p["spec"].get("policyTypes") or []) and "-tenant-isolation" in n and p["metadata"].get("labels", {}).get("app.kubernetes.io/component") != "containment":
            must_fail(f"the policy {n} removed", inv, [q for q in docs if q["metadata"]["name"] != n])
            d6 = copy.deepcopy(docs)
            for q in d6:
                if q["metadata"]["name"] == n:
                    q["spec"]["podSelector"] = {}
            if not n.endswith("-tenant-isolation"):
                must_fail(f"the policy {n} widened to every pod", inv, d6)
    d7 = copy.deepcopy(docs)
    for p in d7:
        if p["metadata"]["name"].endswith("-tenant-isolation"):
            for e in p["spec"]["podSelector"]["matchExpressions"]:
                if e["key"] == NAME:
                    e["values"].append("planted-fourth-target")
    must_fail("a name added to the every-pod policy's exclusion without a rule of its own", inv, d7)
    d9 = copy.deepcopy(docs)
    for p in d9:
        if p["metadata"]["name"].endswith("-tenant-isolation"):
            p["spec"]["podSelector"]["matchExpressions"] = [e for e in p["spec"]["podSelector"]["matchExpressions"] if e["key"] != PART_OF]
    must_fail("the every-pod policy no longer leaves out the pods that carry the part-of label", inv, d9)
    i5 = copy.deepcopy(inv)
    i5["servers"].append({"component": "kagent", "kind": "mcp", "service": "planted", "port": 9999, "podLabels": {NAME: "planted-tool-server"}})
    must_fail("a tool server that no rule names", i5, docs)
    i6 = copy.deepcopy(inv)
    i6["generatedFrom"]["components"]["kagent"] = "0.0.0"
    must_fail("a component pin that moved", i6, docs)
    pins2 = dict(pins)
    pins2["planted-mcp-server"] = {"name": "planted-mcp-server", "version": "1.0.0", "mcpBackend": True}
    if check(inv, docs, pins2):
        print("ok (control fails as it must): a new MCP backend in the installer pins")
    else:
        print("FAIL planted control did not fail: a new MCP backend in the installer pins")
        bad += 1
    sys.exit(1 if bad else 0)


main()
