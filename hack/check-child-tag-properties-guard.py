#!/usr/bin/env python3
"""The tag-properties floor constant ($minInstallerTagProps) and its tests must agree.

usage: check-child-tag-properties-guard.py <chart/templates/vcluster.yaml> <chart/tests/child_tag_properties_test.yaml>

$minInstallerTagProps empty (closed, nothing rendered for any child): the closed-gate suite must run (no `skip`). Non-empty (open): the open-path suite must run,
so the change that sets the constant has to delete its `skip`; the closed-gate suite keeps running, with an installer below the constant.
Exit 1 with the reason.
"""
import re
import sys

import yaml

tpl, tests = sys.argv[1], sys.argv[2]
m = re.search(r'\{\{-\s*\$minInstallerTagProps\s*:=\s*"([^"]*)"\s*-\}\}', open(tpl).read())
if not m:
    sys.exit("::error::$minInstallerTagProps is not defined in " + tpl)
const = m.group(1)
suites = {d["suite"]: d for d in yaml.safe_load_all(open(tests)) if d}


def find(prefix):
    hit = [d for n, d in suites.items() if n.startswith(prefix)]
    if len(hit) != 1:
        sys.exit(f"::error::expected exactly one suite starting {prefix!r} in {tests}, found {len(hit)}")
    return hit[0]


def skipped(suite):
    return [t["it"] for t in suite["tests"] if "skip" in t]


closed, opened = find("the gate is closed"), find("an installer at or above the constant")
if const == "":
    if skipped(closed):
        sys.exit(f"::error::the constant is empty but the closed-gate suite skips: {skipped(closed)}")
    print("constant empty: the closed-gate suite runs")
else:
    if skipped(opened):
        sys.exit(f"::error::the constant is {const!r} but the open-path suite still skips: {skipped(opened)}. Delete the `skip`s in the same change that sets the constant.")
    print(f"constant {const}: the open-path suite runs")
