#!/usr/bin/env python3
"""Generates the kyverno CLI suites for templates/credit-sync-policy.yaml into <out>/<case>/ (policy.yaml is copied in by the caller).

One suite per llm-credit-state, because the CLI evaluates one trigger per run. All suites share one cluster: the tenant namespaces
below. A suite lists the ConfigMap tenant-credit EVERY tenant namespace must get, computed here by an independent implementation of
the contract (docs/trial-lifecycle.md), so a bug in the policy's CEL cannot also be in the expectation.

Usage: gen_credit_sync_cases.py <out dir>
"""
import json, os, sys

# (name, labelled) -> the tenant namespaces; the ones that must NOT get a ConfigMap follow.
TENANTS = ["tenant-acme", "tenant-globex", "tenant-none", "tenant-prefixonly"]
NAMESPACES = [
    ("krateo-system", {}, False),
    ("default", {}, False),
    ("tenant-acme", {"krateo.io/tenant": "true"}, False),
    ("tenant-globex", {"krateo.io/tenant": "true"}, False),
    ("tenant-none", {"krateo.io/tenant": "true"}, False),      # labelled, never has an entry
    ("tenant-prefixonly", {}, False),                          # no label, but the tenant- prefix
    ("tenant-gone", {"krateo.io/tenant": "true"}, True),       # being deleted: never written
    ("team-x", {"krateo.io/tenant": "false"}, False),          # not a tenant
]

def expect(raw):
    """The ConfigMap data for one namespace from its raw llm-credit-state value (None = no key)."""
    d = {"metered": "false", "state": "active", "reason": "", "allowanceUsd": "", "windowEnd": "", "suspendedUntil": "", "notice": "", "usedUsd": "", "usedAt": ""}
    if raw in (None, ""):
        return d
    d["metered"] = "true"
    e = json.loads(raw)
    obj = e if isinstance(e, dict) else {}
    suspended = not (isinstance(e, dict) and e.get("state") == "active")
    d["state"] = "suspended" if suspended else "active"
    if suspended and obj.get("reason") in ("trial_exhausted", "monthly_limit"):
        d["reason"] = obj["reason"]
    a = obj.get("allowanceUsd")
    if isinstance(a, (int, float)) and not isinstance(a, bool):
        d["allowanceUsd"] = ("%d" % a) if float(a).is_integer() else repr(float(a))
    if isinstance(obj.get("windowEnd"), str):
        d["windowEnd"] = obj["windowEnd"]
    if suspended and obj.get("reason") == "monthly_limit" and isinstance(obj.get("suspendedUntil"), str):
        d["suspendedUntil"] = obj["suspendedUntil"]
    for f in ("usedUsd", "usedAt"):
        if isinstance(obj.get(f), str):
            d[f] = obj[f]
    # the notice mark: the 100 % one wins over the 80 % one; a field that is not a non-empty string counts for nothing
    for mark, f in (("80", "notice80At"), ("100", "notice100At")):
        if isinstance(obj.get(f), str) and obj[f] != "":
            d["notice"] = mark
    return d

CASES = {
    # Two tenants, each with its own entry, plus a labelled tenant and a prefix-only tenant with none.
    "two-tenants": {
        "tenant-acme": json.dumps({"plan": "trial", "state": "suspended", "reason": "trial_exhausted", "spentUsd": 7.6, "allowanceUsd": 7.5, "windowEnd": None, "owner": "alice", "usedUsd": "7.60", "usedAt": "2026-12-11T11:00:00Z", "notice80At": "2026-12-11T10:00:00Z", "notice100At": "2026-12-11T11:00:00Z"}, sort_keys=True),
        "tenant-globex": json.dumps({"plan": "standard", "state": "active", "spentUsd": 33, "allowanceUsd": 40, "windowEnd": "2026-12-12T09:30:00Z", "owner": "bob", "notice80At": "2026-12-10T10:00:00Z"}, sort_keys=True),
        "tenant-gone": json.dumps({"plan": "trial", "state": "suspended", "reason": "trial_exhausted", "allowanceUsd": 7.5}, sort_keys=True),
        "tenant-nowhere": json.dumps({"plan": "trial", "state": "suspended", "reason": "trial_exhausted", "allowanceUsd": 7.5}, sort_keys=True),
    },
    # The same cluster after acme's entry disappeared (its plan became unmetered) and globex ran over its monthly allowance.
    "entry-removed-and-suspended": {
        "tenant-globex": json.dumps({"plan": "standard", "state": "suspended", "reason": "monthly_limit", "spentUsd": 41, "allowanceUsd": 40, "windowEnd": "2026-12-12T09:30:00Z", "suspendedUntil": "2026-12-12T09:30:00Z"}, sort_keys=True),
    },
    # The consumer rule: anything but "active" is suspended; an unknown reason is not copied; an allowance of 0 stays "0".
    "odd-values": {
        "tenant-acme": "[]",
        "tenant-globex": json.dumps({"state": "paused", "reason": "bogus", "allowanceUsd": 0, "windowEnd": "2026-12-12T09:30:00Z"}, sort_keys=True),
        "tenant-none": json.dumps({"state": "active", "notice80At": "", "notice100At": 5}, sort_keys=True),
    },
}

def y(s):
    return json.dumps(s)  # JSON is YAML

def main(out):
    ctx = ["apiVersion: cli.kyverno.io/v1alpha1", "kind: Context", "metadata:", "  name: context", "spec:", "  resources:"]
    for name, labels, deleting in NAMESPACES:
        ctx += ["  - apiVersion: v1", "    kind: Namespace", "    metadata:", f"      name: {name}"]
        if labels:
            ctx += ["      labels:"] + [f"        {k}: {y(v)}" for k, v in labels.items()]
        if deleting:
            ctx += ['      deletionTimestamp: "2026-12-10T00:00:00Z"']
    values = "apiVersion: cli.kyverno.io/v1alpha1\nkind: Values\nmetadata:\n  name: values\nnamespaceSelector:\n- name: krateo-system\n  labels:\n    kubernetes.io/metadata.name: krateo-system\n"
    for case, data in CASES.items():
        d = os.path.join(out, case)
        os.makedirs(os.path.join(d, "generated"), exist_ok=True)
        open(os.path.join(d, "context.yaml"), "w").write("\n".join(ctx) + "\n")
        open(os.path.join(d, "values.yaml"), "w").write(values)
        trig = ["apiVersion: v1", "kind: ConfigMap", "metadata:", "  name: llm-credit-state", "  namespace: krateo-system",
                "  labels:", "    app.kubernetes.io/managed-by: trial-reaper", "data:"]
        trig += [f"  {k}: {y(v)}" for k, v in sorted(data.items())]
        open(os.path.join(d, "resources.yaml"), "w").write("\n".join(trig) + "\n")
        docs = []
        for ns in sorted(TENANTS):
            e = expect(data.get(ns))
            docs.append("\n".join(["apiVersion: v1", "kind: ConfigMap", "metadata:", "  name: tenant-credit", f"  namespace: {ns}",
                                   "  labels:", "    app.kubernetes.io/managed-by: trial-reaper", "    app.kubernetes.io/component: credit-sync", "data:"]
                                  + [f"  {k}: {y(v)}" for k, v in sorted(e.items())]))
        open(os.path.join(d, "generated", "tenants.yaml"), "w").write("\n---\n".join(docs) + "\n")
        open(os.path.join(d, "kyverno-test.yaml"), "w").write(f"""apiVersion: cli.kyverno.io/v1alpha1
kind: Test
metadata:
  name: credit-sync-{case}
policies:
- policy.yaml
resources:
- resources.yaml
context: context.yaml
variables: values.yaml
results:
- isGeneratingPolicy: true
  kind: ConfigMap
  policy: trial-reaper-credit-sync
  resources:
  - llm-credit-state
  generatedResource: generated/tenants.yaml
  result: pass
""")

if __name__ == "__main__":
    main(sys.argv[1])
