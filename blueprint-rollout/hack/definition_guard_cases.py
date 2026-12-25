#!/usr/bin/env python3
"""Runs the kyverno CLI cases of the definition delete guard (templates/definition-guard.yaml) against the policy AS RENDERED.

usage: definition_guard_cases.py <policy.yaml> <workdir>

One kyverno test directory per case: the definition being deleted (DELETE evaluates the object as oldObject), the context (the applications and the other
definitions the policy lists), the user, and the expected outcome. A refusal's exact text is read from the MESSAGE column of `kyverno test --detailed-results`
and compared byte for byte, so the sentence is part of the test.
Exit 1 when any case fails. Needs the kyverno CLI on PATH (CI pins v1.19.2).
"""
import json, os, re, subprocess, sys

policy, work = sys.argv[1:3]
GROUP, VER, KIND, PLURAL = "composition.krateo.io", "v0-1-0", "BpA", "bpas"
API = GROUP + "/" + VER
NS, NAME = "bp", "bp-a"
EXEMPT = "system:serviceaccount:installer:installer-step"
USERS = {"admin": {"username": "ops-admin", "groups": ["admins", "system:authenticated"]},
         "exempt": {"username": EXEMPT, "groups": ["system:serviceaccounts"]},
         "lookalike": {"username": EXEMPT + "-2", "groups": ["system:serviceaccounts"]}}
REFUSED = "A blueprint's definition can't be deleted while applications of it exist (%d left). Delete the applications first, or keep another definition of the same kind. [rule 71]"
UNCHECKED = "The applications of this blueprint's definition could not be checked, so it can't be deleted. [rule 71]"


def definition(name=NAME, ns=NS, uid="uid-a", kind=KIND, status="full", annotations=None, deleting=False, remote=False, managed_only=False, current_only=False):
    md = {"name": name, "namespace": ns, "uid": uid}
    if annotations:
        md["annotations"] = annotations
    if deleting:
        md["deletionTimestamp"] = "2026-12-24T10:00:00Z"
    spec = {"chart": {"url": "oci://example.invalid/charts/x", "version": "0.1.0"}}
    if remote:
        spec["deploy"] = {"targetRef": {"name": "elsewhere"}}
    d = {"apiVersion": "core.krateo.io/v1alpha1", "kind": "CompositionDefinition", "metadata": md, "spec": spec}
    if status == "full":
        st = {"managed": {"group": GROUP, "kind": kind}, "kind": kind, "apiVersion": API, "resource": kind.lower() + "s"}
        if managed_only:
            del st["kind"]
        if current_only:
            del st["managed"]
        d["status"] = st
    elif status == "nokind":
        d["status"] = {"conditions": []}
    return d


def app(i, definition_name=NAME, definition_ns=NS, deleting=False):
    md = {"name": "c%d" % i, "namespace": "apps%d" % (i % 3),
          "labels": {"krateo.io/composition-definition-name": definition_name, "krateo.io/composition-definition-namespace": definition_ns}}
    if deleting:
        md["deletionTimestamp"] = "2026-12-24T10:00:00Z"
    return {"apiVersion": API, "kind": KIND, "metadata": md, "spec": {}}


BUILT = {"krateo.io/external-create-succeeded": "2026-12-24T09:00:00Z"}
CASES = [
    ("g1-allow-no-applications", {}, "pass", None),
    ("g1-allow-applications-of-another-definition", {"apps": [app(1, "other", "bp")]}, "pass", None),
    ("g2-refuse-one-application", {"apps": [app(1)]}, "fail", REFUSED % 1),
    ("g2-refuse-three-applications", {"apps": [app(1), app(2), app(3)]}, "fail", REFUSED % 3),
    ("g2-refuse-counts-applications-being-deleted", {"apps": [app(1, deleting=True), app(2)]}, "fail", REFUSED % 2),
    ("g3-allow-another-live-definition-of-the-kind", {"apps": [app(1)], "others": [definition("bp-b", "bp2", "uid-b")]}, "pass", None),
    ("g3-allow-successor-by-managed-only", {"apps": [app(1)], "others": [definition("bp-b", "bp2", "uid-b", managed_only=True)]}, "pass", None),
    ("g3-allow-successor-by-current-kind-only", {"apps": [app(1)], "others": [definition("bp-b", "bp2", "uid-b", current_only=True)]}, "pass", None),
    ("g3-refuse-successor-being-deleted", {"apps": [app(1)], "others": [definition("bp-b", "bp2", "uid-b", deleting=True)]}, "fail", REFUSED % 1),
    ("g3-refuse-successor-remote", {"apps": [app(1)], "others": [definition("bp-b", "bp2", "uid-b", remote=True)]}, "fail", REFUSED % 1),
    ("g3-refuse-successor-of-another-kind", {"apps": [app(1)], "others": [definition("bp-b", "bp2", "uid-b", kind="Other")]}, "fail", REFUSED % 1),
    ("g3-refuse-successor-without-status", {"apps": [app(1)], "others": [definition("bp-b", "bp2", "uid-b", status="none")]}, "fail", REFUSED % 1),
    ("g3-refuse-itself-is-not-a-successor", {"apps": [app(1)], "others": [definition("bp-copy", "bp2", "uid-a")]}, "fail", REFUSED % 1),
    ("g4-allow-orphan-annotation", {"apps": [app(1)], "annotations": {"krateo.io/deletion-policy": "orphan"}}, "pass", None),
    ("g4-refuse-other-deletion-policy-value", {"apps": [app(1)], "annotations": {"krateo.io/deletion-policy": "Delete"}}, "fail", REFUSED % 1),
    ("g5-skip-exempt-account", {"apps": [app(1)], "user": "exempt"}, "skip", None),
    ("g5-refuse-lookalike-account", {"apps": [app(1)], "user": "lookalike"}, "fail", REFUSED % 1),
    ("g6-allow-never-built-no-status", {"status": "none"}, "pass", None),
    ("g6-refuse-built-but-kind-lost", {"status": "nokind", "annotations": BUILT}, "fail", UNCHECKED),
    ("g6-refuse-built-and-no-status", {"status": "none", "annotations": BUILT}, "fail", UNCHECKED),
]


def crd(group, version, kind, plural, scope="Namespaced"):
    """A minimal CRD: the kyverno CLI cannot map a custom kind to its resource without one (a real cluster has them)."""
    return {"apiVersion": "apiextensions.k8s.io/v1", "kind": "CustomResourceDefinition", "metadata": {"name": plural + "." + group},
            "spec": {"group": group, "scope": scope, "names": {"kind": kind, "plural": plural, "singular": kind.lower(), "listKind": kind + "List"},
                     "versions": [{"name": version, "served": True, "storage": True,
                                   "schema": {"openAPIV3Schema": {"type": "object", "x-kubernetes-preserve-unknown-fields": True}}}]}}


def dump(path, obj):
    json.dump(obj, open(path, "w"))  # JSON is YAML


failures, total = [], 0
for name, c, want, message in CASES:
    total += 1
    d = os.path.join(work, name)
    os.makedirs(d)
    cd = definition(status=c.get("status", "full"), annotations=c.get("annotations"))
    dump(os.path.join(d, "resource.json"), cd)
    # The applications and the other definitions are of custom kinds, which the CLI's mocked context does not serve: they go in as cluster resources, with their CRDs.
    cluster = [{"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": n}} for n in (NS, "bp2")] + list(c.get("apps", [])) + list(c.get("others", []))
    ctx = []
    dump(os.path.join(d, "context.json"), {"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Context", "metadata": {"name": "context"}, "spec": {"resources": ctx}})
    dump(os.path.join(d, "userinfo.json"), {"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "UserInfo", "metadata": {"name": "user"}, "userInfo": USERS[c.get("user", "admin")]})
    dump(os.path.join(d, "crd-apps.yaml"), crd(GROUP, VER, KIND, PLURAL))
    dump(os.path.join(d, "crd-definitions.yaml"), crd("core.krateo.io", "v1alpha1", "CompositionDefinition", "compositiondefinitions"))
    dump(os.path.join(d, "cluster-resources.yaml"), {"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "ClusterResource", "metadata": {"name": "crds"},
                                                     "spec": {"crds": ["crd-apps.yaml", "crd-definitions.yaml"],
                                                              "resources": cluster}})
    with open(os.path.join(d, "policy.yaml"), "w") as f:
        f.write(open(policy).read())
    dump(os.path.join(d, "kyverno-test.json"), {
        "apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Test", "metadata": {"name": name},
        "policies": ["policy.yaml"], "resources": ["resource.json"], "clusterResources": ["cluster-resources.yaml"], "context": "context.json", "userinfo": "userinfo.json",
        "results": [{"policy": "krateo-definition-delete-guard", "isValidatingPolicy": True, "kind": "CompositionDefinition",
                     "resources": [NAME], "operation": "DELETE", "result": want}]})
    os.rename(os.path.join(d, "kyverno-test.json"), os.path.join(d, "kyverno-test.yaml"))
    out = subprocess.run(["kyverno", "test", d, "--detailed-results", "--remove-color"], capture_output=True, text=True)
    text = out.stdout + out.stderr
    problems = []
    if out.returncode != 0 or "1 tests passed and 0 tests failed" not in text:
        problems.append("kyverno test did not pass: " + " | ".join(l for l in text.splitlines() if l.strip())[-500:])
    row = [l for l in text.splitlines() if re.match(r"^│ 1\s+│", l)]
    cells = [x.strip() for x in row[0].split("│")[1:-1]] if row else []
    got = cells[-1] if cells else None
    if message is not None and got != message:
        problems.append("message\n   want: %r\n   got:  %r" % (message, got))
    print("%s %-52s %s" % ("FAIL" if problems else "ok  ", name, {"pass": "allow", "fail": "deny ", "skip": "skip "}[want]))
    for p in problems:
        print("   " + p)
    if problems:
        failures.append(name)
print("\n%d cases, %d failed" % (total, len(failures)))
sys.exit(1 if failures else 0)
