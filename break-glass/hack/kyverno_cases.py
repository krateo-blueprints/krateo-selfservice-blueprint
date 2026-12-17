#!/usr/bin/env python3
"""Runs the kyverno CLI cases against the policies AS RENDERED by this chart.

usage: kyverno_cases.py <rendered-dir> <workdir>

<rendered-dir> holds crd.yaml and the rendered policy files (see hack/kyverno-test.sh). One kyverno test directory per case: the CLI
evaluates one object, one user and one context per test. A refusal asserts the exact message, read from the MESSAGE column of
`kyverno test --detailed-results`. Generated objects are compared by the CLI itself, field by field.

The CLI evaluates a single request, so it covers what one request decides: the CREATE path of the grant guard, the binding guard,
and what the two GeneratingPolicies write. The decision path (UPDATE with its old object, the stamps, the expiry) is proven live
(hack/kind-test.sh).
"""
import json, os, subprocess, sys

rendered, work = sys.argv[1:3]
NS = "krateo-break-glass"
BG = "system:serviceaccount:kyverno:kyverno-background-controller"
CLEANUP = "system:serviceaccount:kyverno:kyverno-cleanup-controller"
USERS = {
    "admin-a": {"username": "admin-a", "groups": ["admins", "system:authenticated"]},
    "tenant": {"username": "alice", "groups": ["tenants", "system:authenticated"]},
    "root": {"username": "kubernetes-admin", "groups": ["system:masters", "system:authenticated"]},
    "bg": {"username": BG, "groups": ["system:serviceaccounts", "system:serviceaccounts:kyverno"]},
    "cleanup": {"username": CLEANUP, "groups": ["system:serviceaccounts", "system:serviceaccounts:kyverno"]},
}
UID = "11111111-2222-3333-4444-555555555555"
TS = "2026-12-17T10:00:00Z"
FUTURE = "2099-12-17T11:00:00Z"
PAST = "2020-12-17T11:00:00Z"


def dump(path, obj):  # JSON is YAML
    with open(path, "w") as f:
        json.dump(obj, f, indent=1)


def grant(**kw):
    ann = {"breakglass.krateo.io/requested-by": kw.get("requester", "admin-a")}
    status = {"phase": "Pending"}
    decision = kw.get("decision", "Pending")
    if kw.get("active"):
        decision = "Approved"
        ann.update({"breakglass.krateo.io/decided-by": kw.get("approver", "admin-b"), "breakglass.krateo.io/decided-value": "Approved"})
        status = {"phase": "Active", "approvedBy": kw.get("approver", "admin-b"), "approvedAt": TS, "expiresAt": kw.get("expires", FUTURE)}
    if kw.get("phase"):
        status["phase"] = kw["phase"]
    ann.update(kw.get("annotations", {}))
    status.update(kw.get("status", {}))
    g = {"apiVersion": "breakglass.krateo.io/v1alpha1", "kind": "BreakGlassGrant",
         "metadata": {"name": "g1", "namespace": NS, "uid": UID, "annotations": ann},
         "spec": {"subject": kw.get("subject", "bob@example.com"), "reason": "investigating a stuck rollout in production",
                  "duration": "1h", "role": kw.get("role", "cluster-admin"), "decision": decision}}
    if "status" not in kw or kw["status"] is not None:
        g["status"] = status
    return g


def crb(name="break-glass-g1", role="cluster-admin", labels=None, subjects=None):
    return {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRoleBinding",
            "metadata": {"name": name, "labels": labels or {}},
            "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": role},
            "subjects": subjects if subjects is not None else [{"apiGroup": "rbac.authorization.k8s.io", "kind": "User", "name": "bob@example.com"}]}


def event(phase, suffix, reason, msg, when):
    return {"apiVersion": "v1", "kind": "Event", "metadata": {"name": "g1." + suffix, "namespace": NS},
            "involvedObject": {"apiVersion": "breakglass.krateo.io/v1alpha1", "kind": "BreakGlassGrant", "name": "g1", "namespace": NS, "uid": UID},
            "reason": reason, "message": msg, "type": "Normal", "count": 1, "source": {"component": "krateo-break-glass"},
            "reportingComponent": "krateo-break-glass", "firstTimestamp": when, "lastTimestamp": when}


SUMMARY = "grant g1, subject bob@example.com, role cluster-admin, duration 1h, requested by admin-a"
BINDING = {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRoleBinding",
           "metadata": {"name": "break-glass-g1", "labels": {"breakglass.krateo.io/grant": "g1", "cleanup.kyverno.io/ttl": "1h"},
                        "annotations": {"breakglass.krateo.io/requested-by": "admin-a", "breakglass.krateo.io/approved-by": "admin-b", "breakglass.krateo.io/expires-at": FUTURE}},
           "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": "cluster-admin"},
           "subjects": [{"apiGroup": "rbac.authorization.k8s.io", "kind": "User", "name": "bob@example.com"}]}

# name, policy file, policy name, kind, resource, user, operation, result, generated object | refusal message
CASES = [
    ("grant-create-allow", "grant-guard", "krateo-break-glass-grant", "validating", grant(), "admin-a", "CREATE", "pass", None),
    ("grant-create-deny-not-a-requester", "grant-guard", "krateo-break-glass-grant", "validating", grant(requester="alice"), "tenant", "CREATE", "fail",
     "break-glass: only members of the requester or approver groups can file a grant."),
    ("grant-create-deny-forged-requester", "grant-guard", "krateo-break-glass-grant", "validating", grant(requester="admin-b"), "admin-a", "CREATE", "fail",
     "break-glass: the requester of a grant is the authenticated user and nobody else."),
    ("grant-create-deny-prefilled-approved", "grant-guard", "krateo-break-glass-grant", "validating", grant(decision="Approved"), "admin-a", "CREATE", "fail",
     "break-glass: a grant is filed Pending; a second person decides it."),
    ("grant-create-deny-prefilled-status", "grant-guard", "krateo-break-glass-grant", "validating", grant(status={"approvedBy": "admin-a"}), "admin-a", "CREATE", "fail",
     "break-glass: the status of a grant is the platform's."),
    ("grant-create-deny-platform", "grant-guard", "krateo-break-glass-grant", "validating", grant(), "bg", "CREATE", "fail",
     "break-glass: only members of the requester or approver groups can file a grant."),
    ("binding-deny-person", "binding-guard", "krateo-break-glass-binding", "validating", crb(), "root", "CREATE", "fail",
     "break-glass: break-glass ClusterRoleBindings are created and deleted by Kyverno only, from an approved grant."),
    ("binding-deny-person-by-label", "binding-guard", "krateo-break-glass-binding", "validating", crb(name="harmless", labels={"breakglass.krateo.io/grant": "x"}), "root", "CREATE", "fail",
     "break-glass: break-glass ClusterRoleBindings are created and deleted by Kyverno only, from an approved grant."),
    ("binding-deny-person-delete", "binding-guard", "krateo-break-glass-binding", "validating", crb(), "root", "DELETE", "fail",
     "break-glass: break-glass ClusterRoleBindings are created and deleted by Kyverno only, from an approved grant."),
    ("binding-allow-background", "binding-guard", "krateo-break-glass-binding", "validating", crb(), "bg", "CREATE", "pass", None),
    ("binding-allow-cleanup-delete", "binding-guard", "krateo-break-glass-binding", "validating", crb(), "cleanup", "DELETE", "pass", None),
    ("binding-deny-platform-other-role", "binding-guard", "krateo-break-glass-binding", "validating", crb(role="edit"), "bg", "CREATE", "fail",
     "break-glass: a break-glass binding is to one allowed role and one User."),
    ("binding-deny-platform-group-subject", "binding-guard", "krateo-break-glass-binding", "validating",
     crb(subjects=[{"apiGroup": "rbac.authorization.k8s.io", "kind": "Group", "name": "everyone"}]), "bg", "CREATE", "fail",
     "break-glass: a break-glass binding is to one allowed role and one User."),
    ("binding-other-binding-not-evaluated", "binding-guard", "krateo-break-glass-binding", "validating", crb(name="some-other-binding", role="edit"), "root", "CREATE", "skip", None),
    ("generate-binding", "binding-policy", "krateo-break-glass-binding", "generating", grant(active=True), None, "UPDATE", "pass", BINDING),
    ("generate-nothing-for-pending", "binding-policy", "krateo-break-glass-binding", "generating", grant(), None, "UPDATE", "skip", None),
    ("generate-nothing-when-expired", "binding-policy", "krateo-break-glass-binding", "generating", grant(active=True, expires=PAST), None, "UPDATE", "skip", None),
    ("generate-nothing-for-self-approval", "binding-policy", "krateo-break-glass-binding", "generating", grant(active=True, approver="admin-a"), None, "UPDATE", "skip", None),
    ("generate-nothing-for-subject-approval", "binding-policy", "krateo-break-glass-binding", "generating", grant(active=True, approver="bob@example.com"), None, "UPDATE", "skip", None),
    ("generate-nothing-without-the-stamp", "binding-policy", "krateo-break-glass-binding", "generating",
     grant(active=True, annotations={"breakglass.krateo.io/decided-by": "someone-else"}), None, "UPDATE", "skip", None),
    ("event-requested", "event-policy", "krateo-break-glass-events", "generating", grant(), None, "CREATE", "pass", None),
    ("event-approved", "event-policy", "krateo-break-glass-events", "generating", grant(active=True), None, "UPDATE", "pass",
     event("Active", "approved", "BreakGlassApproved", "Break-glass approved: " + SUMMARY + ", approved by admin-b, expires " + FUTURE, TS)),
    ("event-expired", "event-policy", "krateo-break-glass-events", "generating", grant(active=True, phase="Expired"), None, "UPDATE", "pass",
     event("Expired", "expired", "BreakGlassExpired", "Break-glass expired: " + SUMMARY + ", approved by admin-b, expired " + FUTURE, FUTURE)),
]

fails = 0
for name, pfile, pname, kind, res, user, op, result, want in CASES:
    d = os.path.join(work, name)
    os.makedirs(d)
    dump(os.path.join(d, "resource.yaml"), res)
    test = {"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Test", "metadata": {"name": name},
            "policies": [os.path.join(rendered, pfile + ".yaml")], "resources": ["resource.yaml"]}
    r = {"policy": pname, "kind": res["kind"], "resources": [res["metadata"]["name"]], "operation": op, "result": result}
    if kind == "validating":
        r["isValidatingPolicy"] = True
        dump(os.path.join(d, "userinfo.yaml"), {"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "UserInfo", "metadata": {"name": "user"}, "userInfo": USERS[user]})
        test["userinfo"] = "userinfo.yaml"
    else:
        r["isGeneratingPolicy"] = True
        if isinstance(want, dict):
            dump(os.path.join(d, "generated.yaml"), want)
            r["generatedResource"] = "generated.yaml"
    test["results"] = [r]
    dump(os.path.join(d, "kyverno-test.yaml"), test)
    p = subprocess.run(["kyverno", "test", d, "--detailed-results"], capture_output=True, text=True)
    out = p.stdout + p.stderr
    ok = p.returncode == 0 and "1 tests passed and 0 tests failed" in out
    if ok and kind == "validating" and result == "fail":
        ok = want in out
    print(("PASS  " if ok else "FAIL  ") + name)
    if not ok:
        fails += 1
        print("      " + out.replace("\n", "\n      ")[-1800:])
print("%d cases, %d failed" % (len(CASES), fails))
sys.exit(1 if fails else 0)
