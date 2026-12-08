#!/usr/bin/env python3
"""Builds and runs the kyverno CLI cases for the blueprint-descriptor policy.

usage: kyverno_cases.py <cases.json> <policy.yaml> <workdir>

One kyverno test directory per case. A case starts from a valid descriptor (base "v2" or "v1" in cases.json),
applies its edits (`set`: dotted path -> value, `del`: dotted paths; a number in a path indexes a list), and says
whether the policy must admit ("pass"), refuse ("fail") or not evaluate it ("skip"). A refusal names the exact message: the CLI's own result
check compares only pass or fail, so the message is read from the MESSAGE column of
`kyverno test --detailed-results` and compared byte for byte with the one in cases.json `messages`.
`result: error` is an evaluation error (the JSON text does not parse; `errPrefix` starts its message).
`raw` replaces descriptor.json with a literal string; `noKey` leaves the key out; `label` overrides the label value.
"""
import copy, json, os, re, subprocess, sys

cases_file, policy, work = sys.argv[1:4]
spec = json.load(open(cases_file))
os.makedirs(work)
failures = []


def edit(doc, path, value=None, delete=False):
    parts = path.split(".")
    cur = doc
    for p in parts[:-1]:
        cur = cur[int(p)] if isinstance(cur, list) else cur[p]
    last = int(parts[-1]) if isinstance(cur, list) else parts[-1]
    if delete:
        del cur[last]
    else:
        cur[last] = value


def yaml_scalar(s):
    return json.dumps(s)  # JSON strings are valid YAML double-quoted scalars


for i, c in enumerate(spec["cases"]):
    d = os.path.join(work, "c%02d" % i)
    os.makedirs(d)
    doc = copy.deepcopy(spec["bases"][c.get("base", "v2")])
    for p, v in c.get("set", {}).items():
        edit(doc, p, v)
    for p in c.get("del", []):
        edit(doc, p, delete=True)
    raw = c["raw"] if "raw" in c else json.dumps(doc, separators=(",", ":"))
    labels = {} if c.get("label") is False else {"krateo.io/blueprint-descriptor": c.get("label", "true")}
    lines = ["apiVersion: v1", "kind: ConfigMap", "metadata:", "  name: descriptor-test", "  namespace: krateo-system"]
    if labels:
        lines += ["  labels:"] + ["    %s: %s" % (k, yaml_scalar(v)) for k, v in labels.items()]
    if not c.get("noKey"):
        lines += ["data:", "  descriptor.json: " + yaml_scalar(raw)]
    open(os.path.join(d, "resource.yaml"), "w").write("\n".join(lines) + "\n")
    open(os.path.join(d, "policy.yaml"), "w").write(open(policy).read())
    want = c["result"]
    open(os.path.join(d, "kyverno-test.yaml"), "w").write(json.dumps({
        "apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Test", "metadata": {"name": c["name"]},
        "policies": ["policy.yaml"], "resources": ["resource.yaml"],
        "results": [{"policy": "krateo-blueprint-descriptor", "isValidatingPolicy": True, "kind": "ConfigMap",
                     "resources": ["descriptor-test"], "result": want}]}))
    out = subprocess.run(["kyverno", "test", d, "--detailed-results", "--remove-color"], capture_output=True, text=True)
    text = out.stdout + out.stderr
    problems = []
    if out.returncode != 0 or "1 tests passed and 0 tests failed" not in text:
        problems.append("kyverno test did not pass: " + " | ".join(l for l in text.splitlines() if l.strip())[-600:])
    row = [l for l in text.splitlines() if re.match(r"^│ 1\s+│", l)]
    cells = [x.strip() for x in row[0].split("│")[1:-1]] if row else []
    message = cells[-1] if cells else None
    if "msg" in c:
        expected = spec["messages"][c["msg"]]
        if message != expected:
            problems.append("message\n   want: %r\n   got:  %r" % (expected, message))
    elif want == "error" and not (message or "").startswith(c["errPrefix"]):
        problems.append("expected an evaluation error starting %r, got %r" % (c["errPrefix"], message))
    elif want == "skip" and message != "skip":
        problems.append("a ConfigMap that is not a descriptor was evaluated: %r" % message)
    elif want == "pass" and message != "success":
        problems.append("an admitted case did not report success: %r" % message)
    print("%s %-52s %s%s" % ("FAIL" if problems else "ok  ", c["name"], {"pass": "allow", "skip": "skip ", "fail": "deny ", "error": "error"}[want],
                             ("" if "msg" not in c else "  " + c["msg"])))
    for p in problems:
        print("   " + p)
    if problems:
        failures.append(c["name"])
print("\n%d cases, %d failed" % (len(spec["cases"]), len(failures)))
sys.exit(1 if failures else 0)
