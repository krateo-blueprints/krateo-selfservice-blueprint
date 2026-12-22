#!/usr/bin/env python3
"""The administrator groups exempt from the trial ledger are listed in tenant-onboarding, user-layouts and trial-reaper; they must be equal."""
import pathlib, sys, yaml
root = pathlib.Path(__file__).resolve().parent.parent
def groups(chart, path):
    d = yaml.safe_load((root / chart / "values.yaml").read_text())
    for k in path: d = d[k]
    return [g[1:] if g.startswith("/") else g for g in d]  # the charts compare without one leading slash
got = {"tenant-onboarding": groups("tenant-onboarding", ["noAccess", "ledger", "adminGroups"]),
       "user-layouts": groups("user-layouts", ["noAccess", "ledger", "adminGroups"]),
       "trial-reaper": groups("trial-reaper", ["adminGroups"])}
if len({tuple(sorted(v)) for v in got.values()}) != 1:
    sys.exit("FAIL  adminGroups differ: %s" % got)
print("PASS  adminGroups are equal in the three charts: %s" % got["trial-reaper"])
