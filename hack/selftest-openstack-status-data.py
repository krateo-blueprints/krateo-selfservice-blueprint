#!/usr/bin/env python3
"""Self-test of check-openstack-status-data.py: a file with a wrong version, a file with a changed entry, and a directory with only one of the two files
(the registered version's file missing) must fail; the real set passes."""
import glob, os, shutil, subprocess, sys, tempfile, yaml

root = os.getcwd()

def run(mutate):
    d = tempfile.mkdtemp()
    try:
        os.makedirs(d + "/chart/files/openstack-status-data"); os.makedirs(d + "/child-platform-profile"); os.makedirs(d + "/assets")
        shutil.copy("child-platform-profile/values.yaml", d + "/child-platform-profile/values.yaml")
        for f in glob.glob("chart/files/openstack-status-data/*.yaml"):
            stem = os.path.basename(f)[:-5]
            v = yaml.safe_load(open(f))
            asset = {"spec": {"chart": {"version": v["version"]}, "statusDataTemplate": v["statusDataTemplate"]}}
            yaml.safe_dump(v, open(f"{d}/chart/files/openstack-status-data/{stem}.yaml", "w"))
            yaml.safe_dump(asset, open(f"{d}/assets/{stem}.yaml", "w"))
        mutate(d)
        return subprocess.run([sys.executable, "-I", root + "/hack/check-openstack-status-data.py", "--assets", d + "/assets"], cwd=d).returncode
    finally:
        shutil.rmtree(d)

def edit(d, version, fn):
    p = f"{d}/chart/files/openstack-status-data/{version}.yaml"
    v = yaml.safe_load(open(p)); fn(v); yaml.safe_dump(v, open(p, "w"))

profile = str(yaml.safe_load(open("child-platform-profile/values.yaml"))["childKrateo"]["openstack"]["version"])
others = [os.path.basename(f)[:-5] for f in glob.glob("chart/files/openstack-status-data/*.yaml") if os.path.basename(f)[:-5] != profile]
assert others, "the self-test needs a second version file beside the registered one"

def clean(d): pass
def wrong_version(d): edit(d, others[0], lambda v: v.update(version="0.0.1"))
def wrong_entry(d): edit(d, others[0], lambda v: v["statusDataTemplate"][0].update(expression=v["statusDataTemplate"][0]["expression"] + " "))
def registered_file_missing(d): os.remove(f"{d}/chart/files/openstack-status-data/{profile}.yaml")
def only_the_registered_file(d):  # the older file is gone: still valid, the check only needs the registered one
    os.remove(f"{d}/chart/files/openstack-status-data/{others[0]}.yaml")
def only_the_older_file(d):  # the planted mutant "only one file", and it is the wrong one
    for o in glob.glob(f"{d}/chart/files/openstack-status-data/*.yaml"):
        if os.path.basename(o)[:-5] == profile: os.remove(o)
ok = True
for name, fn, want in (("clean", clean, 0), ("wrong version in a non-registered file", wrong_version, 1), ("changed entry in a non-registered file", wrong_entry, 1),
                       ("registered version without a file", registered_file_missing, 1), ("only the older file left", only_the_older_file, 1),
                       ("only the registered file left", only_the_registered_file, 0)):
    rc = run(fn)
    print(("ok  " if (rc == 0) == (want == 0) else "BAD ") + name, "rc", rc)
    ok &= (rc == 0) == (want == 0)
sys.exit(0 if ok else 1)
