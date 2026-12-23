#!/usr/bin/env python3
"""Structural guard for the read-only role of the readers of a tenant's own portal (child-parent-sso, templates/reader-role.yaml).

Reads the rendered ClusterRole(s) as YAML from stdin (helm template child-parent-sso --set readerGroups=... ) and fails when any rule
reaches a Secret or a workload object (pods, deployments, statefulsets, daemonsets, replicasets, replicationcontrollers, jobs, cronjobs: a clear-text environment value is readable in them), uses a "*" (apiGroups, resources, resourceNames or verbs), carries a verb other than get, list or watch, or
reaches events, kubernetestargets or the audit records (messages that can contain configuration values), any composition.krateo.io kind, or a resource that exposes secrets or a way around the list (pods/exec, pods/log, pods/proxy, serviceaccounts/token, anything
under rbac.authorization.k8s.io, and the cluster's own view, edit and admin by reference). Also fails when no ClusterRole was rendered, so an
empty input cannot pass. `--self-test` plants a violation of each kind and requires the guard to see all of them.
Run: python3 -I hack/check-reader-role.py < rendered.yaml
"""
import sys
import yaml

ALLOWED_VERBS = {"get", "list", "watch"}
FORBIDDEN_RESOURCES = {"secrets", "pods", "deployments", "statefulsets", "daemonsets", "replicasets", "replicationcontrollers", "jobs", "cronjobs", "serviceaccounts/token", "pods/exec", "pods/attach", "pods/portforward", "pods/proxy", "pods/log",
                       "nodes/proxy", "services/proxy", "tokenreviews", "certificatesigningrequests",
                       # kinds whose messages can contain configuration values
                       "events", "kubernetestargets", "auditrecords",
                       # nothing a page a reader gets reads as the caller
                       "namespaces", "resourcequotas", "customresourcedefinitions"}
FORBIDDEN_GROUPS = {"rbac.authorization.k8s.io", "audit.krateo.io", "composition.krateo.io", "events.k8s.io"}


def problems(docs):
    out, roles = [], 0
    for d in docs:
        if not isinstance(d, dict):
            continue
        if d.get("kind") == "ClusterRoleBinding" and d.get("roleRef", {}).get("name") in ("view", "edit", "admin", "cluster-admin"):
            out.append("binding %s refers to the cluster's %s" % (d["metadata"]["name"], d["roleRef"]["name"]))
        if d.get("kind") not in ("ClusterRole", "Role"):
            continue
        roles += 1
        if d.get("aggregationRule"):
            out.append("%s has an aggregationRule" % d["metadata"]["name"])
        for i, r in enumerate(d.get("rules") or []):
            where = "%s rule %d" % (d["metadata"]["name"], i)
            for field in ("apiGroups", "resources", "resourceNames", "verbs", "nonResourceURLs"):
                if any(str(x) == "*" or "*" in str(x) for x in r.get(field) or []):
                    out.append("%s: a wildcard in %s" % (where, field))
            for v in r.get("verbs") or []:
                if v not in ALLOWED_VERBS:
                    out.append("%s: verb %s (only get, list and watch)" % (where, v))
            for res in r.get("resources") or []:
                if res in FORBIDDEN_RESOURCES or res.split("/")[0] in FORBIDDEN_RESOURCES:
                    out.append("%s: resource %s" % (where, res))
            for g in r.get("apiGroups") or []:
                if g in FORBIDDEN_GROUPS:
                    out.append("%s: apiGroup %s" % (where, g))
            if not r.get("resources"):
                out.append("%s: no resources (a rule must name them)" % where)
    if roles == 0:
        out.append("no ClusterRole in the input")
    return out


def self_test():
    base = {"kind": "ClusterRole", "metadata": {"name": "t"}, "rules": [{"apiGroups": ["core.krateo.io"], "resources": ["compositiondefinitions"], "verbs": ["get"]}]}
    assert problems([base]) == [], problems([base])
    import copy
    cases = {
        "secret": ("resources", ["secrets"]), "wildcard resource": ("resources", ["*"]), "wildcard group": ("apiGroups", ["*"]),
        "write verb": ("verbs", ["get", "patch"]), "wildcard verb": ("verbs", ["*"]), "exec": ("resources", ["pods/exec"]),
        "log": ("resources", ["pods/log"]), "rbac": ("apiGroups", ["rbac.authorization.k8s.io"]),
        "secrets subresource": ("resources", ["secrets/status"]), "pods": ("resources", ["pods"]), "deployments": ("resources", ["deployments"]), "statefulsets": ("resources", ["statefulsets"]), "daemonsets": ("resources", ["daemonsets"]), "replicasets": ("resources", ["replicasets"]), "jobs": ("resources", ["jobs"]), "cronjobs": ("resources", ["cronjobs"]), "deployments status": ("resources", ["deployments/status"]),
        "events": ("resources", ["events"]), "kubernetestargets": ("resources", ["kubernetestargets"]), "auditrecords": ("resources", ["auditrecords"]),
        "namespaces": ("resources", ["namespaces"]), "resourcequotas": ("resources", ["resourcequotas"]), "customresourcedefinitions": ("resources", ["customresourcedefinitions"]),
        "audit group": ("apiGroups", ["audit.krateo.io"]), "compositions": ("apiGroups", ["composition.krateo.io"]), "events group": ("apiGroups", ["events.k8s.io"]), "wildcard name": ("resourceNames", ["a*"]),
    }
    for name, (field, val) in cases.items():
        d = copy.deepcopy(base); d["rules"][0][field] = val
        assert problems([d]), "the guard missed: " + name
    assert problems([]), "empty input passed"
    d = copy.deepcopy(base); d["aggregationRule"] = {"clusterRoleSelectors": []}
    assert problems([d]), "the guard missed: aggregation"
    assert problems([{"kind": "ClusterRoleBinding", "metadata": {"name": "b"}, "roleRef": {"name": "view"}}] + [base]), "view binding"
    print("self-test ok: %d planted violations seen" % (len(cases) + 3))


if __name__ == "__main__":
    if "--self-test" in sys.argv:
        self_test()
        sys.exit(0)
    found = problems(list(yaml.safe_load_all(sys.stdin)))
    for f in found:
        print("reader role: " + f)
    if found:
        sys.exit(1)
    print("reader role ok: get, list and watch only, no Secret, no wildcard")
