#!/usr/bin/env python3
"""Validate the rendered page widgets against the frontend CRDs.

usage: check-widgets.py <frontend-crds templates dir> <rendered.yaml>

Every document of group widgets.templates.krateo.io is checked: its kind has a CRD, its apiVersion is a served version
of it, and its spec satisfies that version's schema. Then the planted controls: a Table whose `size` is a number and a
widget of an unknown kind must both be refused. Exit 1 on any violation.
"""
import copy
import os
import sys

import jsonschema
import yaml

crd_dir, rendered = sys.argv[1], sys.argv[2]
crds = {}
for name in os.listdir(crd_dir):
    if name.endswith(".crd.yaml"):
        crd = yaml.safe_load(open(os.path.join(crd_dir, name)))
        crds[crd["spec"]["names"]["kind"]] = crd


def check(doc):
    kind = doc["kind"]
    if kind not in crds:
        return [f"{kind}: no such widget kind in the child's frontend CRDs"]
    versions = {v["name"]: v for v in crds[kind]["spec"]["versions"] if v.get("served", True)}
    ver = doc["apiVersion"].split("/")[1]
    if ver not in versions:
        return [f"{kind}: {ver} is not a served version ({sorted(versions)})"]
    schema = versions[ver]["schema"]["openAPIV3Schema"]["properties"]["spec"]
    return [f"{kind}/{doc['metadata']['name']}: {'/'.join(map(str, e.absolute_path))}: {e.message}"
            for e in jsonschema.Draft7Validator(schema).iter_errors(doc["spec"])]


docs = [d for d in yaml.safe_load_all(open(rendered))
        if isinstance(d, dict) and d.get("apiVersion", "").startswith("widgets.templates.krateo.io/")]
errors = []
for d in docs:
    errors += check(d)
print(f"{len(docs)} widgets checked: {', '.join(sorted(d['kind'] + '/' + d['metadata']['name'] for d in docs))}")
if len(docs) < 6:
    errors.append("fewer widgets than the page ships: the render lost one")

table = next(d for d in docs if d["kind"] == "Table")
bad = copy.deepcopy(table)
bad["spec"]["widgetData"]["size"] = 7
if not check(bad):
    errors.append("planted control: a Table with a numeric size was accepted, so the validator checks nothing")
ghost = copy.deepcopy(table)
ghost["kind"] = "NoSuchWidget"
if not check(ghost):
    errors.append("planted control: an unknown widget kind was accepted")

for e in errors:
    print("FAIL", e)
sys.exit(1 if errors else 0)
