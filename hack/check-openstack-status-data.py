#!/usr/bin/env python3
"""chart/files/openstack-status-data.yaml must be the statusDataTemplate of the release it names, and that release must be the OpenStack version the
platform registers (child-platform-profile/values.yaml childKrateo.openstack.version).

  check-openstack-status-data.py                 fetch the release asset and compare (CI; needs github.com)
  check-openstack-status-data.py --asset FILE    compare against a local copy of the asset (no network)
"""
import sys, urllib.request, yaml

REPO = "krateo-blueprints/krateo-openstack-blueprint"
vendored = yaml.safe_load(open("chart/files/openstack-status-data.yaml"))
profile = yaml.safe_load(open("child-platform-profile/values.yaml"))["childKrateo"]["openstack"]["version"]
version = str(vendored["version"])
bad = []
if version != str(profile):
    bad.append(f"chart/files/openstack-status-data.yaml is for {version} but the profile registers {profile}")
if "--asset" in sys.argv:
    text = open(sys.argv[sys.argv.index("--asset") + 1]).read()
else:
    url = f"https://github.com/{REPO}/releases/download/{version}/compositiondefinition-openstack.yaml"
    text = urllib.request.urlopen(url, timeout=60).read().decode()
asset = yaml.safe_load(text)
if str(asset["spec"]["chart"]["version"]) != version:
    bad.append(f"the release asset is for chart {asset['spec']['chart']['version']}, not {version}")
if asset["spec"]["statusDataTemplate"] != vendored["statusDataTemplate"]:
    bad.append(f"the statusDataTemplate entries differ from the compositiondefinition-openstack.yaml of release {version}")
if bad:
    print("\n".join("FAIL: " + b for b in bad)); sys.exit(1)
print(f"openstack-status-data: {len(vendored['statusDataTemplate'])} entries equal the release {version} and the registered version")
