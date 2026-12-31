#!/usr/bin/env python3
"""The kinds a team is never given are listed twice, in the schema's rule and in the template. The two lists must be the same.
--self-test: a list with one kind less is reported."""
import json, pathlib, re, sys

root = pathlib.Path(__file__).resolve().parent.parent


def kinds(text, pattern, quote):
    found = re.search(pattern, text)
    if not found: sys.exit("FAIL refused kinds: the list was not found")
    return set(re.findall(quote + "([^" + quote + "]+)" + quote, found.group(1)))


rule = json.loads((root / "values.schema.json").read_text())["properties"]["services"]["items"]["x-kubernetes-validations"][0]["rule"]
schema = kinds(rule, r"self in \[(.*)\]", "'")
template = kinds((root / "templates/_helpers.tpl").read_text(), r"if has \$s \(list ([^)]*)\)", '"')
if "--self-test" in sys.argv: template.discard("tenants")
if schema != template or not schema: sys.exit("FAIL refused kinds: only in one list: " + ", ".join(sorted(schema ^ template)))
print("refused kinds: the same %d in schema and template" % len(schema))
