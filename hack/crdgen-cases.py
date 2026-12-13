#!/usr/bin/env python3
"""Write the custom resources hack/crdgen-live.sh sends to a kube-apiserver that serves the CRD core-provider generated.

Every case comes from chart/values.schema.json, so a rule or key added to it is covered with no edit here:
  refuse  one CR per `!has(self.X)` rule, at any depth, setting X; the API server must refuse it with that rule's message
  refuse  one CR missing each key an `oldSelf.hasValue() || has(self.K)` rule requires on create
  accept  a CR with only the required keys (no childKrateo)
  accept  a CR setting `childKrateo.agents.enabled: false` and a minimal `childKrateo.serviceDesk`
  accept  one CR per tenant-choosable leaf (every scalar or scalar-list property not at or under a forbidden one)
  accept  one CR setting all of those leaves at once
  accept  every SelfServiceKrateo in examples/ (what the docs tell a tenant to apply)

Usage: crdgen-cases.py SCHEMA.json CRD.yaml OUTDIR [EXAMPLE.yaml ...]
Writes OUTDIR/cases.tsv (kind, file, label, message) and the CR files.
"""
import copy, json, os, re, sys
import yaml

FORBID = re.compile(r"^\s*!has\(self\.([A-Za-z_][A-Za-z0-9_]*)\)\s*$")
CREATE = re.compile(r"^\s*oldSelf\.hasValue\(\)\s*\|\|\s*has\(self\.([A-Za-z_][A-Za-z0-9_]*)\)\s*$")
# Tried in order against a property's pattern; the first that matches is the sample.
STRINGS = ["probe", "probe-", "probe.probe", "probe1", "10.0.0.0/8", "https://probe.invalid", "1m", "1Mi", "v1-2-3",
           "probe:1", "probe-probe:1", "0"]


def sample(node):
    """A valid value for a leaf, or None when none can be derived."""
    if "enum" in node:
        return node["enum"][0]
    t = node.get("type")
    if t == "boolean":
        return True
    if t in ("integer", "number"):
        return max(node.get("minimum", 1), 1)
    if t == "string":
        for c in STRINGS:
            if node.get("minLength", 0) <= len(c) <= node.get("maxLength", 10**6) and (
                    "pattern" not in node or re.search(node["pattern"], c)):
                return c
        return None
    if t == "array":
        it = node.get("items")
        if not isinstance(it, dict) or it.get("type") in ("object", "array", None):
            return None
        v = sample(it)
        return None if v is None else [v] * max(node.get("minItems", 1), 1)
    return None


def put(d, path, value):
    for k in path[:-1]:
        d = d.setdefault(k, {})
    d[path[-1]] = value


def at(node, path):
    for k in path:
        node = (node.get("properties") or {}).get(k)
        if node is None:
            return None
    return node


def walk(node, path, forbidden, creates, leaves):
    for r in node.get("x-kubernetes-validations", []) or []:
        m = FORBID.match(r.get("rule", ""))
        if m:
            forbidden.append((path + [m.group(1)], r["message"]))
        m = CREATE.match(r.get("rule", ""))
        if m:
            creates.append((path + [m.group(1)], r["message"]))
    for name, sub in (node.get("properties") or {}).items():
        if isinstance(sub, dict):
            walk(sub, path + [name], forbidden, creates, leaves)
            if sub.get("type") != "object":
                leaves.append(path + [name])


def main():
    schema = json.load(open(sys.argv[1]))
    crd = yaml.safe_load(open(sys.argv[2]))
    out = sys.argv[3]
    os.makedirs(out, exist_ok=True)
    v = next(x for x in crd["spec"]["versions"] if x.get("served", True))
    api, kind = f"{crd['spec']['group']}/{v['name']}", crd["spec"]["names"]["kind"]

    forbidden, creates, leaves = [], [], []
    walk(schema, [], forbidden, creates, leaves)
    fpaths = [p for p, _ in forbidden]

    base = {}
    for k in schema.get("required", []):
        put(base, [k], sample(schema["properties"][k]) or "probe")
    for p, _ in creates:
        put(base, p, sample(at(schema, p)))
    root_create = {tuple(p) for p, _ in creates}

    cases = []

    def cr(name, spec):
        return {"apiVersion": api, "kind": kind, "metadata": {"name": name, "namespace": "default"}, "spec": spec}

    def emit(kind_, label, spec, message=""):
        fn = f"case-{len(cases):03d}.json"
        json.dump(cr(f"case-{len(cases):03d}", spec), open(os.path.join(out, fn), "w"))
        cases.append((kind_, fn, label, message))

    emit("accept", "required keys only, no childKrateo", copy.deepcopy(base))

    s = copy.deepcopy(base)
    put(s, ["childKrateo", "agents", "enabled"], False)
    put(s, ["childKrateo", "serviceDesk", "enabled"], True)
    emit("accept", "childKrateo.agents.enabled=false + minimal serviceDesk", s)

    for p, msg in creates:
        s = copy.deepcopy(base)
        d = s
        for k in p[:-1]:
            d = d[k]
        del d[p[-1]]
        emit("refuse", f"{'.'.join(p)} missing on create", s, msg)

    for p, msg in forbidden:
        node = at(schema, p)
        val = sample(node) if node and node.get("type") != "object" else {}
        if val is None:
            val = "probe"
        s = copy.deepcopy(base)
        put(s, p, val)
        emit("refuse", f"platform-owned {'.'.join(p)}", s, msg)

    every, skipped = copy.deepcopy(base), []
    for p in leaves:
        if tuple(p) in root_create or any(p[:len(f)] == f for f in fpaths):
            continue
        val = sample(at(schema, p))
        if val is None:
            skipped.append(".".join(p))
            continue
        s = copy.deepcopy(base)
        put(s, p, val)
        emit("accept", f"tenant-choosable {'.'.join(p)}", s)
        put(every, p, val)
    emit("accept", "every tenant-choosable leaf at once", every)

    for ex in sys.argv[4:]:
        for doc in yaml.safe_load_all(open(ex)):
            if isinstance(doc, dict) and str(doc.get("kind", "")).lower() == kind.lower():
                emit("accept", f"example {ex}", doc["spec"])

    with open(os.path.join(out, "cases.tsv"), "w") as f:
        for c in cases:
            f.write("\t".join(c) + "\n")
    n = {k: sum(1 for c in cases if c[0] == k) for k in ("accept", "refuse")}
    print(f"{n['refuse']} refusal cases ({len(forbidden)} platform-owned keys, {len(creates)} required on create), "
          f"{n['accept']} admission cases; leaves with no derivable sample (skipped): {skipped or 'none'}")
    if not forbidden:
        sys.exit("no `!has(self.X)` rule found in the schema: the refusal cases would be vacuous")


main()
