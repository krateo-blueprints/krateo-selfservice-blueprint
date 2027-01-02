#!/usr/bin/env python3
"""Holds the rights around the slots to an exact list: every role the gate-writer chart renders, who holds it, and the admission objects it creates.

  helm template gate-writer gate-writer -n gw --set enabled=true --set check.enabled=true | check-rights.py rendered --slots 20 --namespace gw
      The rights of the program and of the check, and the names of the policies and bindings the chart renders. The controller that installs the
      chart gets its rights on admission policies from these names, so a name too many here is a right too many there.
  check-rights.py controller --slots 20 rules.json
      The rules an installing controller holds on admission kinds (a JSON list of RBAC rules read from a cluster): create, which cannot be limited
      to names, and the other verbs on the slot names (and the policy for the releases) only.
Both first change their own input in ways that must be refused (a name, a verb, a kind, a holder too many). A change that is accepted is a failure.
"""
import argparse, copy, json, sys

ADM = "admissionregistration.k8s.io"
KINDS = ["validatingadmissionpolicies", "validatingadmissionpolicybindings"]
RELEASES = "krateo-gate-releases-level"  # the one admission policy of the chart that is no slot: who may write a release. The program has no right on it.

WRITERS = "krateo-console-reports-writers"  # who may write a console report, only with consoleReports.writers. The program (with consoleLevels) and the check read it, by name.
LEVELS_POLICY = "krateo-console-levels-writer"  # who may write blueprint-console-levels, only with consoleLevels.enabled. Nobody the chart renders has a right on it.

REPORT_POLICY = "krateo-critical-action-report"  # who may write the report for approvers, only with report.enabled.


def slots(n):
    return ["krateo-bp-gate-slot-%02d" % i for i in range(1, n + 1)]


def flat(rules):
    """Every single right as (group, resource, name or None, verb), so the way rules are grouped does not matter."""
    out = set()
    for r in rules:
        for g in r.get("apiGroups") or [""]:
            for res in r.get("resources") or ["(none)"]:
                for name in r.get("resourceNames") or [None]:
                    for v in r.get("verbs") or []:
                        out.add((g, res, name, v))
        for u in r.get("nonResourceURLs") or []:
            out.add(("(url)", u, None, ",".join(r.get("verbs") or [])))
    return out


def grant(group, resources, names, verbs):
    return {(group, r, n, v) for r in resources for n in (names or [None]) for v in verbs}


def expected_roles(n, ns, rec, con, writers=False, levels=False, report=False):
    s = slots(n)
    want = {
        ("ClusterRole", "", "gate-writer-" + ns): grant(ADM, KINDS, s, ["get", "update"]) | (grant(ADM, KINDS, [WRITERS], ["get"]) if writers and levels else set()),
        ("Role", rec, "gate-writer-records"): grant("", ["configmaps"], None, ["get", "list"]) | grant("", ["events"], None, ["create"]),
        ("Role", ns, "gate-writer"): grant("", ["configmaps"], ["gate-writer-releases"], ["get"])
        | grant("", ["configmaps"], ["gate-writer-status"], ["get", "update"]) | grant("", ["events"], None, ["create"]),
        ("ClusterRole", "", "gate-check-" + ns): grant(ADM, KINDS[:1], s, ["get"]) | (grant(ADM, KINDS, [WRITERS], ["get"]) if writers else set()),
        ("Role", rec, "gate-check-records"): grant("", ["configmaps"], None, ["get", "list"]),
        ("Role", ns, "gate-check"): grant("", ["configmaps"], ["gate-writer-status", "gate-writer-releases"], ["get"]),
        ("Role", con, "gate-check-console"): grant("", ["configmaps"], None, ["get", "list"]),
    }
    if levels:  # rendered with one customers' list, krateo-system/selfservice-platform, and the reports in krateo-console-reports
        want[("Role", "krateo-system", "gate-writer-levels")] = grant("", ["configmaps"], ["blueprint-console-levels"], ["get", "update"]) | grant("", ["configmaps"], ["selfservice-platform"], ["get"])
        want[("Role", "krateo-console-reports", "gate-writer-reports")] = grant("", ["configmaps"], None, ["list"])
        want[("Role", "krateo-system", "gate-check-levels")] = grant("", ["configmaps"], ["blueprint-console-levels"], ["get"])
    if report:
        want[("Role", "krateo-system", "gate-writer-report")] = grant("blueprints.krateo.io", ["criticalactionreports"], ["critical-actions"], ["get"]) | grant("blueprints.krateo.io", ["criticalactionreports/status"], ["critical-actions"], ["update"])
    return want


def rendered_errors(docs, a):
    want = expected_roles(a.slots, a.namespace, a.records, a.console, a.writers, a.levels, a.report)
    errs, seen = [], {}
    for d in docs:
        k, m = d["kind"], d["metadata"]
        if k in ("Role", "ClusterRole"):
            key = (k, m.get("namespace", ""), m["name"])
            if key in seen:
                errs.append("role rendered twice: %s" % (key,))
            seen[key] = flat(d.get("rules") or [])
            if d.get("aggregationRule"):
                errs.append("%s takes rules from other roles" % (key,))
        elif k in ("RoleBinding", "ClusterRoleBinding"):
            who = [(s.get("kind"), s.get("namespace"), s.get("name")) for s in d.get("subjects") or []]
            sa = "gate-check" if m["name"].startswith("gate-check") else "gate-writer"
            if who != [("ServiceAccount", a.namespace, sa)] or d["roleRef"]["name"] != m["name"] or d["roleRef"]["kind"] != k.replace("Binding", ""):
                errs.append("%s %s: holder or role is not the expected one: %s" % (k, m["name"], who))
    for key in sorted(set(want) | set(seen)):
        for right in sorted(seen.get(key, set()) - want.get(key, set()), key=str):
            errs.append("too many in %s: %s" % (key, right))
        for right in sorted(want.get(key, set()) - seen.get(key, set()), key=str):
            errs.append("missing in %s: %s" % (key, right))
    adm = sorted((d["kind"], d["metadata"]["name"]) for d in docs if d.get("apiVersion", "").startswith(ADM))
    if adm != sorted((k, s) for k in ("ValidatingAdmissionPolicy", "ValidatingAdmissionPolicyBinding") for s in slots(a.slots) + [RELEASES] + ([WRITERS] if a.writers else []) + ([LEVELS_POLICY] if a.levels else []) + ([REPORT_POLICY] if a.report else [])):
        errs.append("the admission objects are not exactly the slots and %s: %s" % (RELEASES, adm))
    return errs


def controller_errors(rules, a):
    want = grant(ADM, KINDS, None, ["create"]) | grant(ADM, KINDS, slots(a.slots) + ([RELEASES] if a.releases else []), ["get", "list", "watch", "update", "patch", "delete"])
    got = flat(rules)
    return ["too many: %s" % (r,) for r in sorted(got - want, key=str)] + ["missing: %s" % (r,) for r in sorted(want - got, key=str)]


def role(docs, name):
    return next(d for d in docs if d["kind"] in ("Role", "ClusterRole") and d["metadata"]["name"] == name)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("what", choices=["rendered", "controller"])
    p.add_argument("file", nargs="?")
    p.add_argument("--slots", type=int, required=True)
    p.add_argument("--namespace", default="gw")
    p.add_argument("--records", default="krateo-blueprint-records")
    p.add_argument("--console", default="krateo-system")
    p.add_argument("--releases", action="store_true", help="controller: the chart has the policy for the releases (after 0.2.176)")
    p.add_argument("--writers", action="store_true", help="rendered: consoleReports.writers has entries")
    p.add_argument("--levels", action="store_true", help="rendered: consoleLevels.enabled, with writers and the customers' list krateo-system/selfservice-platform")
    p.add_argument("--report", action="store_true", help="rendered: report.enabled")
    a = p.parse_intermixed_args()  # the file may stand after the options, in every Python version
    text = open(a.file).read() if a.file else sys.stdin.read()
    if a.what == "rendered":
        import yaml
        data, errors = [d for d in yaml.safe_load_all(text) if d], rendered_errors
        cr = "gate-writer-" + a.namespace
        plants = {
            "one name too many": lambda d: role(d, cr)["rules"][0]["resourceNames"].append("another-policy"),
            "one verb too many": lambda d: role(d, cr)["rules"][0]["verbs"].append("delete"),
            "no names at all": lambda d: role(d, cr)["rules"][0].pop("resourceNames"),
            "one slot name missing": lambda d: role(d, cr)["rules"][0]["resourceNames"].pop(),
            "the check may write": lambda d: role(d, "gate-check")["rules"][0]["verbs"].append("update"),
            "a role nobody listed": lambda d: d.append({"kind": "Role", "metadata": {"name": "x"}, "rules": [{"apiGroups": [""], "resources": ["pods"], "verbs": ["get"]}]}),
            "another holder": lambda d: next(x for x in d if x["kind"] == "ClusterRoleBinding")["subjects"].append({"kind": "Group", "name": "x"}),
            "the program may change the policy for the releases": lambda d: role(d, cr)["rules"][0]["resourceNames"].append(RELEASES),
            "an admission object that is no slot": lambda d: d.append({"apiVersion": ADM + "/v1", "kind": "ValidatingAdmissionPolicy", "metadata": {"name": "another-policy"}}),
        }
        if a.levels:
            plants["the program may write every ConfigMap where the levels are"] = lambda d: role(d, "gate-writer-levels")["rules"][0].pop("resourceNames")
            plants["the program may change the customers' list"] = lambda d: role(d, "gate-writer-levels")["rules"][1]["verbs"].append("update")
            plants["the program may write a report"] = lambda d: role(d, "gate-writer-reports")["rules"][0]["verbs"].append("update")
            plants["the check may write the levels"] = lambda d: role(d, "gate-check-levels")["rules"][0]["verbs"].append("update")
        if a.report:
            plants["the program may write every report"] = lambda d: role(d, "gate-writer-report")["rules"][1].pop("resourceNames")
            plants["the program may create a report"] = lambda d: role(d, "gate-writer-report")["rules"][0]["verbs"].append("create")
    else:
        data, errors = json.loads(text), controller_errors
        plants = {
            "one name too many": lambda d: next(r for r in d if r.get("resourceNames"))["resourceNames"].append("another-policy"),
            "one verb too many": lambda d: next(r for r in d if not r.get("resourceNames"))["verbs"].append("delete"),
            "every verb": lambda d: d.append({"apiGroups": [ADM], "resources": KINDS, "verbs": ["*"]}),
            "another admission kind": lambda d: d.append({"apiGroups": [ADM], "resources": ["validatingwebhookconfigurations"], "verbs": ["get"]}),
        }
    bad = errors(data, a)
    for e in bad:
        print("FAIL " + e)
    if bad:
        return 1
    print("PASS the rights are exactly the listed ones (%s, %d slots)" % (a.what, a.slots))
    for name, change in plants.items():
        d = copy.deepcopy(data)
        change(d)
        if not errors(d, a):
            print("FAIL planted: %s was accepted" % name)
            bad.append(name)
        else:
            print("PASS planted: %s is refused" % name)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
