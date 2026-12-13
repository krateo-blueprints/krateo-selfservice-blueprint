#!/usr/bin/env python3
"""Static checks on chart/values.schema.json for what core-provider compiles into the CRD.

1. A property X forbidden by a CEL rule `!has(self.X)` must not be defaulted anywhere that can materialise it. The API
   server applies structural defaults BEFORE CEL, so a default makes the rule refuse every write. Flagged: a `default`
   on X, on any node under X (the generator gives a parent with defaulted children a default of its own, which creates
   X), and on the rule's node or any ancestor whose default value carries the path to X.
2. type/properties/items/additionalProperties inside an anyOf/oneOf/allOf/not branch: not structural; the generator
   drops the whole junctor and the platform reports SchemaFullyEnforced=False.

Usage: check-schema-crd-safe.py SCHEMA.json   (exit 1 on any finding)
"""
import json, re, sys

BRANCH_FORBIDDEN = ("type", "properties", "items", "additionalProperties")
RULE = re.compile(r"^\s*!has\(self\.([A-Za-z_][A-Za-z0-9_]*)\)\s*$")


def children(node):
    """(path-segment, child) for every subschema reachable through structure."""
    for k, v in (node.get("properties") or {}).items():
        if isinstance(v, dict):
            yield f"properties/{k}", v
    for k in ("items", "additionalProperties"):
        if isinstance(node.get(k), dict):
            yield k, node[k]


def defaults_under(node, where):
    if "default" in node:
        yield where
    for seg, c in children(node):
        yield from defaults_under(c, f"{where}/{seg}")


def contains_path(value, path):
    for k in path:
        if not isinstance(value, dict) or k not in value:
            return False
        value = value[k]
    return True


def scan_branch(b, where, out):
    if not isinstance(b, dict):
        return
    for k in BRANCH_FORBIDDEN:
        if k in b:
            out.append(f"{where}: '{k}' inside a junctor branch (not structural; the union is dropped)")
    for j in ("anyOf", "oneOf", "allOf"):
        for i, c in enumerate(b.get(j) or []):
            scan_branch(c, f"{where}/{j}/{i}", out)
    if isinstance(b.get("not"), dict):
        scan_branch(b["not"], f"{where}/not", out)


def walk(node, where, chain, out):
    """chain: [(segment, node)] from the root's child down to the parent of node."""
    if not isinstance(node, dict):
        return
    for j in ("anyOf", "oneOf", "allOf"):
        for i, b in enumerate(node.get(j) or []):
            scan_branch(b, f"{where or '/'}{j}/{i}", out)
    if isinstance(node.get("not"), dict):
        scan_branch(node["not"], f"{where or '/'}not", out)
    here = chain + [(where, node)]
    for rule in node.get("x-kubernetes-validations") or []:
        m = RULE.match(rule.get("rule", ""))
        if not m:
            continue
        x = m.group(1)
        child = (node.get("properties") or {}).get(x)
        if isinstance(child, dict):
            for d in defaults_under(child, f"{where}/properties/{x}"):
                out.append(f"{d}: default at or under `{x}`, which `!has(self.{x})` forbids")
        segs = [w.rsplit("/", 1)[-1] for w, _ in here[1:]]
        for i, (w, n) in enumerate(here):
            if "default" in n and contains_path(n["default"], segs[i:] + [x]):
                out.append(f"{w or '/'}: default value carries `{'.'.join(segs[i:] + [x])}`, forbidden by `!has(self.{x})` on {where or '/'}")
    for seg, c in children(node):
        walk(c, f"{where}/{seg}", here, out)


def check(schema):
    out = []
    walk(schema, "", [], out)
    return out


if __name__ == "__main__":
    found = check(json.load(open(sys.argv[1])))
    for f in found:
        print("FAIL", f)
    print(f"{len(found)} finding(s)")
    sys.exit(1 if found else 0)
