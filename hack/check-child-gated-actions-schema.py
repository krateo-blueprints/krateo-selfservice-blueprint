#!/usr/bin/env python3
"""Validate the rendered componentValues.gatedActions node against the installer's declared node.

usage: check-child-gated-actions-schema.py <installer-values.schema.json> <audit.yaml> <deny.yaml> <flip.yaml>

Files are `helm template` output with childKrateo.gatedActions.enabled and the entry mode: default (audit),
Deny, and none (the flip). Besides schema validity it asserts the roll-out contract: no global validationActions,
15 entries, every entry carries the mode (or none, in the flip). Controls: [Warn, Audit] and [Deny, Warn] on an
entry must be rejected by the installer's schema. Exit 1 on any failure.
"""
import copy
import json
import sys

import jsonschema
import yaml


def node(path):
    for doc in yaml.safe_load_all(open(path)):
        if not isinstance(doc, dict) or doc.get("kind") != "Vcluster":
            continue
        for h in doc["spec"]["experimental"]["deploy"]["vcluster"]["helm"]:
            if h.get("chart", {}).get("name") == "installer":
                return yaml.safe_load(h["values"])["componentValues"]["gatedActions"]
    sys.exit(f"::error::{path}: no installer values with componentValues.gatedActions")


def main():
    schema = json.load(open(sys.argv[1]))
    sub = schema["properties"]["componentValues"]["properties"]["gatedActions"]
    jsonschema.Draft7Validator.check_schema(sub)
    v = jsonschema.Draft7Validator(sub)
    audit_path, deny_path, flip_path = sys.argv[2:5]
    expect = {audit_path: ["Audit", "Warn"], deny_path: ["Deny"], flip_path: None}
    bad = 0
    for path, mode in expect.items():
        n = node(path)
        errs = list(v.iter_errors(n))
        for e in errs:
            print(f"::error::{path}: {'.'.join(str(p) for p in e.absolute_path)}: {e.message[:300]}")
        bad += len(errs)
        if "validationActions" in n:
            print(f"::error::{path}: the global validationActions must stay absent (installer default Deny)")
            bad += 1
        acts = n["actions"]
        if len(acts) != 15:
            print(f"::error::{path}: expected 15 entries, got {len(acts)}")
            bad += 1
        for a in acts:
            if a.get("validationActions") != mode:
                print(f"::error::{path}: {a['capability']}: validationActions {a.get('validationActions')!r}, want {mode!r}")
                bad += 1
        print(f"{path}: {len(acts)} entries, mode {mode}, {len(errs)} schema violations")
    for control in (["Warn", "Audit"], ["Deny", "Warn"]):
        n = copy.deepcopy(node(audit_path))
        n["actions"][0]["validationActions"] = control
        if not list(v.iter_errors(n)):
            print(f"::error::control {control} was accepted by the installer schema")
            bad += 1
    sys.exit(1 if bad else 0)


main()
