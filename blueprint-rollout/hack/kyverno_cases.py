#!/usr/bin/env python3
"""Builds and runs the kyverno CLI cases for the blueprint-rollout policy.

usage: kyverno_cases.py <cases.json> <policy-native.yaml> <policy-previous.yaml> <workdir> <record-native.yaml> <record-previous.yaml>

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

cases_file, native, previous, work, rec_native, rec_previous = sys.argv[1:7]
spec = json.load(open(cases_file))
# The cap on blueprints changed by one write (generated: 202 blueprints are too many for the JSON file). CAP is the chart's default.
CAP = 200
if os.path.basename(cases_file) == "cases.json":
    _old = {}
    for _i in range(CAP + 2):
        _old["bp%04d.stage" % _i] = "platform"
        _old["bp%04d.last-test" % _i] = "Passed;run-1;2026-12-01T10:00:00Z"
    for _n, _res in ((CAP, "pass"), (CAP + 1, "fail")):
        _new = dict(_old)
        for _i in range(_n):
            _new["bp%04d.last-test" % _i] = "Passed;run-2;2026-12-02T10:00:00Z"
        _case = {"name": "cap-%s-%d-changed-in-one-write" % ("pass" if _res == "pass" else "fail", _n), "user": "platform", "op": "UPDATE",
                 "old": _old, "new": _new, "result": _res}
        if _res == "fail":
            _case["msg"] = {"kind": "cap", "args": {"n": _n, "cap": CAP}}
        spec["cases"].append(_case)
NS, NAME = "krateo-system", "blueprint-rollout"
BG = "system:serviceaccount:kyverno:kyverno-background-controller"
USERS = {
    "approver": {"username": "ops-admin", "groups": ["admins", "krateo:loa:2", "system:authenticated"]},
    "member": {"username": "alice", "groups": ["tenants", "system:authenticated"]},
    "nogroups": {"username": "alice"},
    "platform": {"username": BG, "groups": ["system:serviceaccounts", "system:serviceaccounts:kyverno"]},
    "platform-approver": {"username": BG, "groups": ["admins", "system:serviceaccounts"]},
    "admin-a": {"username": "admin-a", "groups": ["admins", "krateo:loa:2", "system:authenticated"]},
    "admin-b": {"username": "admin-b", "groups": ["admins", "krateo:loa:2", "system:authenticated"]},
    "admin-b-nolevel": {"username": "admin-b", "groups": ["admins", "system:authenticated"]},
    "admin-b-agent-gold": {"username": "admin-b", "groups": ["admins", "krateo:loa:2", "krateo:principal:delegated", "system:authenticated"]},
    "definition-writer": {"username": "system:serviceaccount:krateo-definition-writer:definition-writer", "groups": ["admins", "krateo:loa:2", "system:serviceaccounts", "system:authenticated"]},
    "admin-b-agent": {"username": "admin-b", "groups": ["admins", "krateo:principal:delegated", "system:authenticated"]},
    "approver-agent": {"username": "ops-admin", "groups": ["admins", "krateo:principal:delegated", "system:authenticated"]},
    "other-sa": {"username": "system:serviceaccount:other:kyverno-background-controller",
                 "groups": ["system:serviceaccounts"]},
}
# The exact messages: a contract with the portal. Copied, not derived from the policy.
MSG = {
    "cap": "blueprint-rollout: this write changes more blueprints than one write may change (maxChangedBlueprints). Split it into several writes.",
    "unknown": "blueprint-rollout: a stage is not one of platform, selected or all; use one of those.",
    "lower": "blueprint-rollout: lowering the stage of a blueprint is not allowed (platform, then selected, then all; never back). Withdrawing a blueprint is not supported yet.",
    "remove": "blueprint-rollout: removing the stage of a blueprint is not allowed. Withdrawing a blueprint is not supported yet.",
    "raise": "blueprint-rollout: the stage of a blueprint can be raised only after a second admin approved a version that passed the sandbox test (last-test Passed and tested-digest equal to the approved digest).",
    "empty": "blueprint-rollout: stage selected needs at least one tenant.",
    "missing": "blueprint-rollout: a tenant added to a blueprint does not exist. Check the tenant names, or create the tenant first.",
    "dropped": "blueprint-rollout: removing tenants from a rollout is not allowed. Withdrawing a blueprint is not supported yet.",
    "platform-only-values": "blueprint-rollout: tested-values-typed and tested-values-chart are written by the platform only.",
    "platform-only": "blueprint-rollout: last-test, tested-digest and tested-contract are written by the platform only.",
    "approvers": "blueprint-rollout: only rollout approvers can change a blueprint's stage or tenants.",
}
# The rule number each record-guard message ends with ("[rule 18b]") is READ from the rendered policy, never written here: every violation
# is `["<number>\u0001blueprint-rollout: " + variables.name + ": <text>"]`, and the text of RMSG is looked up by what follows the name.
RNUM = []  # (compiled pattern of the text after the name, rule number); a variable part of a message (" + variables.x + ") matches any text
for _m in re.finditer(r'\["(\d+[a-z]?)\\u0001blueprint-rollout: " \+ variables\.name \+ ": (.*?)"\] : \[\]', open(rec_native).read()):
    _parts = re.split(r'" \+ [^"]*? \+ "', _m.group(2))
    RNUM.append((re.compile("^" + "(?:.+)".join(re.escape(x.replace('\\"', '"')) for x in _parts) + "$", re.S), _m.group(1)))
def rule_suffix(expected, name):
    prefix = "blueprint-rollout: %s: " % name
    if not expected.startswith(prefix):
        return None
    nums = {n for rx, n in RNUM if rx.match(expected[len(prefix):])}
    return " [rule %s]" % next(iter(nums)) if len(nums) == 1 else None
# The record guard's messages, likewise copied.
RMSG = {
    "same-version": "blueprint-rollout: {name}: a version that was approved keeps its digest; a different build needs a new chart.version.",
    "reserved": "blueprint-rollout: {name}: the name is used by a platform component and cannot be registered as a blueprint; register it under another name.",
    "reg-by": "blueprint-rollout: {name}: registered.by must be the username of the person registering.",
    "reg-at": "blueprint-rollout: {name}: registered.at is required when a blueprint is registered.",
    "created-approved": "blueprint-rollout: {name}: a blueprint cannot be created already approved; approve a validated record.",
    "immutable": "blueprint-rollout: {name}: registered.by, registered.at and chart.url cannot be changed after registration.",
    "create-chart-by": "blueprint-rollout: {name}: chart.by must be the username of the person registering, as registered.by is.",
    "create-chart-at": "blueprint-rollout: {name}: chart.at is required when a blueprint is registered.",
    "chart-by": "blueprint-rollout: {name}: chart.by must be the username of the person submitting this version.",
    "chart-at": "blueprint-rollout: {name}: chart.at must be set to the time this version is submitted.",
    "chart-meta": "blueprint-rollout: {name}: chart.by and chart.at change only together with chart.version, chart.digest, chart.metering or chart.usage.",
    "val-together": "blueprint-rollout: {name}: validated.version, validated.digest, validated.by and validated.at are written together.",
    "val-by": "blueprint-rollout: {name}: validated.by must be the username of the person validating.",
    "app-together": "blueprint-rollout: {name}: approved.by, approved.at, approved.version and approved.digest are written together and cannot be removed.",
    "stepup": "krateo:step-up-required acr=gold capability=blueprint.record.decide; Approving or rejecting a blueprint version",
    "sub-alone": "blueprint-rollout: {name}: approved.submittedBy changes only together with an approval.",
    "sub-chart-by": "blueprint-rollout: {name}: approved.submittedBy must be chart.by, the person who submitted the version approved.",
    "rej-shape": "blueprint-rollout: {name}: rejected.by, at, version, digest and reason are written together; the reason is plain text of 10 to 500 characters.",
    "rej-who": "blueprint-rollout: {name}: only a rollout approver other than the submitter can reject a version, and rejected.by is the person rejecting.",
    "rej-current": "blueprint-rollout: {name}: rejected.version and rejected.digest must be the version and the pin of this record.",
    "rej-approved": "blueprint-rollout: {name}: a version that was approved cannot be rejected.",
    "rej-change": "blueprint-rollout: {name}: rejected.* are added as a whole rejection and removed only by a new submission.",
    "rej-approve": "blueprint-rollout: {name}: a rejected version cannot be approved; it has to be submitted again first.",
    "group-reserved": "blueprint-rollout: {name}: chart.groups and approved.groups cannot name {group}, a group of the platform or of a system component.",
    "app-group": "blueprint-rollout: {name}: only rollout approvers can approve a blueprint version.",
    "app-by": "blueprint-rollout: {name}: approved.by must be the username of the person approving.",
    "four-eyes": "blueprint-rollout: {name}: a version must be approved by a second admin, not the one who submitted it.",
    "app-match": "blueprint-rollout: {name}: the approved version and digest must be the validated ones, and the validated digest must be the record's chart digest.",
    "metering": "blueprint-rollout: {name}: chart.metering must be adapter or host.",
    "usage": "blueprint-rollout: {name}: chart.usage must be a compact JSON array of 1 to 200 {{\"name\",\"unit\",\"kind\"}} objects (kind gauge, capacity or counter), sorted by name with no name twice.",
    "app-usage": "blueprint-rollout: {name}: approved.usage must be the chart.usage of the version approved (absent means none).",
    "app-usage-alone": "blueprint-rollout: {name}: approved.usage changes only together with an approval.",
    "app-usage-value": "blueprint-rollout: {name}: approved.usage must be a compact JSON array of 1 to 200 {{\"name\",\"unit\",\"kind\"}} objects (kind gauge, capacity or counter), sorted by name with no name twice.",
    "app-metering": "blueprint-rollout: {name}: approved.metering must be the chart.metering of the version approved (absent means host).",
    "app-metering-alone": "blueprint-rollout: {name}: approved.metering changes only together with an approval.",
    "app-metering-value": "blueprint-rollout: {name}: approved.metering must be adapter or host.",
    "contract-version": "blueprint-rollout: {name}: contract.version must be v2, or absent for a blueprint that has not opted in.",
    "app-typed": "blueprint-rollout: {name}: the typed sandbox values changed after the test passed; test again before approving (tested-values-typed must equal the current values).",
    "app-contract": "blueprint-rollout: {name}: this blueprint has opted in to the blueprint contract (contract.version v2) and the sandbox test did not prove it for this digest (tested-contract v2 is required).",
    "pin-url": "blueprint-rollout: {name}: chart.url must be oci://<host>/<path>/<chart> or https://<host>/<path>/<chart> (a Helm repository URL and the chart's name); plain http:// is not accepted.",
    "pin-mix": "blueprint-rollout: {name}: an oci:// chart is pinned by chart.digest (the manifest digest) and an https:// chart by chart.archiveDigest (the sha256 of its .tgz); the two are never mixed.",
    "pin-digest": "blueprint-rollout: {name}: the chart's pin digest (chart.digest for oci://, chart.archiveDigest for https://) must be sha256: followed by 64 lowercase hex characters.",
    "gate-shape": "blueprint-rollout: {name}: chart.gate does not have the format fixed by rule 30 in docs/blueprint-rollout.md (compact JSON, sorted, keys in order, a plain label of 1 to 160 characters, at most 30000 characters in all).",
    "groups-shape": "blueprint-rollout: {name}: chart.groups must be a compact JSON array of 1 to 100 group/plural names, sorted, none twice, none in composition.krateo.io.",
    "gate-gone": "blueprint-rollout: {name}: The approved version declares critical actions, but this version doesn't say whether it has any. Submit it again; if it has none any more, that has to be stated with an empty list, which needs an up-to-date portal.",
    "gate-forbidden": "blueprint-rollout: {name}: a gate cannot name the core group, rbac.authorization.k8s.io, admissionregistration.k8s.io, apiextensions.k8s.io, or a * in a group or resource.",
    "gate-verbs": "blueprint-rollout: {name}: a gate can name only the verbs create, update, patch, delete, deletecollection and connect.",
    "gate-uncovered": "blueprint-rollout: {name}: a gate can restrict only what its capability grants: every verb of every operation must be named by one of the capability's covers.",
    "resource-shape": "blueprint-rollout: {name}: chart.resource and approved.resource must be the plural of a kind: lower-case letters and digits, at most 63.",
    "gate-level": "blueprint-rollout: {name}: a gate's acr is not a level of the platform (gatedActions.levels).",
    "gate-outside": "blueprint-rollout: {name}: a gate can name only the blueprint's own kind (chart.resource) or a CRD the chart ships (chart.groups, group/plural); approved.* for approved.gate.",
    "app-gate-shape": "blueprint-rollout: {name}: approved.gate, approved.groups and approved.resource must have the shapes of chart.gate, chart.groups and chart.resource.",
    "app-gate-alone": "blueprint-rollout: {name}: approved.gate, approved.groups and approved.resource change only together with an approval.",
    "app-gate": "blueprint-rollout: {name}: approved.gate, approved.groups and approved.resource must be those of the version approved (absent means none).",
    "console-shape": "blueprint-rollout: {name}: chart.console and approved.console must be a compact JSON object with a clientId (letters, digits, dot, underscore and hyphen, at most 63) and a requiresAcr; see rule 63 in docs/blueprint-rollout.md.",
    "console-level": "blueprint-rollout: {name}: a console's requiresAcr is not a level of the platform (gatedActions.levels).",
    "app-console-alone": "blueprint-rollout: {name}: approved.console changes only together with an approval.",
    "app-console": "blueprint-rollout: {name}: approved.console must be the chart.console of the version approved (absent means none).",
    "sub-other": "blueprint-rollout: {name}: this version is waiting for a decision and was submitted by someone else, and an undecided submission is changed by its submitter. Reject it first, with a reason, then submit the new version.",
    "ins-create": "blueprint-rollout: {name}: a record starts with no install decision; install.* are written later, on a record that exists.",
    "ins-never": "blueprint-rollout: {name}: this account never writes install.*; installing and removing a blueprint is a person's decision.",
    "ins-approver": "blueprint-rollout: {name}: only rollout approvers, acting in their own name and not through a delegated credential, can change install.*.",
    "ins-set": "blueprint-rollout: {name}: install.state, install.by, install.at, install.presentBy and install.presentAt are written together; install.* are removed only all together.",
    "ins-shape": "blueprint-rollout: {name}: install.state is present or removed; install.upgradePolicy is Manual or Automatic; install.targets is a sorted JSON array of at most 64 names with no spaces; install.at and install.presentAt are UTC times.",
    "ins-stamp": "blueprint-rollout: {name}: install.by must be the username of the person writing, and install.at a new time.",
    "ins-alone": "blueprint-rollout: {name}: install.by, install.at, install.presentBy and install.presentAt change only together with install.state, install.upgradePolicy or install.targets.",
    "ins-present": "blueprint-rollout: {name}: install.presentBy and install.presentAt are written only when the blueprint becomes present, by the person who makes it present; a repeated present leaves them as they were.",
    "ins-other": "blueprint-rollout: {name}: removing a blueprint, removing a target and moving every customer on each new approval (Automatic) need an approver other than the one who made it present, and Automatic only on a blueprint that is already present and never on the write that makes it present.",
    "ins-approval": "blueprint-rollout: {name}: only an approved version can be made present.",
    "close-frozen": "blueprint-rollout: {name}: A removed blueprint can't get a new version. Offer it again first.",
    "app-test": "blueprint-rollout: {name}: the sandbox test has not passed for this digest (last-test Passed and tested-digest equal to the approved digest are required).",
}
defaults = spec["defaults"]
# The examples file the registrar and the portal test against (tests/gate-examples.json): each must be carried, as written, by an admitted case.
_exf = os.path.join(os.path.dirname(os.path.abspath(cases_file)), "..", "gate-examples.json")
if os.path.basename(cases_file) == "cases.json" and os.path.exists(_exf):
    for _n, _v in json.load(open(_exf))["examples"].items():
        # The portal writes these with jq, sorted keys: jq's own output of each gate must be the example itself.
        if _v and _v.get("chart.gate"):
            _jq = subprocess.run(["jq", "-cjS", "."], input=_v["chart.gate"], capture_output=True, text=True, check=True).stdout
            if _jq != _v["chart.gate"]:
                print("FAIL  gate-examples.json: %s is not what jq -cS writes" % _n); sys.exit(1)
        if _v and not any(c["result"] == "pass" and all((c.get("new") or {}).get(k2) == v2 for k2, v2 in _v.items()) for c in spec["cases"]):
            print("FAIL  gate-examples.json: %s is not carried by any admitted case" % _n); sys.exit(1)
    # The earlier key order, accepted for a transition: each example is NOT what jq -cS writes and is carried by an admitted case.
    for _n, _v in json.load(open(_exf))["acceptedEarlierOrder"]["examples"].items():
        if subprocess.run(["jq", "-cjS", "."], input=_v["chart.gate"], capture_output=True, text=True, check=True).stdout == _v["chart.gate"]:
            print("FAIL  gate-examples.json: %s is not in the earlier order" % _n); sys.exit(1)
        if not any(c["result"] == "pass" and all((c.get("new") or {}).get(k2) == v2 for k2, v2 in _v.items()) for c in spec["cases"]):
            print("FAIL  gate-examples.json: %s is not carried by any admitted case" % _n); sys.exit(1)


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
    is_rec = c.get("policy") == "record"
    previous_mode = op == "UPDATE" and not c.get("native")
    nat, prev = (rec_native, rec_previous) if is_rec else (native, previous)
    with open(os.path.join(d, "policy.yaml"), "w") as f:
        f.write(open(prev if previous_mode else nat).read())
    if is_rec:
        name, ns = c.get("object", "blueprint-record-web"), c.get("namespace", defaults["recordNamespace"])
    else:
        name, ns = c.get("object", NAME), c.get("namespace", NS)
    # The object the CLI is given: new for CREATE and UPDATE, old for DELETE.
    data = c["old"] if op == "DELETE" else c["new"]
    res = cm(name, ns, data)
    if c.get("binary"):
        res["binaryData"] = {"x": "AAAA"}
    dump(os.path.join(d, "resource.yaml"), res)
    ctx = [{"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": "tenant-" + t, "labels": {"krateo.io/tenant-user": t}}}
           for t in c.get("tenants", defaults["tenants"])]
    for svc, rv in c.get("records", defaults["records"]).items():
        ctx.append(cm(defaults["recordPrefix"] + svc, c.get("recordNamespace", defaults["recordNamespace"]), {"name": svc, "approved.digest": rv}))
    if is_rec:
        ctx = []
        if "rollout" in c:
            ctx.append(cm(NAME, NS, c["rollout"]))
        if "typed" in c:  # the typed sandbox values of the blueprint (blueprint-sandbox valuesGuard)
            ctx.append(cm("blueprint-sandbox-values-web", defaults.get("valuesNamespace", "krateo-blueprint-sandbox-values"), {"values.yaml": c["typed"]}))
        if previous_mode:
            ctx.append(cm("previous-record", defaults["recordNamespace"], c["old"]))
    elif previous_mode:
        ctx.append(cm(NAME + "-previous", NS, c["old"]))
    dump(os.path.join(d, "context.yaml"), {"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Context",
                                           "metadata": {"name": "context"}, "spec": {"resources": ctx}})
    dump(os.path.join(d, "userinfo.yaml"), {"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "UserInfo",
                                            "metadata": {"name": "user"}, "userInfo": USERS[c["user"]]})
    want = c["result"]
    dump(os.path.join(d, "kyverno-test.yaml"), {
        "apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Test", "metadata": {"name": c["name"]},
        "policies": ["policy.yaml"], "resources": ["resource.yaml"], "context": "context.yaml", "userinfo": "userinfo.yaml",
        "results": [{"policy": "krateo-blueprint-record" if is_rec else "krateo-blueprint-rollout", "isValidatingPolicy": True, "kind": "ConfigMap",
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
        expected = (RMSG if is_rec else MSG)[c["msg"]["kind"]].format(**c["msg"]["args"])
        if is_rec:  # every refusal of the record guard ends with the number of the rule that refused
            suffix = rule_suffix(expected, c["msg"]["args"].get("name", ""))
            if suffix is None:
                problems.append("no single rule number found in the policy for this message: %r" % expected)
            else:
                expected += suffix
        if message != expected:
            problems.append("message\n   want: %r\n   got:  %r" % (expected, message))
        if message and "planted-" in message:  # a refusal names the field and the reason, never the value that was entered
            problems.append("a planted value is in the message: %r" % message)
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
