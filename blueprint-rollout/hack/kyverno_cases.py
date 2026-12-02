#!/usr/bin/env python3
"""Builds and runs the kyverno CLI cases for the blueprint-rollout policy.

usage: kyverno_cases.py <cases.json> <policy-native.yaml> <policy-previous.yaml> <workdir>

One kyverno test directory per case (the CLI evaluates one object, one user and one context per
test). A case names the user, the operation, the old and the new data of the guarded ConfigMap,
and the expected outcome. When the expected outcome is a denial, the exact message is asserted:
the CLI's own result check compares only pass or fail, so the message is read from the MESSAGE
column of `kyverno test --detailed-results` and compared byte for byte.

CREATE and DELETE run against the policy exactly as the chart renders it. The CLI sets oldObject
equal to the object on UPDATE, so a real change (old differs from new) cannot be expressed; for
UPDATE the case runs against policy-previous.yaml, the same policy whose single `previous` variable
reads the old state from a mocked ConfigMap instead of from oldObject (see hack/kyverno-test.sh).
A case with "native": true runs an UPDATE against the unmodified policy (old equals new).
"""
import json, os, re, subprocess, sys

cases_file, native, previous, work = sys.argv[1:5]
spec = json.load(open(cases_file))
NS, NAME = "krateo-system", "blueprint-rollout"
BG = "system:serviceaccount:kyverno:kyverno-background-controller"
USERS = {
    "approver": {"username": "ops-admin", "groups": ["admins", "system:authenticated"]},
    "member": {"username": "alice", "groups": ["tenants", "system:authenticated"]},
    "nogroups": {"username": "alice"},
    "platform": {"username": BG, "groups": ["system:serviceaccounts", "system:serviceaccounts:kyverno"]},
    "platform-approver": {"username": BG, "groups": ["admins", "system:serviceaccounts"]},
    "other-sa": {"username": "system:serviceaccount:other:kyverno-background-controller",
                 "groups": ["system:serviceaccounts"]},
}
# The exact messages: a contract with the portal. Copied, not derived from the policy.
MSG = {
    "unknown": "blueprint-rollout: {name}: unknown stage {new}; use platform, selected or all.",
    "lower": "blueprint-rollout: {name}: lowering the stage from {old} to {new} is not allowed. Withdrawing a blueprint is not supported yet.",
    "remove": "blueprint-rollout: {name}: removing the stage is not allowed. Withdrawing a blueprint is not supported yet.",
    "raise": "blueprint-rollout: {name}: the stage can be raised only after a passing test of the current blueprint record (last-test must be Passed for this version).",
    "empty": "blueprint-rollout: {name}: stage selected needs at least one tenant.",
    "missing": "blueprint-rollout: {name}: these tenants do not exist: {names}.",
    "dropped": "blueprint-rollout: {name}: removing tenants from a rollout is not allowed: {names}. Withdrawing a blueprint is not supported yet.",
    "platform-only": "blueprint-rollout: {name}: last-test and tested-rv are written by the platform only.",
    "approvers": "blueprint-rollout: only rollout approvers can change a blueprint's stage or tenants.",
}
defaults = spec["defaults"]


def dump(path, obj):  # JSON is YAML
    with open(path, "w") as f:
        json.dump(obj, f, indent=1)


def cm(name, namespace, data=None, rv=None):
    meta = {"name": name, "namespace": namespace}
    if rv is not None:
        meta["resourceVersion"] = rv
    o = {"apiVersion": "v1", "kind": "ConfigMap", "metadata": meta}
    if data is not None:
        o["data"] = data
    return o


failures, total = [], 0
for c in spec["cases"]:
    total += 1
    d = os.path.join(work, c["name"])
    os.makedirs(d)
    op = c["op"]
    previous_mode = op == "UPDATE" and not c.get("native")
    with open(os.path.join(d, "policy.yaml"), "w") as f:
        f.write(open(previous if previous_mode else native).read())
    name, ns = c.get("object", NAME), c.get("namespace", NS)
    # The object the CLI is given: new for CREATE and UPDATE, old for DELETE.
    data = c["old"] if op == "DELETE" else c["new"]
    dump(os.path.join(d, "resource.yaml"), cm(name, ns, data))
    ctx = [{"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": "tenant-" + t, "labels": {"krateo.io/tenant-user": t}}}
           for t in c.get("tenants", defaults["tenants"])]
    for svc, rv in c.get("records", defaults["records"]).items():
        ctx.append(cm(defaults["recordPrefix"] + svc, c.get("recordNamespace", defaults["recordNamespace"]), {"name": svc}, rv))
    if previous_mode:
        ctx.append(cm(NAME + "-previous", NS, c["old"]))
    dump(os.path.join(d, "context.yaml"), {"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Context",
                                           "metadata": {"name": "context"}, "spec": {"resources": ctx}})
    dump(os.path.join(d, "userinfo.yaml"), {"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "UserInfo",
                                            "metadata": {"name": "user"}, "userInfo": USERS[c["user"]]})
    want = c["result"]
    dump(os.path.join(d, "kyverno-test.yaml"), {
        "apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Test", "metadata": {"name": c["name"]},
        "policies": ["policy.yaml"], "resources": ["resource.yaml"], "context": "context.yaml", "userinfo": "userinfo.yaml",
        "results": [{"policy": "krateo-blueprint-rollout", "isValidatingPolicy": True, "kind": "ConfigMap",
                     "resources": [name], "operation": op,
                     # "pass" in the CLI means the policy ADMITTED; the expectation here is the policy's outcome.
                     "result": want}]})
    out = subprocess.run(["kyverno", "test", d, "--detailed-results", "--remove-color"], capture_output=True, text=True)
    text = out.stdout + out.stderr
    problems = []
    if out.returncode != 0 or "1 tests passed and 0 tests failed" not in text:
        problems.append("kyverno test did not pass: " + " | ".join(l for l in text.splitlines() if l.strip())[-600:])
    row = [l for l in text.splitlines() if re.match(r"^│ 1\s+│", l)]
    cells = [x.strip() for x in row[0].split("│")[1:-1]] if row else []
    message = cells[-1] if cells else None
    if "msg" in c:
        expected = MSG[c["msg"]["kind"]].format(**c["msg"]["args"])
        if message != expected:
            problems.append("message\n   want: %r\n   got:  %r" % (expected, message))
    elif want == "pass" and message != "success":
        problems.append("an admitted request did not report success: %r" % message)
    print("%s %-48s %s%s" % ("FAIL" if problems else "ok  ", c["name"], want.upper().replace("PASS", "allow").replace("FAIL", "deny "),
                             ("" if "msg" not in c else "  " + (message or ""))[:200]))
    for p in problems:
        print("   " + p)
    if problems:
        failures.append(c["name"])
print("\n%d cases, %d failed" % (total, len(failures)))
sys.exit(1 if failures else 0)
