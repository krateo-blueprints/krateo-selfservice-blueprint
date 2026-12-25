#!/usr/bin/env python3
"""chart/files/openstack-status-data/<version>.yaml, one file per OpenStack version, must each be the statusDataTemplate of the release they name, and the version the
platform registers (child-platform-profile/values.yaml childKrateo.openstack.version) must have a file.

  check-openstack-status-data.py                 fetch each release asset and compare (CI; needs github.com)
  check-openstack-status-data.py --assets DIR    compare against local copies of the assets, DIR/<version>.yaml (no network)
"""
import glob, os, sys, urllib.request, yaml

REPO = "krateo-blueprints/krateo-openstack-blueprint"
files = sorted(glob.glob("chart/files/openstack-status-data/*.yaml"))
profile = str(yaml.safe_load(open("child-platform-profile/values.yaml"))["childKrateo"]["openstack"]["version"])
assets = sys.argv[sys.argv.index("--assets") + 1] if "--assets" in sys.argv else None
bad, seen = [], []
for f in files:
    stem = os.path.basename(f)[:-len(".yaml")]
    vendored = yaml.safe_load(open(f))
    version = str(vendored["version"])
    seen.append(stem)
    if version != stem:
        bad.append(f"{f} names version {version}, not {stem}")
    if assets:
        text = open(f"{assets}/{stem}.yaml").read()
    else:
        text = urllib.request.urlopen(f"https://github.com/{REPO}/releases/download/{stem}/compositiondefinition-openstack.yaml", timeout=60).read().decode()
    asset = yaml.safe_load(text)
    if str(asset["spec"]["chart"]["version"]) != stem:
        bad.append(f"the release asset of {stem} is for chart {asset['spec']['chart']['version']}")
    if asset["spec"]["statusDataTemplate"] != vendored["statusDataTemplate"]:
        bad.append(f"{f}: the statusDataTemplate entries differ from the compositiondefinition-openstack.yaml of release {stem}")
if profile not in seen:
    bad.append(f"the profile registers OpenStack {profile} and chart/files/openstack-status-data/ has no file for it")
if bad:
    print("\n".join("FAIL: " + b for b in bad)); sys.exit(1)
print(f"openstack-status-data: {len(files)} file(s) ({', '.join(seen)}) equal their releases, and the registered version {profile} has one")
