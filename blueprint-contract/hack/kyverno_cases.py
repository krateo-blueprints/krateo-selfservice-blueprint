#!/usr/bin/env python3
"""Builds and runs the kyverno CLI cases for the blueprint-contract policy.

usage: kyverno_cases.py <cases.json> <descriptor-policy.yaml> <registration-policy.yaml> <workdir> [<registration-policy-record-disabled.yaml>]

One kyverno test directory per case. A descriptor case starts from a valid descriptor (base "v2" in cases.json, written as block
YAML), applies its edits (`set`: dotted path -> value, `del`: dotted paths; a number in a path indexes a list), and says
whether the policy must admit ("pass"), refuse ("fail") or leave it out of scope ("skip": the CLI reports Excluded, the webhook selectors). A refusal names the exact message:
the CLI's own result check compares only pass or fail, so the message is read from the MESSAGE column of
`kyverno test --detailed-results` and compared byte for byte with the one in cases.json `messages`.
`result: error` is an evaluation error (malformed YAML; `errPrefix` starts its message). `raw` replaces the descriptor
text, `doc` the document; `noKey` leaves the data key out; `label` overrides the label value.

A case with `"policy": "registration"` is the CompositionDefinition `demo` (with `labels` and `chart`), served to the policy
with mocked context: its descriptor `d` (the fields of a descriptor case; null for none) as ConfigMap
demo-blueprint-descriptor in the same namespace, and its record `rec` ({url, version}; null for none) as ConfigMap
blueprint-record-demo in the record namespace, beside decoys that must not be found. `"recordDisabled": true` runs the case
against the registration policy rendered with record.enabled=false (the fifth argument).
"""
import copy, json, os, re, subprocess, sys

cases_file, policy_descriptor, policy_registration, work = sys.argv[1:5]
policy_registration_norecord = sys.argv[5] if len(sys.argv) > 5 else None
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


def yaml_block(v, ind=0):
    """The document as block YAML (what a chart's toYaml writes): strings are JSON-quoted, which is valid YAML."""
    pad = " " * ind
    if isinstance(v, dict):
        out = []
        for k, x in v.items():
            if isinstance(x, (dict, list)) and x:
                out.append("%s%s:\n%s" % (pad, k, yaml_block(x, ind + 2)))
            else:
                out.append("%s%s: %s" % (pad, k, json.dumps(x)))
        return "\n".join(out)
    if isinstance(v, list):
        out = []
        for x in v:
            if isinstance(x, (dict, list)) and x:
                inner = yaml_block(x, ind + 2).lstrip(" ")
                out.append("%s- %s" % (pad, inner))
            else:
                out.append("%s- %s" % (pad, json.dumps(x)))
        return "\n".join(out)
    return pad + json.dumps(v)


DESC_LABEL = "krateo.io/blueprint-descriptor"
KEY = "blueprintContract.yaml"
RECNS = "krateo-blueprint-records"
CDCHART = {"url": "oci://ghcr.io/example/charts/demo", "version": "1.0.0"}


def descriptor_cm(dc, name, ns):
    """The ConfigMap a descriptor case (or the registration case's `d`) describes."""
    doc = copy.deepcopy(spec["bases"]["v2"])
    if "doc" in dc:
        doc = dc["doc"]
    for p, v in dc.get("set", {}).items():
        edit(doc, p, v)
    for p in dc.get("del", []):
        edit(doc, p, delete=True)
    raw = dc["raw"] if "raw" in dc else yaml_block(doc) + "\n"
    out = {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": name, "namespace": ns}}
    if dc.get("label") is not False:
        out["metadata"]["labels"] = {DESC_LABEL: dc.get("label", "true")}
    if not dc.get("noKey"):
        out["data"] = {KEY: raw}
    return out


def record_cm(name, ns, url, version):
    return {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": name, "namespace": ns},
            "data": {"chart.url": url, "chart.version": version, "chart.digest": "sha256:" + "a" * 64}}


for i, c in enumerate(spec["cases"]):
    d = os.path.join(work, "c%02d" % i)
    os.makedirs(d)
    reg = c.get("policy") == "registration"
    if reg:
        # The CompositionDefinition demo in krateo-system. Its descriptor is ConfigMap demo-blueprint-descriptor in the same
        # namespace (case key `d`, absent when null) and its record is blueprint-record-demo in the record namespace
        # (case key `rec`, {url, version}; absent when null; default: the chart the CompositionDefinition installs).
        # Decoys that must never be found for it: another blueprint's descriptor and record, and same-named ones in
        # another namespace.
        chart = dict(CDCHART, **c.get("chart", {}))
        res = {"apiVersion": "core.krateo.io/v1alpha1", "kind": "CompositionDefinition",
               "metadata": {"name": "demo", "namespace": "krateo-system"}, "spec": {"chart": chart}}
        if c.get("labels"):
            res["metadata"]["labels"] = c["labels"]
        resources = [descriptor_cm({}, "other-blueprint-descriptor", "krateo-system"),
                     descriptor_cm(c.get("elsewhere", {"raw": "x"}), "demo-blueprint-descriptor", "other"),
                     record_cm("blueprint-record-other", RECNS, "oci://ghcr.io/example/charts/demo", "1.0.0"),
                     record_cm("blueprint-record-demo", "other", "oci://ghcr.io/example/charts/demo", "1.0.0")]
        if c.get("d", {}) is not None:
            resources.append(descriptor_cm(c.get("d", {}), "demo-blueprint-descriptor", "krateo-system"))
        rec = c.get("rec", {})
        if rec is not None:
            resources.append(record_cm("blueprint-record-demo", RECNS, rec.get("url", CDCHART["url"]), rec.get("version", CDCHART["version"])))
        open(os.path.join(d, "context.yaml"), "w").write(json.dumps({
            "apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Context", "metadata": {"name": "context"},
            "spec": {"resources": resources}}))
        kind, polname, pol, rname = "CompositionDefinition", "krateo-blueprint-contract-registration", (policy_registration_norecord if c.get("recordDisabled") else policy_registration), "demo"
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
    elif want == "skip" and message != "Excluded":
        problems.append("an object outside the policy's selectors was evaluated: %r" % message)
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
