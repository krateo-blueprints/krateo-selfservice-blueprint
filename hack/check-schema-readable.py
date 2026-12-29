#!/usr/bin/env python3
"""No key or string of a values.schema.json holds a character the YAML reader refuses.

The definition of a composition is generated from the schema and written as YAML, and the generator stops on such a character.
Schema validation and `helm template` do not show it. Usage: check-schema-readable.py [--self-test] [SCHEMA...]
(default: every values.schema.json of the repository; exit 1 on any finding)
"""
import json, pathlib, subprocess, sys

def refused(c):
    o = ord(c)
    return (o < 0x20 and c not in "\t\n\r") or 0x7F <= o <= 0x84 or 0x86 <= o <= 0x9F or 0xD800 <= o <= 0xDFFF or o in (0xFFFE, 0xFFFF)

def findings(node, where="$"):
    if isinstance(node, dict):
        for k, v in node.items():
            yield from findings(k, where + " (key)")
            yield from findings(v, where + "." + k)
    elif isinstance(node, list):
        for i, v in enumerate(node):
            yield from findings(v, "%s[%d]" % (where, i))
    elif isinstance(node, str):
        bad = sorted({"U+%04X" % ord(c) for c in node if refused(c)})
        if bad:
            yield "%s: %s" % (where, ", ".join(bad))

def self_test():
    planted = {"properties": {"a": {"type": "string", "pattern": "^[^\ufffe]*$"}}}
    clean = {"properties": {"a": {"type": "string", "pattern": "^[^\\x00-\\x1f\\x7f-\\x9f\u2028\u2029\ufeff]*$"}}}
    ok = list(findings(planted)) == ["$.properties.a.pattern: U+FFFE"] and not list(findings(clean))
    print("ok   planted U+FFFE is found, the clean pattern passes" if ok else "FAIL self-test")
    return 0 if ok else 1

if __name__ == "__main__":
    if "--self-test" in sys.argv:
        sys.exit(self_test())
    files = sys.argv[1:] or subprocess.run(["git", "ls-files", "values.schema.json", "*/values.schema.json"], capture_output=True, text=True, check=True).stdout.split()
    if not files:
        sys.exit("FAIL  no schema found")
    bad = ["%s %s" % (f, x) for f in files for x in findings(json.loads(pathlib.Path(f).read_text(encoding="utf-8")))]
    print("\n".join(bad) if bad else "%d schemas hold only characters the YAML reader accepts" % len(files))
    sys.exit(1 if bad else 0)
