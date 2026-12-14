#!/usr/bin/env python3
"""The blueprint's External Secrets Operator must be the child installer's.

usage: check-child-eso-pin.py <unpacked-installer-chart-dir> <child-platform-profile-values.yaml>

A federated child gets ESO twice: from this chart (the ChildPlatformProfile's childKrateo.operators.eso, an init-helm release
`external-secrets` in krateo-system) and, with features.serviceDesk, from the child installer's
`external-secrets` component, which installs the release of the same name in the same namespace. Two
writers at two versions swap ESO back and forth on every re-apply, so the chart's entry must be the
installer's pin: same chart, same source, same version, and no values (the installer passes none, so
the controller would otherwise apply a different set). Exit 1 with the difference.
"""
import sys

import yaml

installer_dir, chart_values = sys.argv[1], sys.argv[2]
pins = yaml.safe_load(open(f"{installer_dir}/files/component-pins.min.yaml"))["components"]
pin = next((c for c in pins if c["name"] == "external-secrets"), None)
if pin is None:
    sys.exit("the pinned child installer has no external-secrets component")
mine = yaml.safe_load(open(chart_values))["childKrateo"]["operators"]["eso"]
want = {"name": pin.get("chart", pin["name"]), "repo": pin["repo"], "version": str(pin["version"])}
got = {k: str(mine[k]) for k in want}
errors = [f"childKrateo.operators.eso.{k} is {got[k]!r}, the child installer pins {want[k]!r}" for k in want if got[k] != want[k]]
cv = (yaml.safe_load(open(f"{installer_dir}/values.yaml")).get("componentValues") or {}).get("external-secrets")
if cv:
    errors.append(f"the child installer sets componentValues.external-secrets ({sorted(cv)}), which this chart's init-helm entry does not pass")
if errors:
    for e in errors:
        print(f"::error::{e}")
    sys.exit(1)
print(f"child ESO matches the installer pin: {want['name']} {want['version']} from {want['repo']}, no values")
