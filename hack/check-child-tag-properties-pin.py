#!/usr/bin/env python3
"""A child installer that is allowed tag properties must pin a github-provider-kog that serves RepoCustomPropertyValue on a valid oasgen pair.

usage: check-child-tag-properties-pin.py <unpacked-installer-chart-dir> <tag>

The chart gates the kind, its Configuration and the key-list ConfigMap on the constant $minInstallerTagProps
(chart/templates/vcluster.yaml). That constant is only as true as the installer pins at that tag, so CI reads them. The tag must pin
github-provider-kog-config 0.26.0 or later (the chart whose `kinds` value renders RepoCustomPropertyValueConfiguration) and a valid pair:
github-provider-kog 0.23.0 or later (the first chart with the kind) on oasgen-provider [1.8.6, 1.14.0), or 0.24.0 or later on
oasgen-provider 1.14.0 or later. Chart < 0.24.0 on oasgen >= 1.14.0 leaves lookups Indeterminate, so it is refused. Exit 1 with the reason.
"""
import sys

import yaml


def ver(s):
    return tuple(int(x) for x in str(s).split("."))


d, tag = sys.argv[1], sys.argv[2]
pins = {c["name"]: c for c in yaml.safe_load(open(f"{d}/files/component-pins.min.yaml"))["components"]}
try:
    kog, oas = ver(pins["github-provider-kog"]["version"]), ver(pins["oasgen-provider"]["version"])
    cfg = ver(pins["github-provider-kog-config"]["version"])
except KeyError as e:
    sys.exit(f"::error::installer {tag} has no {e} pin")
ok = (ver("0.23.0") <= kog < ver("0.24.0") and ver("1.8.6") <= oas < ver("1.14.0")) or (kog >= ver("0.24.0") and oas >= ver("1.14.0"))
if cfg < ver("0.26.0"):
    print(f"::error::installer {tag} pins github-provider-kog-config {pins['github-provider-kog-config']['version']}: its `kinds` value (0.26.0) is what renders RepoCustomPropertyValueConfiguration")
    sys.exit(1)
if not ok:
    print(f"::error::installer {tag} pins github-provider-kog {pins['github-provider-kog']['version']} on oasgen-provider {pins['oasgen-provider']['version']}: "
          "not a pair that serves RepoCustomPropertyValue (0.23.0 on [1.8.6, 1.14.0), or >= 0.24.0 on >= 1.14.0)")
    sys.exit(1)
print(f"installer {tag}: github-provider-kog {pins['github-provider-kog']['version']} on oasgen-provider {pins['oasgen-provider']['version']}: serves RepoCustomPropertyValue")
