#!/usr/bin/env python3
"""Platform-component charts must accept an empty composition spec.

A chart installed as a platform component gets `global` injected and its composition CR can be
entirely empty; the CRD is generated from values.schema.json. A root `required` makes that empty CR
invalid (even when values.yaml has a default), and a closed root without `global` refuses the
injected values. Every top-level chart directory is checked, except `chart/` and `tenant/` (catalogue
blueprints, whose form fields are legitimately required) and the `fixture-*` test fixtures.

A third rule applies to EVERY chart, `chart/` included (fixtures excepted): the CRD generated from the schema is
structural, so a field that is a string in one branch and an array in another cannot be expressed and loses all its
validation. A `oneOf`/`anyOf` whose branches carry different `type`s, and an array-valued `type`, are refused. A
same-type `oneOf` (enum variants) is fine, as is `not` over enum/const/pattern.

Usage: check-platform-chart-schemas.py [ROOT]      (default: the repository root)
       check-platform-chart-schemas.py --self-test
"""
import json, pathlib, sys, tempfile

EXCLUDED = {"chart", "tenant"}


def structural(node, path, out, f):
    """Constructs a structural CRD cannot enforce: divergent-type oneOf/anyOf, array-valued type."""
    if isinstance(node, dict):
        if isinstance(node.get("type"), list):
            out.append(f"{f}: {path or '/'}: `type` is an array {node['type']}; a structural CRD takes one type, so the field loses its validation")
        for k in ("oneOf", "anyOf"):
            branches = node.get(k)
            if isinstance(branches, list):
                types = {json.dumps(b.get("type")) for b in branches if isinstance(b, dict) and "type" in b}
                if len(types) > 1:
                    out.append(f"{f}: {path or '/'}: {k} branches have divergent types {sorted(types)}; a structural CRD cannot express it, so the field loses its validation. Give the field one shape")
        for k, v in node.items():
            structural(v, f"{path}/{k}", out, f)
    elif isinstance(node, list):
        for i, v in enumerate(node):
            structural(v, f"{path}/{i}", out, f)


def problems(root):
    out = []
    for d in sorted(pathlib.Path(root).iterdir()):
        if not d.is_dir() or d.name.startswith("fixture-"):
            continue
        if not (d / "Chart.yaml").is_file():
            continue
        f = d / "values.schema.json"
        if not f.is_file():
            continue
        s = json.loads(f.read_text())
        structural(s, "", out, f)
        if d.name in EXCLUDED:
            continue
        if "required" in s:
            out.append(f"{f}: root `required` {s['required']} makes an empty composition spec invalid; drop it and give each property a schema `default`")
        if s.get("additionalProperties") is False and "global" not in s.get("properties", {}):
            out.append(f"{f}: closed root schema does not declare `global`, which is injected at install")
    return out


def self_test():
    def mk(tmp, name, schema):
        d = pathlib.Path(tmp) / name
        d.mkdir()
        (d / "Chart.yaml").write_text("apiVersion: v2\nname: %s\nversion: 0.0.0\n" % name)
        (d / "values.schema.json").write_text(json.dumps(schema))
    cases = {
        "root-required": ({"type": "object", "required": ["a"], "properties": {"global": {"type": "object"}, "a": {"type": "string"}}}, False),
        "no-global": ({"type": "object", "additionalProperties": False, "properties": {"a": {"type": "string"}}}, False),
        "divergent-oneof": ({"type": "object", "properties": {"global": {"type": "object"}, "a": {"oneOf": [{"type": "string"}, {"type": "array", "items": {"type": "string"}}]}}}, False),
        "divergent-anyof": ({"type": "object", "properties": {"global": {"type": "object"}, "a": {"anyOf": [{"type": "string"}, {"type": "integer"}]}}}, False),
        "array-type": ({"type": "object", "properties": {"global": {"type": "object"}, "a": {"type": ["string", "null"]}}}, False),
        "same-type-oneof": ({"type": "object", "properties": {"global": {"type": "object"}, "a": {"oneOf": [{"type": "string", "enum": ["x"]}, {"type": "string", "enum": ["y"]}]}, "b": {"type": "string", "not": {"enum": ["z"]}}}}, True),
        "clean": ({"type": "object", "additionalProperties": False, "properties": {"global": {"type": "object"}, "a": {"type": "string", "default": "x"}}}, True),
    }
    ok = True
    for name, (schema, want_pass) in cases.items():
        with tempfile.TemporaryDirectory() as tmp:
            mk(tmp, name, schema)
            got = not problems(tmp)
            print(f"self-test {name}: {'PASS' if got else 'FAIL'} (expected {'PASS' if want_pass else 'FAIL'})")
            ok &= got == want_pass
    # chart/ is exempt from the platform rules but not from the structural-schema rule; fixtures are exempt from both.
    with tempfile.TemporaryDirectory() as tmp:
        mk(tmp, "chart", cases["root-required"][0])
        mk(tmp, "fixture-x", cases["root-required"][0])
        mk(tmp, "fixture-y", cases["divergent-oneof"][0])
        got = not problems(tmp)
        print(f"self-test excluded-dirs: {'PASS' if got else 'FAIL'} (expected PASS)")
        ok &= got
    with tempfile.TemporaryDirectory() as tmp:
        mk(tmp, "chart", cases["divergent-oneof"][0])
        got = not problems(tmp)
        print(f"self-test chart-divergent-oneof: {'PASS' if got else 'FAIL'} (expected FAIL)")
        ok &= not got
    return ok


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        sys.exit(0 if self_test() else 1)
    root = sys.argv[1] if len(sys.argv) > 1 else str(pathlib.Path(__file__).resolve().parent.parent)
    errs = problems(root)
    for e in errs:
        print(f"::error::{e}")
    print("platform chart schemas: %s" % ("FAIL" if errs else "ok"))
    sys.exit(1 if errs else 0)
