#!/usr/bin/env python3
"""Compare the CRD core-provider generated for this chart with chart/values.schema.json.

Fails on anything the schema states that the generated CRD does not carry, and on a default the API server would
apply under a property a CEL rule forbids (defaulting runs before CEL, so that default refuses every CR).

  1. every property in the schema exists in the CRD at the same path (nothing pruned);
  2. every x-kubernetes-validations rule (rule text and message) is on the same node;
  3. every anyOf/oneOf/allOf/not is still there (a junctor with a typed branch is dropped by the generator);
  4. enum, required, bounds, pattern and size limits are carried;
  5. no `default` at or under a property forbidden by a `!has(self.X)` rule, and no ancestor default that carries it;
  6. the generator's own warnings: ConstraintDropped, StructureLoosened and AcceptanceNarrowed fail (the others only
     describe what it added).

Usage: check-generated-crd.py SCHEMA.json CRD.yaml [WARNINGS.txt]    (exit 1 on any finding)
"""
import json, re, sys
import yaml

FORBID = re.compile(r"^\s*!has\(self\.([A-Za-z_][A-Za-z0-9_]*)\)\s*$")
CARRIED = ("enum", "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "minLength", "maxLength", "pattern",
           "minItems", "maxItems", "uniqueItems", "minProperties", "maxProperties", "multipleOf")
JUNCTORS = ("anyOf", "oneOf", "allOf", "not")
FATAL_WARNINGS = ("ConstraintDropped", "StructureLoosened", "AcceptanceNarrowed")


def crd_spec(crd):
    v = crd["spec"]["versions"][0]
    return v["schema"]["openAPIV3Schema"]["properties"]["spec"]


def compare(s, c, where, out):
    if not isinstance(s, dict):
        return
    if not isinstance(c, dict):
        out.append(f"{where}: missing in the generated CRD")
        return
    have = {(r.get("rule"), r.get("message")) for r in c.get("x-kubernetes-validations", []) or []}
    for r in s.get("x-kubernetes-validations", []) or []:
        if (r.get("rule"), r.get("message")) not in have:
            out.append(f"{where}: validation dropped: {r.get('rule')}")
    for j in JUNCTORS:
        if s.get(j) and not c.get(j):
            out.append(f"{where}: '{j}' dropped (a junctor branch with type/properties/items is not structural)")
    for k in CARRIED:
        if k in s and k != "enum" and c.get(k) != s[k]:
            out.append(f"{where}: {k} {s[k]!r} not carried (CRD has {c.get(k)!r})")
    if "enum" in s and sorted(map(repr, s["enum"])) != sorted(map(repr, c.get("enum", []))):
        out.append(f"{where}: enum {s['enum']!r} not carried (CRD has {c.get('enum')!r})")
    if s.get("required") and not set(s["required"]) <= set(c.get("required", [])):
        out.append(f"{where}: required {s['required']!r} not carried (CRD has {c.get('required')!r})")
    cp = c.get("properties", {}) or {}
    for name, sub in (s.get("properties") or {}).items():
        if name not in cp:
            out.append(f"{where}/{name}: property pruned from the CRD")
        else:
            compare(sub, cp[name], f"{where}/{name}", out)
    for k in ("items", "additionalProperties"):
        if isinstance(s.get(k), dict) and k in c:
            compare(s[k], c[k], f"{where}/{k}", out)
        elif isinstance(s.get(k), dict) and (s[k].get("properties") or s[k].get("x-kubernetes-validations")):
            out.append(f"{where}/{k}: dropped from the CRD")


def forbidden_paths(node, path, acc):
    for r in node.get("x-kubernetes-validations", []) or []:
        m = FORBID.match(r.get("rule", ""))
        if m:
            acc.append(path + [m.group(1)])
    for name, sub in (node.get("properties") or {}).items():
        if isinstance(sub, dict):
            forbidden_paths(sub, path + [name], acc)
    return acc


def defaults_under(node, where):
    if "default" in node:
        yield where
    for name, sub in (node.get("properties") or {}).items():
        yield from defaults_under(sub, f"{where}/{name}")
    for k in ("items", "additionalProperties"):
        if isinstance(node.get(k), dict):
            yield from defaults_under(node[k], f"{where}/{k}")


def carries(value, path):
    for k in path:
        if not isinstance(value, dict) or k not in value:
            return False
        value = value[k]
    return True


def default_findings(spec, forbidden, out):
    for path in forbidden:
        node, chain, ok = spec, [], True
        for k in path:
            chain.append((k, node))
            node = (node.get("properties") or {}).get(k)
            if node is None:
                ok = False
                break
        where = "/".join(path)
        for d in ([] if not ok else defaults_under(node, where)):
            out.append(f"{d}: the CRD defaults a property that a CEL rule forbids ({where}); "
                       "defaulting runs before CEL, so every CR is refused")
        # An ancestor default (root included) whose value already carries the forbidden path.
        anc = [(spec, [])] + [(n, path[:i]) for i, (_, n) in enumerate(chain[1:], start=1)]
        for n, prefix in anc:
            rest = path[len(prefix):]
            if "default" in n and carries(n["default"], rest):
                out.append(f"{'/'.join(prefix) or '<root>'}: its default carries {where}, which a CEL rule forbids")


def main():
    schema = json.load(open(sys.argv[1]))
    crd = yaml.safe_load(open(sys.argv[2]))
    spec = crd_spec(crd)
    out = []
    compare(schema, spec, "spec", out)
    default_findings(spec, forbidden_paths(schema, [], []), out)
    if len(sys.argv) > 3:
        for line in open(sys.argv[3]):
            if any(line.startswith(f"crdgen {k}:") for k in FATAL_WARNINGS):
                out.append("generator warning: " + line.strip())
    if out:
        print(f"{len(out)} finding(s) in the generated CRD:")
        for f in out:
            print("  " + f)
        sys.exit(1)
    n = len(forbidden_paths(schema, [], []))
    print(f"generated CRD carries the schema: no property or rule dropped, no default under any of {n} forbidden properties")


main()
