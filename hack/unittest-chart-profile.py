#!/usr/bin/env python3
"""Rewrite the suites under <tests-dir> (a COPY) so each test carries a kubernetesProvider with the ChildPlatformProfile.

usage: unittest-chart-profile.py <profile-cr.yaml> <tests-dir>
The default profile is the `default` CR rendered by the child-platform-profile chart. A `profile:` map at suite or test level
(dotted paths, like `set:`; the value __unset__ removes the key) is applied over it for that test; `profile: absent` at test level
leaves the profile out of the cluster; the token @profile.childKrateo.installer.version@ in an assertion is replaced by the profile's installer version for that test; the key is removed, helm-unittest does not know it. A suite's own
kubernetesProvider is kept: a test-level provider adds to the suite-level one, so the profile goes at test level only.
"""
import copy, glob, sys, yaml

cr_file, tests_dir = sys.argv[1], sys.argv[2]
default = yaml.safe_load(open(cr_file))
assert default["kind"] == "ChildPlatformProfile" and default["metadata"]["name"] == "default"
# Once a provider exists every list `lookup` must name its kind, so the kinds the chart lists with no cluster object are
# registered too (an unregistered kind is an error, a registered empty one is what a plain render sees).
SCHEME = {
    "selfservice.krateo.io/v1alpha1/ChildPlatformProfile": {
        "gvr": {"group": "selfservice.krateo.io", "version": "v1alpha1", "resource": "childplatformprofiles"}, "namespaced": False},
    "apps/v1/StatefulSet": {"gvr": {"group": "apps", "version": "v1", "resource": "statefulsets"}, "namespaced": True},
    "v1/ConfigMap": {"gvr": {"version": "v1", "resource": "configmaps"}, "namespaced": True},
    "composition.krateo.io/v0-37-9/Vcluster": {"gvr": {"group": "composition.krateo.io", "version": "v0-37-9", "resource": "vclusters"}, "namespaced": True},
    "v1/Secret": {"gvr": {"version": "v1", "resource": "secrets"}, "namespaced": True},
    "v1/Namespace": {"gvr": {"version": "v1", "resource": "namespaces"}, "namespaced": False},
    "networking.k8s.io/v1/NetworkPolicy": {"gvr": {"group": "networking.k8s.io", "version": "v1", "resource": "networkpolicies"}, "namespaced": True},
    "v1/PersistentVolumeClaim": {"gvr": {"version": "v1", "resource": "persistentvolumeclaims"}, "namespaced": True},
    "storage.k8s.io/v1/StorageClass": {"gvr": {"group": "storage.k8s.io", "version": "v1", "resource": "storageclasses"}, "namespaced": False},
    "admissionregistration.k8s.io/v1/ValidatingAdmissionPolicy": {"gvr": {"group": "admissionregistration.k8s.io", "version": "v1", "resource": "validatingadmissionpolicies"}, "namespaced": False},
    "admissionregistration.k8s.io/v1/ValidatingAdmissionPolicyBinding": {"gvr": {"group": "admissionregistration.k8s.io", "version": "v1", "resource": "validatingadmissionpolicybindings"}, "namespaced": False},
    "apiextensions.k8s.io/v1/CustomResourceDefinition": {"gvr": {"group": "apiextensions.k8s.io", "version": "v1", "resource": "customresourcedefinitions"}, "namespaced": False},
}


# The fake lists only the kinds it holds, so each registered kind gets one object the chart never asks for.
PLACEHOLDERS = [
    {"apiVersion": "apps/v1", "kind": "StatefulSet", "metadata": {"name": "placeholder", "namespace": "elsewhere"}},
    {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "placeholder", "namespace": "elsewhere"}},
    {"apiVersion": "v1", "kind": "Secret", "metadata": {"name": "placeholder", "namespace": "elsewhere"}},
    {"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": "placeholder"}},
    {"apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy", "metadata": {"name": "placeholder", "namespace": "elsewhere"}},
    {"apiVersion": "composition.krateo.io/v0-37-9", "kind": "Vcluster", "metadata": {"name": "placeholder", "namespace": "elsewhere"}},
    {"apiVersion": "v1", "kind": "PersistentVolumeClaim", "metadata": {"name": "placeholder", "namespace": "elsewhere"}},
    {"apiVersion": "storage.k8s.io/v1", "kind": "StorageClass", "metadata": {"name": "placeholder"}, "provisioner": "placeholder.example.test"},
    {"apiVersion": "apiextensions.k8s.io/v1", "kind": "CustomResourceDefinition", "metadata": {"name": "placeholder.example.test"}},
    {"apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingAdmissionPolicy", "metadata": {"name": "placeholder"}},
    {"apiVersion": "admissionregistration.k8s.io/v1", "kind": "ValidatingAdmissionPolicyBinding", "metadata": {"name": "placeholder"}},
]


def gateway_crd(served):
    return {"apiVersion": "apiextensions.k8s.io/v1", "kind": "CustomResourceDefinition", "metadata": {"name": "agentgatewaypolicies.agentgateway.dev"},
            "spec": {"group": "agentgateway.dev", "versions": [{"name": "v1alpha1", "served": served, "storage": True}]}}
TOKEN = "@profile.childKrateo.installer.version@"  # in an assertion value: the installer version of THIS test's profile


def subst(x, version):
    if isinstance(x, str):
        return x.replace(TOKEN, str(version))
    if isinstance(x, dict):
        return {k: subst(v, version) for k, v in x.items()}
    if isinstance(x, list):
        return [subst(v, version) for v in x]
    return x


UNSET = "__unset__"  # as a value: remove the key (a profile that lacks it)


def apply(spec, overrides):
    for path, val in (overrides or {}).items():
        node, parts = spec, path.split(".")
        for p in parts[:-1]:
            node = node.setdefault(p, {})
        if val == UNSET:
            node.pop(parts[-1], None)
        else:
            node[parts[-1]] = copy.deepcopy(val)


def floats(x):
    """The fake cluster cannot deep-copy a Go int; an API server's JSON numbers reach `lookup` as numbers all the same. Write them as floats."""
    if isinstance(x, bool):
        return x
    if isinstance(x, int):
        return float(x)
    if isinstance(x, dict):
        return {k: floats(v) for k, v in x.items()}
    if isinstance(x, list):
        return [floats(v) for v in x]
    return x


n_tests = 0
for f in sorted(glob.glob(tests_dir + "/*.yaml")):
    docs = list(yaml.safe_load_all(open(f)))
    for suite in docs:
        suite_over = suite.pop("profile", None)
        # The scheme is read from the suite level (a test-level scheme is ignored), the objects add up across levels.
        suite.setdefault("kubernetesProvider", {}).setdefault("scheme", {}).update(SCHEME)
        # A cluster that runs the platform's gateway has the AgentgatewayPolicy CRD: every suite sees it unless it says `gatewayCrd: absent` (no
        # such CRD) or `gatewayCrd: unserved` (v1alpha1 not served), so a missing object is never an accident of the harness.
        mode = suite.pop("gatewayCrd", "served")
        if mode != "absent":
            suite["kubernetesProvider"].setdefault("objects", []).append(gateway_crd(mode != "unserved"))
        for t in suite.get("tests", []):
            cr = copy.deepcopy(default)
            apply(cr["spec"], suite_over)
            test_over = t.pop("profile", None)
            absent = test_over == "absent"  # no ChildPlatformProfile in the cluster at all
            apply(cr["spec"], None if absent else test_over)
            if "asserts" in t:
                t["asserts"] = subst(t["asserts"], cr["spec"].get("childKrateo", {}).get("installer", {}).get("version", ""))
            prov = t.setdefault("kubernetesProvider", {})
            objs = prov.setdefault("objects", [])
            have = {(o.get("kind"), o.get("metadata", {}).get("name")) for o in objs}
            if not absent:
                objs.append(floats(cr))
            # Only when the suite holds no object of the kind: one more would be harmless but is noise.
            kinds = {o.get("kind") for o in objs} | {o.get("kind") for o in suite["kubernetesProvider"].get("objects", [])}
            objs.extend(copy.deepcopy(o) for o in PLACEHOLDERS if o["kind"] not in kinds)
            n_tests += 1
    yaml.safe_dump_all(docs, open(f, "w"), sort_keys=False, width=10**6, allow_unicode=True)
print(f"profile stubbed into {n_tests} tests")
