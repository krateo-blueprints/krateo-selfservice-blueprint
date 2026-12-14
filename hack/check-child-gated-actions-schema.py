#!/usr/bin/env python3
"""Validate the rendered componentValues.gatedActions node against the installer's declared node.

usage: check-child-gated-actions-schema.py <installer-values.schema.json> <default.yaml> <noglobal.yaml> <off.yaml>

Files are `helm template` output: the default profile (gating on), one with the global validationActions unset, and one
with childKrateo.gatedActions.enabled=false, whose node must be exactly {enabled: false} and valid for the installer
schema (the installer merge-patches componentValues, so an omitted node would leave an existing child enforcing). Besides schema validity it asserts the enforcement contract of the parent platform: the global
mode is [Deny] (absent in the second file, where the installer default [Deny] applies), there are 15 entries, the two
admission-object entries (which the apiserver never evaluates admission policies against, so they cannot enforce) carry
[Audit, Warn] and the other 13 carry no mode of their own and inherit. Controls: [Warn, Audit] and [Deny, Warn] on an entry
must be rejected by the installer's schema, and an entry left at Audit must fail the contract. Exit 1 on any failure.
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


AUDIT_ONLY = {"admission.vap.write", "admission.vapbindings.write"}


def contract(n, global_mode, label):
    """Return the list of violations of the enforcement contract for a rendered gatedActions node."""
    bad = []
    if n.get("validationActions") != global_mode:
        bad.append(f"{label}: global validationActions {n.get('validationActions')!r}, want {global_mode!r}")
    acts = n["actions"]
    if len(acts) != 15:
        bad.append(f"{label}: expected 15 entries, got {len(acts)}")
    for a in acts:
        want = ["Audit", "Warn"] if a["capability"] in AUDIT_ONLY else None
        if a.get("validationActions") != want:
            bad.append(f"{label}: {a['capability']}: validationActions {a.get('validationActions')!r}, want {want!r}")
    return bad


def off_ok(n):
    return n == {"enabled": False}


def main():
    schema = json.load(open(sys.argv[1]))
    sub = schema["properties"]["componentValues"]["properties"]["gatedActions"]
    jsonschema.Draft7Validator.check_schema(sub)
    v = jsonschema.Draft7Validator(sub)
    default_path, noglobal_path, off_path = sys.argv[2:5]
    bad = 0
    for path, global_mode in ((default_path, ["Deny"]), (noglobal_path, None)):
        n = node(path)
        errs = list(v.iter_errors(n))
        for e in errs:
            print(f"::error::{path}: {'.'.join(str(p) for p in e.absolute_path)}: {e.message[:300]}")
        bad += len(errs)
        viol = contract(n, global_mode, path)
        for m in viol:
            print(f"::error::{m}")
        bad += len(viol)
        print(f"{path}: {len(n['actions'])} entries, global {global_mode}, {len(errs)} schema violations, {len(viol)} contract violations")
    # off: the explicit node, valid alone for the installer's schema
    off = node(off_path)
    errs = list(v.iter_errors(off))
    for e in errs:
        print(f"::error::{off_path}: {e.message[:300]}")
    bad += len(errs)
    if not off_ok(off):
        print(f"::error::{off_path}: off node is {off!r}, want {{'enabled': False}}")
        bad += 1
    print(f"{off_path}: off node {off!r}, {len(errs)} schema violations")
    # planted controls: a "render nothing" off ({} or the on node) must fail the off contract
    for ctl in ({}, {"enabled": True}, copy.deepcopy(node(default_path))):
        if off_ok(ctl):
            print(f"::error::control: off node {str(ctl)[:60]!r} passed the off contract")
            bad += 1
    for control in (["Warn", "Audit"], ["Deny", "Warn"]):
        n = copy.deepcopy(node(default_path))
        n["actions"][0]["validationActions"] = control
        if not list(v.iter_errors(n)):
            print(f"::error::control {control} was accepted by the installer schema")
            bad += 1
    # planted control: an entry accidentally left at Audit must be reported by the contract
    n = copy.deepcopy(node(default_path))
    n["actions"][0]["validationActions"] = ["Audit"]
    if not contract(n, ["Deny"], "control"):
        print("::error::control: an entry left at Audit passed the contract")
        bad += 1
    # planted control: an admission entry flipped to Deny, and a global Audit, must be reported too
    n = copy.deepcopy(node(default_path))
    for a in n["actions"]:
        if a["capability"] == "admission.vap.write":
            a.pop("validationActions")
    if not contract(n, ["Deny"], "control"):
        print("::error::control: an admission entry without its Audit, Warn passed the contract")
        bad += 1
    if not contract(copy.deepcopy(node(default_path)), ["Audit", "Warn"], "control"):
        print("::error::control: a global Audit, Warn passed the contract")
        bad += 1
    sys.exit(1 if bad else 0)


main()
