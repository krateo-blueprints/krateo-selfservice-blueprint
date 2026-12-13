#!/usr/bin/env python3
"""Builds and runs the kyverno CLI cases for the blueprint-rollout policy.

usage: kyverno_cases.py <cases.json> <policy-native.yaml> <policy-previous.yaml> <workdir> <record-native.yaml> <record-previous.yaml> <index-native.yaml> <index-previous.yaml>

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

cases_file, native, previous, work, rec_native, rec_previous, idx_native, idx_previous = sys.argv[1:9]
spec = json.load(open(cases_file))
NS, NAME = "krateo-system", "blueprint-rollout"
BG = "system:serviceaccount:kyverno:kyverno-background-controller"
USERS = {
    "approver": {"username": "ops-admin", "groups": ["admins", "system:authenticated"]},
    "member": {"username": "alice", "groups": ["tenants", "system:authenticated"]},
    "nogroups": {"username": "alice"},
    "platform": {"username": BG, "groups": ["system:serviceaccounts", "system:serviceaccounts:kyverno"]},
    "platform-approver": {"username": BG, "groups": ["admins", "system:serviceaccounts"]},
    "admin-a": {"username": "admin-a", "groups": ["admins", "system:authenticated"]},
    "admin-b": {"username": "admin-b", "groups": ["admins", "system:authenticated"]},
    "index-writer": {"username": "system:serviceaccount:krateo-system:cmp-usage-collector-index-writer",
                     "groups": ["system:serviceaccounts", "system:serviceaccounts:krateo-system"]},
    "other-writer-sa": {"username": "system:serviceaccount:krateo-system:cmp-usage-collector-other",
                        "groups": ["system:serviceaccounts"]},
    "cluster-admin": {"username": "kubernetes-admin", "groups": ["system:masters", "system:authenticated"]},
    "namespace-controller": {"username": "system:serviceaccount:kube-system:namespace-controller",
                             "groups": ["system:serviceaccounts", "system:authenticated"]},
    "other-sa": {"username": "system:serviceaccount:other:kyverno-background-controller",
                 "groups": ["system:serviceaccounts"]},
}
# The exact messages: a contract with the portal. Copied, not derived from the policy.
MSG = {
    "unknown": "blueprint-rollout: {name}: unknown stage {new}; use platform, selected or all.",
    "lower": "blueprint-rollout: {name}: lowering the stage from {old} to {new} is not allowed. Withdrawing a blueprint is not supported yet.",
    "remove": "blueprint-rollout: {name}: removing the stage is not allowed. Withdrawing a blueprint is not supported yet.",
    "raise": "blueprint-rollout: {name}: the stage can be raised only after a second admin approved a version that passed the sandbox test (last-test Passed and tested-digest equal to the approved digest).",
    "empty": "blueprint-rollout: {name}: stage selected needs at least one tenant.",
    "missing": "blueprint-rollout: {name}: these tenants do not exist: {names}.",
    "dropped": "blueprint-rollout: {name}: removing tenants from a rollout is not allowed: {names}. Withdrawing a blueprint is not supported yet.",
    "platform-only": "blueprint-rollout: {name}: last-test, tested-digest and tested-contract are written by the platform only.",
    "approvers": "blueprint-rollout: only rollout approvers can change a blueprint's stage or tenants.",
}
# The record guard's messages, likewise copied.
RMSG = {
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
    "app-contract": "blueprint-rollout: {name}: this blueprint has opted in to the blueprint contract (contract.version v2) and the sandbox test did not prove it for this digest (tested-contract v2 is required).",
    "app-test": "blueprint-rollout: {name}: the sandbox test has not passed for this digest (last-test Passed and tested-digest equal to the approved digest are required).",
}
# The image index guard's messages, likewise copied.
IMSG = {
    "foreign": "blueprint-images: the image index writer can change image indexes only, and {name} is not one.",
    "no-record": "blueprint-images: {name}: there is no blueprint record for this index; an index can be created only for a registered blueprint.",
    "meter-mismatch": "blueprint-images: {name}: metering must equal the blueprint record's approved.metering ({rec}), absent meaning host.",
    "unapproved": "blueprint-images: {name}: the blueprint record has no approval yet; an image index follows an approved version.",
    "writer": "blueprint-images: {name}: only the blueprint image index writer can change an image index.",
    "delete": "blueprint-images: {name}: an image index cannot be deleted.",
    "keys": "blueprint-images: {name}: the only keys are metering and sha256-<64 hex digits> (a chart digest with - for :), and there is no binaryData.",
    "metering": "blueprint-images: {name}: metering must be adapter or host.",
    "images": "blueprint-images: {name}: the image digests of a chart are sha256:<64 hex digits> entries separated by commas, with no spaces.",
    "key-removed": "blueprint-images: {name}: a chart digest cannot be removed from an image index: {names}.",
    "image-removed": "blueprint-images: {name}: image digests cannot be removed from an image index: {names}.",
    "not-approved": "blueprint-images: {name}: a chart digest can be added only when it is the approved digest of the blueprint record: {names}.",
    "p-no-anchor": "blueprint-images: {name}: the platform anchor pods krateo-system/installer is missing or reports no status.platformImages.digests, so the platform image index cannot be written.",
    "p-wrong": "blueprint-images: {name}: an image digest can be added only when pods krateo-system/installer reports it in status.platformImages.digests: {names}.",
    "t-writer": "blueprint-images: {name}: only the blueprint image index writer can change an image index.",
    "t-delete": "blueprint-images: {name}: a tenant image index cannot be deleted while its tenant exists.",
    "t-keys": "blueprint-images: {name}: the only keys are blueprint names, and there is no binaryData.",
    "t-images": "blueprint-images: {name}: the image digests of a blueprint are sha256:<64 hex digits> entries separated by commas, with no spaces.",
    "t-key-removed": "blueprint-images: {name}: a blueprint cannot be removed from a tenant image index: {names}.",
    "t-image-removed": "blueprint-images: {name}: image digests cannot be removed from a tenant image index: {names}.",
    "t-unregistered": "blueprint-images: {name}: a tenant image index can name only a registered blueprint: {names}.",
    "p-meter": "blueprint-images: {name}: the platform image index is host-metered: metering must be host.",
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
    is_idx = c.get("policy") == "index"
    is_rec = c.get("policy") == "record"
    previous_mode = op == "UPDATE" and not c.get("native")
    nat, prev = (idx_native, idx_previous) if is_idx else (rec_native, rec_previous) if is_rec else (native, previous)
    with open(os.path.join(d, "policy.yaml"), "w") as f:
        f.write(open(prev if previous_mode else nat).read())
    if is_idx:
        name, ns = c.get("object", "blueprint-images-web"), c.get("namespace", defaults["recordNamespace"])
    elif is_rec:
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
    if is_idx:
        ctx = [{"apiVersion": "v1", "kind": "Namespace", "metadata": dict(
            {"name": defaults["recordNamespace"]}, **({"deletionTimestamp": "2026-12-05T10:00:00Z"} if c.get("terminating") else {}))}]
        # Tenant namespaces, for the tenant index's DELETE rule: labelled with the tenant's username, as the platform does.
        for t in c.get("tenantNamespaces", []):
            ctx.append({"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": "tenant-" + t, "labels": {"krateo.io/tenant-user": t}}})
        for t in c.get("terminatingTenantNamespaces", []):
            ctx.append({"apiVersion": "v1", "kind": "Namespace", "metadata": {
                "name": "tenant-" + t, "labels": {"krateo.io/tenant-user": t}, "deletionTimestamp": "2026-12-05T10:00:00Z"}})
        for svc, dg in c.get("records", {"web": "sha256:" + "a" * 64}).items():
            rdata = {"approved.digest": dg} if dg else {"chart.url": "x"}
            if c.get("recordMetering") is not None:
                rdata["approved.metering"] = c["recordMetering"]
            if c.get("recordChartMetering") is not None:
                rdata["chart.metering"] = c["recordChartMetering"]
            ctx.append(cm("blueprint-record-" + svc, defaults["recordNamespace"], rdata))
        # The platform anchor: a Pod krateo-system/installer. "anchor" is the status it reports:
        # {"digests": [...]} is status.platformImages.digests, {"status": {...}} is a raw status, {} is a status without
        # platformImages; no "anchor" means the object does not exist. "decoy" adds another object of the anchor's
        # kind with a different digest list, which must never count.
        # An absent anchor still leaves one other object of the kind in the context: the CLI's list of a kind that has
        # none is an error, which a real cluster never raises.
        other = "sha256:" + "e" * 64
        objs = []
        if "anchor" in c:
            a = c["anchor"]
            st = a["status"] if "status" in a else {"platformImages": {"digests": a["digests"], "pods": 3, "missingImageID": 0}} if "digests" in a else {"other": 1}
            objs.append(("installer", st))
        else:
            objs.append(("not-the-anchor", {"platformImages": {"digests": [other], "pods": 1, "missingImageID": 0}}))
        if c.get("decoy"):
            objs.append(("decoy", {"platformImages": {"digests": ["sha256:" + "3" * 64], "pods": 1, "missingImageID": 0}}))
        for nm, st in objs:
            ctx.append({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": nm, "namespace": "krateo-system"}, "status": st})
        if previous_mode:
            ctx.append(cm("previous-index", defaults["recordNamespace"], c["old"]))
    elif is_rec:
        ctx = []
        if "rollout" in c:
            ctx.append(cm(NAME, NS, c["rollout"]))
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
        "results": [{"policy": "krateo-blueprint-image-index" if is_idx else "krateo-blueprint-record" if is_rec else "krateo-blueprint-rollout", "isValidatingPolicy": True, "kind": "ConfigMap",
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
        expected = (IMSG if is_idx else RMSG if is_rec else MSG)[c["msg"]["kind"]].format(**c["msg"]["args"])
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
