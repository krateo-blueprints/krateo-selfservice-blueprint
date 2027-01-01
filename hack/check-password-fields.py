#!/usr/bin/env python3
"""The fields of an order that hold a credential are marked as a password in chart/values.schema.json (format: password), which is what
makes the portal's form hide what is typed into them. Usage: check-password-fields.py [--self-test]   (repository root; reads one file)
"""
import copy, json, sys

FIELDS = ("childAdmin.password", "childKrateo.agents.clientKey")

def findings(schema):
    for path in FIELDS:
        node = schema
        for k in path.split("."):
            node = (node.get("properties") or {}).get(k) or {}
        if node.get("type") != "string":
            yield path + ": not a text field of the schema; if it was renamed or removed, change the list in this check"
        elif node.get("format") != "password":
            yield path + ": not marked with format: password"

schema = json.load(open("chart/values.schema.json"))
if sys.argv[1:] == ["--self-test"]:
    for path in FIELDS:
        for what in ("mark", "field"):
            planted = copy.deepcopy(schema)
            *parents, last = path.split(".")
            node = planted
            for k in parents:
                node = node["properties"][k]
            if what == "mark":
                node["properties"][last].pop("format", None)
            else:
                del node["properties"][last]
            if [f for f in findings(planted) if f.startswith(path + ":")] == []:
                sys.exit("FAIL  planted: %s without its %s was not found" % (path, what))
    print("password fields check: refuses every planted case")
    sys.exit(0)
bad = list(findings(schema))
for b in bad:
    print("::error::" + b)
print("%d field(s) marked as a password" % len(FIELDS) if not bad else "%d finding(s)" % len(bad))
sys.exit(1 if bad else 0)
