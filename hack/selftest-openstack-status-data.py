#!/usr/bin/env python3
"""Self-test of check-openstack-status-data.py: a copy of the vendored file with a wrong version, and one with a changed entry, must fail; the real one passes."""
import os, shutil, subprocess, sys, tempfile, urllib.request, yaml

root = os.getcwd()
v = yaml.safe_load(open("chart/files/openstack-status-data.yaml"))
asset = {"spec": {"chart": {"version": v["version"]}, "statusDataTemplate": v["statusDataTemplate"]}}

def run(mutate):
    d = tempfile.mkdtemp()
    try:
        os.makedirs(d + "/chart/files"); os.makedirs(d + "/child-platform-profile")
        shutil.copy("child-platform-profile/values.yaml", d + "/child-platform-profile/values.yaml")
        vv = yaml.safe_load(open("chart/files/openstack-status-data.yaml"))
        a = yaml.safe_load(yaml.safe_dump(asset))
        mutate(vv, a)
        yaml.safe_dump(vv, open(d + "/chart/files/openstack-status-data.yaml", "w"))
        yaml.safe_dump(a, open(d + "/asset.yaml", "w"))
        return subprocess.run([sys.executable, "-I", root + "/hack/check-openstack-status-data.py", "--asset", d + "/asset.yaml"], cwd=d).returncode
    finally:
        shutil.rmtree(d)

def wrong_version(vv, a): vv["version"] = "0.0.1"
def wrong_entry(vv, a): vv["statusDataTemplate"][0]["expression"] += " "
def clean(vv, a): pass
ok = True
for name, fn, want in (("clean", clean, 0), ("wrong version", wrong_version, 1), ("changed entry", wrong_entry, 1)):
    rc = run(fn)
    print(("ok  " if (rc == 0) == (want == 0) else "BAD ") + name, "rc", rc)
    ok &= (rc == 0) == (want == 0)
sys.exit(0 if ok else 1)
