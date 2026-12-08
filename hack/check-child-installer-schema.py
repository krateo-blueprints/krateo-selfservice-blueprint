#!/usr/bin/env python3
"""Validate the values this chart hands the child Krateo installer against the installer's own schema.

usage: check-child-installer-schema.py <installer-values.schema.json> <rendered-manifests.yaml>...

Each rendered file is the output of `helm template`; the Vcluster document's
spec.experimental.deploy.vcluster.helm[] entry whose chart is the installer carries the values as a YAML
string. The installer's schema closes every object it declares, so a key it refuses or no longer declares
is an error here, not a silent prune at install time. Exit 1 on any violation.
"""
import json
import sys

import jsonschema
import yaml


def installer_values(path):
    found = []
    for doc in yaml.safe_load_all(open(path)):
        if not isinstance(doc, dict) or doc.get("kind") != "Vcluster":
            continue
        for h in doc["spec"]["experimental"]["deploy"]["vcluster"]["helm"]:
            if h.get("chart", {}).get("name") == "installer":
                found.append((h["chart"]["version"], yaml.safe_load(h["values"])))
    return found


def main():
    schema = json.load(open(sys.argv[1]))
    jsonschema.Draft7Validator.check_schema(schema)
    validator = jsonschema.Draft7Validator(schema)
    bad = 0
    for path in sys.argv[2:]:
        values = installer_values(path)
        if not values:
            print(f"::error::{path}: no Vcluster installer values found")
            bad += 1
        for version, v in values:
            errs = sorted(validator.iter_errors(v), key=lambda e: list(e.absolute_path))
            for e in errs:
                loc = ".".join(str(p) for p in e.absolute_path) or "<root>"
                print(f"::error::{path}: chart {version}: {loc}: {e.message[:300]}")
            bad += len(errs)
            print(f"{path}: chart {version}: {len(errs)} violations, top-level keys {sorted(v)}")
    sys.exit(1 if bad else 0)


main()
