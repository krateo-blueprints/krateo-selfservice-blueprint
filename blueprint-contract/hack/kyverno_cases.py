#!/usr/bin/env python3
"""Builds and runs the kyverno CLI cases for the blueprint-contract policy.

usage: kyverno_cases.py <cases.json> <descriptor-policy.yaml> <registration-policy.yaml> <workdir>

One kyverno test directory per case. A case starts from a valid descriptor (base "v2" or "v1" in cases.json),
applies its edits (`set`: dotted path -> value, `del`: dotted paths; a number in a path indexes a list), and says
whether the policy must admit ("pass"), refuse ("fail") or not evaluate it ("skip"). A refusal names the exact message: the CLI's own result
check compares only pass or fail, so the message is read from the MESSAGE column of
`kyverno test --detailed-results` and compared byte for byte with the one in cases.json `messages`.
`result: error` is an evaluation error (the JSON text does not parse; `errPrefix` starts its message).
A case with `"policy": "registration"` is the CompositionDefinition `demo` with `labels`; its descriptor is case key `d` (the same
fields as a descriptor case, or null for none), served to the policy as a mocked ConfigMap demo-descriptor in the same
namespace, beside decoys that must not be found.
`raw` replaces descriptor.json with a literal string; `noKey` leaves the key out; `label` overrides the label value.
"""
import copy, json, os, re, subprocess, sys

cases_file, policy_descriptor, policy_registration, work = sys.argv[1:5]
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
    reg = c.get("policy") == "registration"
    DESC_LABEL = "krateo.io/blueprint-descriptor"

    def descriptor_cm(dc, name, ns):
        """The ConfigMap a descriptor case (or the registration case's `d`) describes."""
        doc = copy.deepcopy(spec["bases"][dc.get("base", "v2")])
        for p, v in dc.get("set", {}).items():
            edit(doc, p, v)
        for p in dc.get("del", []):
            edit(doc, p, delete=True)
        raw = dc["raw"] if "raw" in dc else json.dumps(doc, separators=(",", ":"))
        labels = {} if dc.get("label") is False else {DESC_LABEL: dc.get("label", "true")}
        out = {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": name, "namespace": ns}}
        if labels:
            out["metadata"]["labels"] = labels
        if not dc.get("noKey"):
            out["data"] = {"descriptor.json": raw}
        return out

    if reg:
        # The CompositionDefinition demo in krateo-system; its descriptor is ConfigMap demo-descriptor in the same
        # namespace (case key `d`, absent when null). Decoys: a good descriptor named for another CompositionDefinition
        # and a demo-descriptor in another namespace, which must never be found for this one.
        res = {"apiVersion": "core.krateo.io/v1alpha1", "kind": "CompositionDefinition", "metadata": {"name": "demo", "namespace": "krateo-system"},
               "spec": {"chart": {"url": "oci://example.com/demo", "version": "1.0.0"}}}
        if c.get("labels"):
            res["metadata"]["labels"] = c["labels"]
        resources = [descriptor_cm({}, "other-descriptor", "krateo-system"), descriptor_cm(c.get("elsewhere", {"raw": "x"}), "demo-descriptor", "other")]
        if c.get("d") is not None:
            resources.append(descriptor_cm(c["d"], "demo-descriptor", "krateo-system"))
        open(os.path.join(d, "context.yaml"), "w").write(json.dumps({
            "apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Context", "metadata": {"name": "context"},
            "spec": {"resources": resources}}))
        kind, polname, pol, rname = "CompositionDefinition", "krateo-blueprint-contract-registration", policy_registration, "demo"
    else:
        res = descriptor_cm(c, "descriptor-test", "krateo-system")
        kind, polname, pol, rname = "ConfigMap", "krateo-blueprint-descriptor", policy_descriptor, "descriptor-test"
    open(os.path.join(d, "resource.yaml"), "w").write(json.dumps(res))
    open(os.path.join(d, "policy.yaml"), "w").write(open(pol).read())
    want = c["result"]
    open(os.path.join(d, "kyverno-test.yaml"), "w").write(json.dumps({
        "apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Test", "metadata": {"name": c["name"]},
        "policies": ["policy.yaml"], "resources": ["resource.yaml"], **({"context": "context.yaml"} if reg else {}),
        "results": [{"policy": polname, "isValidatingPolicy": True, "kind": kind,
                     "resources": [rname], "result": want}]}))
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
