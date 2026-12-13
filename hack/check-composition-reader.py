#!/usr/bin/env python3
"""The read-only reader of the child's compositions grants what docs/composition-images.md says and nothing more.

usage: check-composition-reader.py <rendered-chart.yaml>

The input is `helm template` of the chart with childKrateo.blueprintRollout.enabled=true. The Vcluster document's init
manifests carry the reader, and its exportKubeConfig the delivery of the reader's credential to the host. The check reads those RBAC objects and answers, as the apiserver's RBAC authorizer would,
a list of requests: the reads the platform needs are allowed, and Secrets, writes, wildcards and any other group are not.
Exit 1 on any violation.
"""
import sys

import yaml

docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if isinstance(d, dict)]
vc = next(d for d in docs if d.get("kind") == "Vcluster")
manifests = [m for m in yaml.safe_load_all(vc["spec"]["experimental"]["deploy"]["vcluster"]["manifests"]) if m]
by_kind = {}
for m in manifests:
    by_kind.setdefault(m["kind"], []).append(m)

bad = []


def need(cond, msg):
    if not cond:
        bad.append(msg)


roles = [m for m in by_kind.get("ClusterRole", []) if m["metadata"]["name"] == "krateo-composition-reader"]
need(len(roles) == 1, "exactly one ClusterRole krateo-composition-reader")
rules = roles[0]["rules"] if roles else []
need(not by_kind.get("Role"), "no namespaced Role is granted")
bindings = by_kind.get("ClusterRoleBinding", [])
need(len(bindings) == 1, "exactly one ClusterRoleBinding")
for b in bindings:
    need(b["roleRef"]["name"] == "krateo-composition-reader", "the binding names the reader role")
    need(b["subjects"] == [{"kind": "ServiceAccount", "name": "composition-reader", "namespace": "krateo-system"}],
         "the binding has the one ServiceAccount composition-reader in krateo-system as subject")
need(len(by_kind.get("ServiceAccount", [])) == 1, "exactly one ServiceAccount")
need(not [m for m in by_kind.get("Secret", []) if m.get("type") == "kubernetes.io/service-account-token" or m["metadata"]["name"].startswith("composition-")], "no token Secret for the reader is seeded in the child: the credential is minted by vcluster and delivered to the host")

# Delivery: vcluster's syncer writes the credential of that one ServiceAccount to one Secret in the tenant's host namespace.
extra = vc["spec"].get("exportKubeConfig", {}).get("additionalSecrets", [])
mine = [e for e in extra if e.get("name") == "composition-images-reader"]
need(len(mine) == 1, "exactly one exportKubeConfig.additionalSecrets entry named composition-images-reader")
for e in mine:
    need(e.get("namespace") == vc["metadata"]["namespace"], "the Secret is in the tenant's own host namespace")
    need(e.get("serviceAccount") == {"name": "composition-reader", "namespace": "krateo-system"},
         "the Secret carries the credential of exactly the ServiceAccount composition-reader (and no clusterRole is bound by it)")
    need(str(e.get("server", "")).startswith("https://") and vc["metadata"]["namespace"] in e.get("server", ""),
         "the server is the child's in-cluster Service")
need(len(extra) == len(mine), "no other additional kubeconfig Secret is exported")

# Closed lists: any other group, a wildcard group, a wildcard verb, a write verb, or a Secret resource fails.
GROUPS = {"composition.krateo.io", "core.krateo.io"}
for r in rules:
    need(set(r["apiGroups"]) <= GROUPS, "rule groups %s are outside %s" % (r["apiGroups"], sorted(GROUPS)))
    need(set(r["verbs"]) <= {"get", "list"}, "rule verbs %s are not read-only get/list" % r["verbs"])
    need("*" not in r["apiGroups"] and "*" not in r["verbs"], "no wildcard group or verb")
    need("secrets" not in r["resources"], "no rule names secrets")
    need(not r.get("nonResourceURLs"), "no non-resource URL")
    # the one wildcard resource is allowed only inside the composition group, whose resources are the compositions
    if "*" in r["resources"]:
        need(r["apiGroups"] == ["composition.krateo.io"], "a wildcard resource only in composition.krateo.io")


def allowed(verb, group, resource):
    return any(group in r["apiGroups"] and verb in r["verbs"] and (resource in r["resources"] or "*" in r["resources"])
               for r in rules)


want_yes = [("get", "composition.krateo.io", "webs"), ("list", "composition.krateo.io", "webs"),
            ("list", "composition.krateo.io", "webs/status"), ("get", "core.krateo.io", "compositiondefinitions"),
            ("list", "core.krateo.io", "compositiondefinitions")]
want_no = [("get", "", "secrets"), ("list", "", "secrets"), ("watch", "composition.krateo.io", "webs"),
           ("create", "composition.krateo.io", "webs"), ("update", "composition.krateo.io", "webs/status"),
           ("patch", "composition.krateo.io", "webs/status"), ("delete", "composition.krateo.io", "webs"),
           ("update", "core.krateo.io", "compositiondefinitions"), ("get", "core.krateo.io", "restactions"),
           ("get", "", "pods"), ("get", "", "configmaps"), ("list", "rbac.authorization.k8s.io", "clusterroles"),
           ("get", "templates.krateo.io", "restactions"), ("list", "apps", "deployments"), ("get", "", "serviceaccounts/token")]
for q in want_yes:
    need(allowed(*q), "must be allowed: %s" % (q,))
for q in want_no:
    need(not allowed(*q), "must be refused: %s" % (q,))
# The control: the evaluator can say no and yes, so a check that read nothing would not pass.
need(allowed("get", "composition.krateo.io", "x") and not allowed("get", "", "secrets"), "evaluator control")

for m in bad:
    print("::error::composition reader: " + m)
print("composition reader: %d violations, %d rules" % (len(bad), len(rules)))
sys.exit(1 if bad else 0)
