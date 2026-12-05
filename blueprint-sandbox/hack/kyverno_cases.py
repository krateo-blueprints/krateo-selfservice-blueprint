#!/usr/bin/env python3
"""Builds and runs the kyverno CLI cases for the blueprint-sandbox policies.

usage: kyverno_cases.py <cases.json> <rendered-dir> <workdir>

<rendered-dir> holds the policies as the chart renders them (see hack/kyverno-test.sh). One kyverno test directory
per case: the CLI evaluates one object, one user and one context per test. A case names the policy ("p"), the user,
the operation, what differs from the policy's base fixture, and the expected outcome. A denial asserts the exact
message: the CLI's own result check compares only pass or fail, so the message is read from the MESSAGE column of
`kyverno test --detailed-results` and compared byte for byte with the string in the case (copied there, never
derived from the policy). Generated and patched objects are compared by the CLI itself, field by field.

Case results: for the validating policies "pass" = admitted, "fail" = refused, "skip" = not evaluated. For the
deleting policies "pass" = the resource would be deleted, "fail" = it would not (the CLI's wording is "did not match").
"""
import copy, json, os, re, subprocess, sys

cases_file, rendered, work = sys.argv[1:4]
spec = json.load(open(cases_file))

BG = "system:serviceaccount:kyverno:kyverno-background-controller"
CLEANUP = "system:serviceaccount:kyverno:kyverno-cleanup-controller"
USERS = {
    "approver": {"username": "admin-a", "groups": ["admins", "system:authenticated"]},
    "tenant": {"username": "alice", "groups": ["tenants", "system:authenticated"]},
    "nogroups": {"username": "alice"},
    "platform": {"username": BG, "groups": ["system:serviceaccounts", "system:serviceaccounts:kyverno"]},
    "cleanup": {"username": CLEANUP, "groups": ["system:serviceaccounts", "system:serviceaccounts:kyverno"]},
    "runner-own": {"username": "system:serviceaccount:krateo-sandbox:sandbox-runner", "groups": ["system:serviceaccounts"],
                   "extra": {"authentication.kubernetes.io/pod-name": ["sandbox-runner-r1-abcde"]}},
    "runner-other-pod": {"username": "system:serviceaccount:krateo-sandbox:sandbox-runner", "groups": ["system:serviceaccounts"],
                         "extra": {"authentication.kubernetes.io/pod-name": ["sandbox-runner-r2-zzzzz"]}},
    "runner-no-pod": {"username": "system:serviceaccount:krateo-sandbox:sandbox-runner", "groups": ["system:serviceaccounts"]},
    "other-sa": {"username": "system:serviceaccount:other:kyverno-background-controller", "groups": ["system:serviceaccounts"]},
}
SBX, RECNS = "krateo-sandbox", "krateo-blueprint-records"
DIGEST = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
UID = "384d2486-3456-46a0-bb1d-243b581d43c0"
RID = "r384d24863456"


def dump(path, obj):  # JSON is YAML
    with open(path, "w") as f:
        json.dump(obj, f, indent=1)


def merged(base, over):
    """base with over applied: a null value in over removes the key; "*" replaces the whole map."""
    if over is None:
        return base
    if over.get("*") == "none":
        return {}
    out = dict(base)
    for k, v in over.items():
        if v is None:
            out.pop(k, None)
        else:
            out[k] = v
    return out


def record(kind, bp):
    d = {"chart.digest": DIGEST, "chart.version": "1.0.0", "chart.url": "oci://x/" + bp,
         "validated.digest": DIGEST, "validated.version": "1.0.0"}
    if kind == "unvalidated-digest":
        d["validated.digest"] = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    elif kind == "malformed-digest":
        d["chart.digest"] = d["validated.digest"] = "sha256:aaaa"
    elif kind == "unvalidated-version":
        d["validated.version"] = "0.9.0"
    elif kind == "unvalidated-missing":
        del d["validated.digest"]
    return d


def cm(name, ns, data=None, **meta):
    m = {"name": name, "namespace": ns}
    m.update({k: v for k, v in meta.items() if v})
    o = {"apiVersion": "v1", "kind": "ConfigMap", "metadata": m}
    if data is not None:
        o["data"] = data
    return o


def namespace(name, labels=None, annotations=None):
    m = {"name": name}
    if labels:
        m["labels"] = labels
    if annotations:
        m["annotations"] = annotations
    return {"apiVersion": "v1", "kind": "Namespace", "metadata": m}


def policy_file(c):
    return {"request": ("request-policy.yaml", "ValidatingPolicy"), "stamp": ("request-policy.yaml", "MutatingPolicy"),
            "namespace": ("namespace-guard.yaml", "ValidatingPolicy"), "reason": ("reason-guard.yaml", "ValidatingPolicy"), "run": ("run-policy.yaml", "GeneratingPolicy"),
            "writeback": ("writeback-cli.yaml", "MutatingPolicy"),
            "teardown": ("teardown-policy.yaml", "DeletingPolicy:krateo-sandbox-teardown"),
            "teardown-pods": ("teardown-policy.yaml", "DeletingPolicy:krateo-sandbox-teardown-pods")}[c["p"]]


def extract(path, want):
    """One policy document of a rendered file, by kind (or kind:name)."""
    kind, _, name = want.partition(":")
    for doc in open(path).read().split("\n---\n"):
        if re.search(r"^kind: %s$" % kind, doc, re.M) and (not name or re.search(r"^  name: %s$" % name, doc, re.M)):
            return re.sub(r"^# Source:.*\n", "", doc, flags=re.M)
    raise SystemExit("no %s in %s" % (want, path))


def generated(bp, uid, digest, requester):
    rid = "r" + uid.replace("-", "")[:12]
    ns = "bp-sbx-" + rid
    labels = {"krateo.io/sandbox-run-id": rid, "krateo.io/sandbox-blueprint": bp}
    return rid, [
        {"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": ns,
            "labels": dict(labels, **{"cleanup.kyverno.io/ttl": "2h", "pod-security.kubernetes.io/enforce": "baseline", "pod-security.kubernetes.io/warn": "restricted"}),
            "annotations": {"krateo.io/blueprint": bp, "krateo.io/tenant-username": "sandbox-test", "krateo.io/chart-digest": digest, "krateo.io/requested-by": requester}}},
        {"apiVersion": "v1", "kind": "ResourceQuota", "metadata": {"name": "sandbox-quota", "namespace": ns}, "spec": {"hard": {
            "pods": "20", "requests.cpu": "4", "requests.memory": "8Gi", "limits.cpu": "8", "limits.memory": "16Gi",
            "persistentvolumeclaims": "5", "requests.storage": "20Gi", "services.loadbalancers": "0", "services.nodeports": "0",
            "count/secrets": "50", "count/configmaps": "50"}}},
        {"apiVersion": "v1", "kind": "LimitRange", "metadata": {"name": "sandbox-limits", "namespace": ns}, "spec": {"limits": [
            {"type": "Container", "defaultRequest": {"cpu": "50m", "memory": "64Mi"}, "default": {"cpu": "500m", "memory": "512Mi"}}]}},
        {"apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy", "metadata": {"name": "default-deny", "namespace": ns},
         "spec": {"podSelector": {}, "policyTypes": ["Ingress", "Egress"]}},
        {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "RoleBinding", "metadata": {"name": "sandbox-runner", "namespace": ns},
         "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": "krateo-sandbox-runner"},
         "subjects": [{"kind": "ServiceAccount", "name": "sandbox-runner", "namespace": SBX}]},
        {"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": "sandbox-runner-" + rid, "namespace": SBX, "labels": labels},
         "spec": {"backoffLimit": 0, "activeDeadlineSeconds": 2700, "template": {"metadata": {"labels": labels}, "spec": {
             "serviceAccountName": "sandbox-runner", "restartPolicy": "Never",
             "securityContext": {"runAsNonRoot": True, "runAsUser": 100, "seccompProfile": {"type": "RuntimeDefault"}},
             "containers": [{"name": "runner", "image": "curlimages/curl:8.11.1", "command": ["sh", "/stub/run.sh"],
                 "env": [{"name": "BLUEPRINT", "value": bp}, {"name": "SLEEP", "value": "5"},
                         {"name": "NS", "valueFrom": {"fieldRef": {"fieldPath": "metadata.namespace"}}},
                         {"name": "POD", "valueFrom": {"fieldRef": {"fieldPath": "metadata.name"}}},
                         {"name": "JOB", "valueFrom": {"fieldRef": {"fieldPath": "metadata.labels['job-name']"}}}],
                 "securityContext": {"allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}},
                 "volumeMounts": [{"name": "stub", "mountPath": "/stub"}]}],
             "volumes": [{"name": "stub", "configMap": {"name": "sandbox-runner-stub"}}]}}}}]


def build(c, d):
    """Writes resource, context and expectations into d; returns (kind, resource name, result fields, multi-doc writer)."""
    p, bp = c["p"], c.get("bp", "web")
    ctx, extra, res = [], {}, None
    if p in ("request", "stamp", "run"):
        stamped = {"krateo.io/requested-by": "admin-a", "krateo.io/chart-digest": DIGEST, "krateo.io/chart-version": "1.0.0", "krateo.io/chart-url": "oci://x/" + bp}
        ann = merged(stamped if p != "stamp" else {}, c.get("annotations"))
        lab = merged({"cleanup.kyverno.io/ttl": "2h"} if p == "request" else {}, c.get("labels"))
        name = c.get("object", "run-" + bp)
        data = c.get("data", {"blueprint": bp})
        res = cm(name, SBX, data if data is not None else None, labels=lab, annotations=ann)
        res["metadata"]["uid"] = c.get("uid", UID)
        if p != "run" and c.get("record", "valid") != "none":
            ctx.append(cm("blueprint-record-" + bp, RECNS, record(c.get("record", "valid"), bp)))
        for i in range(c.get("running", 0)):
            ctx.append(namespace("bp-sbx-r%012d" % i))
        ctx.append(namespace("tenant-alice"))  # a namespace that is not a run namespace is not counted
    elif p == "reason":
        res = {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "sandbox-runner-r1-abcde", "namespace": SBX,
               "annotations": c.get("annotations", {})}, "spec": {"containers": [{"name": "runner", "image": "x"}]}}
    elif p == "namespace":
        res = namespace(c["ns"], c.get("labels"), c.get("annotations"))
    elif p == "writeback":
        res = None
    elif p in ("teardown", "teardown-pods"):
        res = None
    return res, ctx, extra


def message_of(text):
    row = [l for l in text.splitlines() if re.match(r"^│ 1\s+│", l)]
    cells = [x.strip() for x in row[0].split("│")[1:-1]] if row else []
    return cells[-1] if cells else None


total, failures = 0, []
for c in spec["cases"]:
    total += 1
    d = os.path.join(work, "t-" + c["name"])
    os.makedirs(d)
    p, bp = c["p"], c.get("bp", "web")
    file, want = policy_file(c)
    open(os.path.join(d, "policy.yaml"), "w").write(extract(os.path.join(rendered, file), want))
    ctx, test = [], {"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Test", "metadata": {"name": c["name"]},
                     "policies": ["policy.yaml"], "context": "context.yaml"}
    op = c.get("op", "CREATE")
    want_msg = c.get("msg")
    result = c["result"]
    if p in ("request", "stamp", "run", "namespace", "reason"):
        res, ctx, _ = build(c, d)
        dump(os.path.join(d, "resource.yaml"), res)
        test["resources"] = ["resource.yaml"]
        rname = res["metadata"]["name"]
        kind = res["kind"]
    if p in ("request", "namespace", "reason"):
        dump(os.path.join(d, "userinfo.yaml"), {"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "UserInfo", "metadata": {"name": "user"}, "userInfo": USERS[c["user"]]})
        test["userinfo"] = "userinfo.yaml"
        test["results"] = [{"policy": {"request": "krateo-sandbox-request", "namespace": "krateo-sandbox-namespace", "reason": "krateo-sandbox-reason"}[p], "isValidatingPolicy": True,
                            "kind": kind, "resources": [rname], "operation": op, "result": result}]
    elif p == "stamp":
        dump(os.path.join(d, "userinfo.yaml"), {"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "UserInfo", "metadata": {"name": "user"}, "userInfo": USERS[c["user"]]})
        test["userinfo"] = "userinfo.yaml"
        r = {"policy": "krateo-sandbox-request-stamp", "isMutatingPolicy": True, "kind": kind, "resources": [rname], "result": result}
        if "patched" in c:
            exp = copy.deepcopy(res)
            exp["metadata"]["labels"] = {"cleanup.kyverno.io/ttl": "2h"}
            exp["metadata"]["annotations"] = c["patched"]
            dump(os.path.join(d, "patched.yaml"), exp)
            r["patchedResources"] = "patched.yaml"
        test["results"] = [r]
    elif p == "run":
        r = {"policy": "krateo-sandbox-run", "isGeneratingPolicy": True, "kind": kind, "resources": [rname], "result": result}
        if result == "pass":
            rid, objs = generated(bp, c.get("uid", UID), c.get("digest", DIGEST), c.get("requester", "admin-a"))
            with open(os.path.join(d, "generated.yaml"), "w") as f:
                f.write("\n---\n".join(json.dumps(o) for o in objs))
            r["generatedResource"] = "generated.yaml"
        test["results"] = [r]
    elif p == "writeback":
        rid = c.get("runId", RID)
        job = {"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": "sandbox-runner-" + rid, "namespace": SBX,
               "labels": {"krateo.io/sandbox-run-id": rid, "krateo.io/sandbox-blueprint": bp}}}
        # The runner annotates its pod (Kyverno reverts an annotation on the generated Job); a pod is always there.
        pod = {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "sandbox-runner-" + rid + "-abcde", "namespace": SBX,
               "labels": {"job-name": "sandbox-runner-" + rid}}}
        if c.get("job_annotations"):
            pod["metadata"]["annotations"] = c["job_annotations"]
        job["status"] = {"conditions": c["conditions"]}
        ctx = [job] + ([pod] if pod else [])
        ns_ok = c.get("namespace", "ok")
        if ns_ok != "missing":
            ns_labels = {"krateo.io/sandbox-run-id": rid if ns_ok != "other-run" else "rffffffffffff", "krateo.io/sandbox-blueprint": bp}
            ns_ann = {"krateo.io/blueprint": bp if ns_ok != "other-blueprint" else "api", "krateo.io/chart-digest": c.get("digest", DIGEST)}
            if c.get("digest") == "":
                del ns_ann["krateo.io/chart-digest"]
            ctx.append(namespace("bp-sbx-" + rid, ns_labels, ns_ann))
        if c.get("verdict", "pass") != "none":
            ctx.append(cm("sandbox-stub-verdict", SBX, {"verdict": c.get("verdict", "pass")}))
        target = cm("blueprint-rollout", "krateo-system", {"web.stage": "platform", "api.stage": "all", "api.last-test": "Passed;rold;2026-01-01T00:00:00Z", "api.tested-digest": "sha256:old"})
        dump(os.path.join(d, "job.yaml"), job)
        dump(os.path.join(d, "target.yaml"), target)
        exp = copy.deepcopy(target)
        exp["metadata"]["labels"] = {"app.kubernetes.io/managed-by": "kyverno"}  # the CLI's own stamp on a mutated target
        if c.get("last-test"):
            exp["data"][bp + ".last-test"] = c["last-test"]
            exp["data"][bp + ".tested-digest"] = c.get("tested", DIGEST)
        dump(os.path.join(d, "patched.yaml"), exp)
        test.update({"resources": ["job.yaml"], "targetResources": ["target.yaml"]})
        test["results"] = [{"policy": "krateo-sandbox-writeback", "isMutatingPolicy": True, "kind": "ConfigMap", "resources": ["blueprint-rollout"],
                            "patchedResources": "patched.yaml", "operation": "UPDATE", "result": result}]
        kind = "ConfigMap"
    elif p == "teardown":
        res = cm("run-" + bp, SBX, {"blueprint": bp}); res["metadata"]["uid"] = c.get("uid", UID)
        ctx = [cm("blueprint-rollout", "krateo-system", c["rollout"])] if c.get("rollout") is not None else []
        dump(os.path.join(d, "resource.yaml"), res)
        test["resources"] = ["resource.yaml"]
        test["results"] = [{"policy": "krateo-sandbox-teardown", "isDeletingPolicy": True, "kind": "ConfigMap", "resources": ["run-" + bp], "result": result}]
    elif p == "teardown-pods":
        res = {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "sandbox-runner-x", "namespace": SBX, "labels": c.get("labels", {})}}
        ctx = [namespace("bp-sbx-" + n) for n in c.get("namespaces", [])]
        dump(os.path.join(d, "resource.yaml"), res)
        test["resources"] = ["resource.yaml"]
        test["results"] = [{"policy": "krateo-sandbox-teardown-pods", "isDeletingPolicy": True, "kind": "Pod", "resources": ["sandbox-runner-x"], "result": result}]
    dump(os.path.join(d, "context.yaml"), {"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Context", "metadata": {"name": "context"}, "spec": {"resources": ctx}})
    dump(os.path.join(d, "kyverno-test.yaml"), test)
    out = subprocess.run(["kyverno", "test", d, "--detailed-results", "--remove-color"], capture_output=True, text=True)
    text = out.stdout + out.stderr
    problems = []
    if out.returncode != 0 or re.search(r"[1-9][0-9]* tests failed", text) or "0 tests passed" in text:
        problems.append("kyverno test did not pass: " + " | ".join(l for l in text.splitlines() if l.strip())[-700:])
    msg = message_of(text)
    if want_msg is not None:
        if msg != want_msg:
            problems.append("message\n   want: %r\n   got:  %r" % (want_msg, msg))
    elif result == "pass" and p in ("request", "namespace") and msg != "success":
        problems.append("an admitted request did not report success: %r" % msg)
    print("%s %-44s %-9s %s" % ("FAIL" if problems else "ok  ", c["name"], result, ("" if want_msg is None else want_msg)[:110]))
    for q in problems:
        print("   " + q)
    if problems:
        failures.append(c["name"])
print("\n%d cases, %d failed" % (total, len(failures)))
sys.exit(1 if failures else 0)
