#!/usr/bin/env python3
"""Runs tests/kyverno/cases.json against the policy as the chart renders it, with the kyverno CLI on PATH.

usage: kyverno_cases.py <cases.json> <policy-native.yaml> <policy-previous.yaml> <workdir>

One kyverno test directory per case. Every Secret here is fabricated (the data values are made-up strings); no real
credential is ever read. The CLI evaluates one object per test and, on UPDATE, sets oldObject equal to the object, so a
real change (old differs from new) cannot be expressed natively. For UPDATE the case therefore runs against
policy-previous.yaml: the same policy whose single `previous` variable reads the old Secret from a mocked Secret
`previous` instead of oldObject (see hack/kyverno-test.sh). CREATE cases run against the unmodified render.
The cases follow the sign-in service's write order for a returning user: a CREATE carrying a certificate first, then,
only if that was admitted and the Secret exists, an UPDATE carrying a certificate. The expiry strip is an UPDATE without
a certificate (it also adds the annotation authn.krateo.io/credential-stripped-at) and is admitted.
The denial message is asserted byte for byte from the MESSAGE column of `kyverno test --detailed-results`.
"""
import json, os, re, subprocess, sys

cases_file, native, previous, work = sys.argv[1:5]
spec = json.load(open(cases_file))
NS = "krateo-system"


def dump(path, obj):  # JSON is YAML
    with open(path, "w") as f:
        json.dump(obj, f, indent=1)


def secret(name, groups, cert, stripped=False):
    ann = {"authn.krateo.io/strategy": "oidc", "authn.krateo.io/username": name.split("-clientconfig")[0]}
    if groups is not None:
        ann["authn.krateo.io/groups"] = groups
    if stripped:  # the expiry strip marks the Secret (fabricated value)
        ann["authn.krateo.io/credential-stripped-at"] = "2026-01-02T00:00:00Z"
    o = {"apiVersion": "v1", "kind": "Secret", "type": "Opaque", "metadata": {"name": name, "namespace": NS, "annotations": ann}}
    data = {"certificate-authority-data": "Y2E="}
    if cert is not None:
        data["client-certificate-data"] = cert
    o["data"] = data
    return o


failures, total = [], 0
for c in spec["cases"]:
    total += 1
    d = os.path.join(work, c["name"])
    os.makedirs(d)
    upd = c["op"] == "UPDATE"
    open(os.path.join(d, "policy.yaml"), "w").write(open(previous if upd else native).read())
    name = c["user"] + c.get("suffix", "-clientconfig")
    dump(os.path.join(d, "resource.yaml"), secret(name, c["groups"], c["new"], c.get("stripped", False)))
    ctx = []
    if not c.get("noLedger"):
        ctx.append({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "trial-ledger", "namespace": NS}, "data": spec["ledger"]})
    if upd:
        old = secret("previous", c["groups"], c["old"])
        ctx.append(old)
    dump(os.path.join(d, "context.yaml"), {"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Context",
                                           "metadata": {"name": "context"}, "spec": {"resources": ctx}})
    dump(os.path.join(d, "kyverno-test.yaml"), {
        "apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Test", "metadata": {"name": c["name"]},
        "policies": ["policy.yaml"], "resources": ["resource.yaml"], "context": "context.yaml",
        "results": [{"policy": "tenant-trial-relogin", "isValidatingPolicy": True, "kind": "Secret",
                     "resources": [name], "operation": c["op"], "result": c["result"]}]})
    out = subprocess.run(["kyverno", "test", d, "--detailed-results", "--remove-color"], capture_output=True, text=True)
    text = out.stdout + out.stderr
    problems = []
    if out.returncode != 0 or "1 tests passed and 0 tests failed" not in text:
        problems.append("kyverno test did not pass: " + " | ".join(l for l in text.splitlines() if l.strip())[-600:])
    row = [l for l in text.splitlines() if re.match(r"^│ 1\s+│", l)]
    cells = [x.strip() for x in row[0].split("│")[1:-1]] if row else []
    message = cells[-1] if cells else None
    if c["result"] == "fail" and message != spec["message"]:
        problems.append("message\n   want: %r\n   got:  %r" % (spec["message"], message))
    elif c["result"] == "pass" and message != "success":
        problems.append("an admitted request did not report success: %r" % message)
    print("%s %-52s %s%s" % ("FAIL" if problems else "ok  ", c["name"], {"pass": "allow", "fail": "deny ", "skip": "skip "}[c["result"]],
                             ("  " + (message or "")) if c["result"] == "fail" else ""))
    for p in problems:
        print("   " + p)
    if problems:
        failures.append(c["name"])
print("\n%d cases, %d failed" % (total, len(failures)))
sys.exit(1 if failures else 0)
