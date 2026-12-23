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
    targets = [p for p in policies if p["metadata"].get("labels", {}).get("app.kubernetes.io/component") == "containment"]
    broad = [p for p in policies if p["metadata"]["name"].endswith("-tenant-isolation")]
    sibling = [p for p in policies if p["metadata"]["name"].endswith("-tenant-isolation-kagentapp")]
    if len(broad) != 1:
        errs.append(f"{len(broad)} every-pod policies, expected 1")
        return errs
    excluded = set()
    for e in broad[0]["spec"]["podSelector"].get("matchExpressions", []):
        if e["key"] == NAME and e["operator"] == "NotIn":
            excluded = set(e["values"])
    used = set()
    for s in inv["servers"]:
        want = [GATEWAY, CONTROLLER] if s["kind"] == "mcp" else [CONTROLLER]
        cover = []
        for i, p in enumerate(targets):
            sel = p["spec"]["podSelector"].get("matchLabels", {})
            if sel and all(s["podLabels"].get(k) == v for k, v in sel.items()):
                cover.append(i)
        if not cover:
            errs.append(f"{s['component']}: {s['service']} (pod labels {s['podLabels']}) is covered by no rule")
            continue
        ok = False
        for i in cover:
            p = targets[i]
            ports = [x["port"] for x in p["spec"]["ingress"][0].get("ports", [])] if p["spec"].get("ingress") else []
            c = callers(p)
            if ports == [s["port"]] and c is not None and sorted(map(sorted, map(dict.items, c))) == sorted(map(sorted, map(dict.items, want))):
                ok = True
                used.add(i)
        if not ok:
            errs.append(f"{s['component']}: the rule for {s['service']} is not (port {s['port']}, callers {'gateway and controller' if s['kind'] == 'mcp' else 'controller'})")
        if s["podLabels"][NAME] not in excluded:
            errs.append(f"{s['component']}: {s['service']} is not left out of the every-pod policy ({s['podLabels'][NAME]} is not in its exclusion)")
        if COMP in s["podLabels"] and sibling:
            ex = [e for e in sibling[0]["spec"]["podSelector"].get("matchExpressions", []) if e["key"] == COMP and e["operator"] == "NotIn"]
            if sibling[0]["spec"]["podSelector"].get("matchLabels", {}).get(NAME) == s["podLabels"][NAME] and not (ex and s["podLabels"][COMP] in ex[0]["values"]):
                errs.append(f"{s['component']}: the policy for the rest of {s['podLabels'][NAME]} selects {s['service']} too")
    named = {p["spec"]["podSelector"].get("matchLabels", {}).get(NAME) for p in targets}
    for n in sorted(excluded - named):
        errs.append(f"{n} is left out of the every-pod policy and no rule selects it: it would be open")
    for i, p in enumerate(targets):
        if i not in used:
            errs.append(f"the rule {p['metadata']['name']} matches no server of the inventory")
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

    tgt = [p for p in docs if p["metadata"].get("labels", {}).get("app.kubernetes.io/component") == "containment"]
    for s in inv["servers"]:
        sel = lambda p: p["spec"]["podSelector"].get("matchLabels", {})
        covering = [p for p in tgt if sel(p) and all(s["podLabels"].get(k) == v for k, v in sel(p).items())]
        must_fail(f"the rule for {s['service']} removed", inv, [p for p in docs if p not in covering])
        d2 = copy.deepcopy(docs)
        for p in d2:
            if p["metadata"]["name"].endswith("-tenant-isolation"):
                for e in p["spec"]["podSelector"]["matchExpressions"]:
                    e["values"] = [v for v in e["values"] if v != s["podLabels"][NAME]]
        must_fail(f"{s['podLabels'][NAME]} taken out of the every-pod policy's exclusion", inv, d2)
        d3 = copy.deepcopy(docs)
        for p in d3:
            if p in covering or any(p["metadata"]["name"] == c["metadata"]["name"] for c in covering):
                p["spec"]["ingress"][0]["ports"][0]["port"] += 1
        must_fail(f"the port of the rule for {s['service']} changed", inv, d3)
        d4 = copy.deepcopy(docs)
        for p in d4:
            if any(p["metadata"]["name"] == c["metadata"]["name"] for c in covering):
                p["spec"]["ingress"][0]["from"].append({"podSelector": {"matchLabels": {"app": "anything"}}})
        must_fail(f"one more caller on the rule for {s['service']}", inv, d4)
    d7 = copy.deepcopy(docs)
    for p in d7:
        if p["metadata"]["name"].endswith("-tenant-isolation"):
            p["spec"]["podSelector"]["matchExpressions"][0]["values"].append("planted-fourth-target")
    must_fail("a name added to the every-pod policy's exclusion without a rule of its own", inv, d7)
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
