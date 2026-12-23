#!/usr/bin/env python3
"""Builds and runs the kyverno CLI cases for the blueprint-contract policies.

usage: kyverno_cases.py <cases.json> <descriptor-policy.yaml> <sandbox-policy.yaml> <registration-policy.yaml> <pod-identity-policy.yaml> <resource-requests-policy.yaml> <workdir>

One kyverno test directory per case. A descriptor case starts from a valid descriptor (base "v2" in cases.json, written as block
YAML), applies its edits (`set`: dotted path -> value, `del`: dotted paths; a number in a path indexes a list), and says
whether the policy must admit ("pass"), refuse ("fail") or leave it out of scope ("skip": the CLI reports Excluded, the webhook selectors). A refusal names the exact message:
the CLI's own result check compares only pass or fail, so the message is read from the MESSAGE column of
`kyverno test --detailed-results` and compared byte for byte with the one in cases.json `messages`.
`result: error` is an evaluation error (malformed YAML; `errPrefix` starts its message). `raw` replaces the descriptor
text, `doc` the document; `noKey` leaves the data key out; `label` overrides the label value.

A descriptor case runs twice, with the same expectation: against the descriptor policy (Audit) in an ordinary namespace,
and against the sandbox policy (Deny) in a run namespace that carries the contract stamp (the label
krateo.io/contract-version=v2), so the two policies are proven to judge a descriptor alike. A case with `only` runs against
that policy alone, in the namespace its `ns` names: `plain` (no stamp), `stamped` (krateo.io/contract-version=v2) or
`stamped-other` (the label with another value). The CLI evaluates a namespaceSelector only against namespace labels it is
given, which the test's `values.namespaceSelector` does.

A case with `"policy": "registration"` is the CompositionDefinition `demo` (with `labels` and `chart`), served to the policy
with mocked context: its record `rec` ({url, version, contract, approved: {version, digest}}; null for none) as ConfigMap
blueprint-record-demo in the record namespace, beside decoys that must not be found. The registration policy looks for no
descriptor ConfigMap and reads no rollout ConfigMap and asks nothing of `contract` or `approved` (the proof is enforced at
Approve), so none is served; the cases that set them show they change nothing.

A case with `"policy": "podidentity"` is a Deployment `web` rendered by a composition: `id` is its krateo.io/composition-id
label (default a UID), `kind` its krateo.io/composition-kind label (default Web; null leaves both labels off, which the
webhook's objectSelector excludes), `podLabel` the pod template's krateo.io/composition-id (absent when null; default the
same as `id`), `group` the workload's krateo.io/composition-group (default composition.krateo.io; null leaves it off), `podKind` and
`podGroup` the pod template's krateo.io/composition-kind and -group (absent when null; default the workload's own). The context holds the CompositionDefinitions `defs` ([{name, kind, blueprint}]; default one blueprint
that generates Web), and always a decoy that is not a blueprint, because the CLI's list of a kind with no object is an error.

A case with `"policy": "resourcerequests"` is the same Deployment `web` judged by the resource requests policy (Audit only, so a
violation is reported as a fail result): `containers` is the pod template's container list (default one container with cpu and memory
requests), and `id`, `kind` and `defs` are as for pod identity.
"""
import copy, json, os, re, subprocess, sys

cases_file, policy_descriptor, policy_sandbox, policy_registration, policy_podidentity, policy_resreq, work = sys.argv[1:8]
spec = json.load(open(cases_file))
os.makedirs(work)
failures = []


def edit(doc, path, value=None, delete=False):
    parts = path.split(".")
    cur = doc
    for p in parts[:-1]:
        cur = cur[int(p)] if isinstance(cur, list) else cur[p]
    last = int(parts[-1]) if isinstance(cur, list) else parts[-1]
    if delete:
        del cur[last]
    else:
        cur[last] = value


def yaml_block(v, ind=0):
    """The document as block YAML (what a chart's toYaml writes): strings are JSON-quoted, which is valid YAML."""
    pad = " " * ind
    if isinstance(v, dict):
        out = []
        for k, x in v.items():
            if isinstance(x, (dict, list)) and x:
                out.append("%s%s:\n%s" % (pad, k, yaml_block(x, ind + 2)))
            else:
                out.append("%s%s: %s" % (pad, k, json.dumps(x)))
        return "\n".join(out)
    if isinstance(v, list):
        out = []
        for x in v:
            if isinstance(x, (dict, list)) and x:
                inner = yaml_block(x, ind + 2).lstrip(" ")
                out.append("%s- %s" % (pad, inner))
            else:
                out.append("%s- %s" % (pad, json.dumps(x)))
        return "\n".join(out)
    return pad + json.dumps(v)


DESC_LABEL = "krateo.io/blueprint-descriptor"
KEY = "blueprintContract.yaml"
RECNS = "krateo-blueprint-records"
CDCHART = {"url": "oci://ghcr.io/example/charts/demo", "version": "1.0.0"}


def descriptor_cm(dc, name, ns):
    """The ConfigMap a descriptor case (or the registration case's `d`) describes."""
    doc = copy.deepcopy(spec["bases"]["v2"])
    if "doc" in dc:
        doc = dc["doc"]
    for p, v in dc.get("set", {}).items():
        edit(doc, p, v)
    for p in dc.get("del", []):
        edit(doc, p, delete=True)
    raw = dc["raw"] if "raw" in dc else yaml_block(doc) + "\n"
    out = {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": name, "namespace": ns}}
    if dc.get("label") is not False:
        out["metadata"]["labels"] = {DESC_LABEL: dc.get("label", "true")}
    if dc.get("annotations") is not None:
        out["metadata"]["annotations"] = dc["annotations"]
    if not dc.get("noKey"):
        out["data"] = {KEY: raw}
    return out


def record_cm(name, ns, url, version, contract=None, approved=None):
    data = {"chart.url": url, "chart.version": version, "chart.digest": "sha256:" + "a" * 64}
    if contract is not None:
        data["contract.version"] = contract
    if approved:
        data.update({"approved.version": approved["version"], "approved.digest": approved["digest"]})
    return {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": name, "namespace": ns}, "data": data}


NS = {"plain": {}, "stamped": {"krateo.io/contract-version": "v2"}, "stamped-other": {"krateo.io/contract-version": "v1"}}

# (case, policy kind, policy file, policy name, namespace kind) for every run.
runs = []
for c in spec["cases"]:
    if c.get("policy") == "registration":
        runs.append((c, "registration", policy_registration, "krateo-blueprint-contract-registration", None))
    elif c.get("policy") == "podidentity":
        runs.append((c, "podidentity", policy_podidentity, "krateo-blueprint-pod-identity", None))
    elif c.get("policy") == "resourcerequests":
        runs.append((c, "resourcerequests", policy_resreq, "krateo-blueprint-resource-requests", None))
    elif c.get("only") == "descriptor":
        runs.append((c, "descriptor", policy_descriptor, "krateo-blueprint-descriptor", c["ns"]))
    elif c.get("only") == "sandbox":
        runs.append((c, "sandbox", policy_sandbox, "krateo-blueprint-descriptor-sandbox", c["ns"]))
    else:
        runs.append((c, "descriptor", policy_descriptor, "krateo-blueprint-descriptor", "plain"))
        runs.append((c, "sandbox", policy_sandbox, "krateo-blueprint-descriptor-sandbox", "stamped"))

for i, (c, kind_of, pol, polname, nsk) in enumerate(runs):
    d = os.path.join(work, "c%02d" % i)
    os.makedirs(d)
    reg = kind_of == "registration"
    values = None
    if kind_of in ("podidentity", "resourcerequests"):
        uid = c.get("id", "11111111-2222-3333-4444-555555555555")
        labels = {}
        if c.get("kind", "Web") is not None:
            labels = {"krateo.io/composition-id": uid, "krateo.io/composition-kind": c.get("kind", "Web")}
            if c.get("group", "composition.krateo.io") is not None:
                labels["krateo.io/composition-group"] = c.get("group", "composition.krateo.io")
        tmpl = {"metadata": {"labels": {"app.kubernetes.io/instance": "web-1a2b3c4d"}}, "spec": {"containers": c.get("containers", [{"name": "main", "image": "nginx", "resources": {"requests": {"cpu": "100m", "memory": "64Mi"}}}])}}
        pod = c.get("podLabel", uid)
        if pod is not None:
            tmpl["metadata"]["labels"]["krateo.io/composition-id"] = pod
        pkind = c.get("podKind", c.get("kind", "Web"))
        if pkind is not None:
            tmpl["metadata"]["labels"]["krateo.io/composition-kind"] = pkind
        pgroup = c.get("podGroup", c.get("group", "composition.krateo.io"))
        if pgroup is not None:
            tmpl["metadata"]["labels"]["krateo.io/composition-group"] = pgroup
        res = {"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "web", "namespace": "tenant-a", "labels": labels},
               "spec": {"selector": {"matchLabels": {"app.kubernetes.io/instance": "web-1a2b3c4d"}}, "template": tmpl}}
        defs = c.get("defs", [{"name": "web", "kind": "Web", "blueprint": True}])
        # The policy is rendered with its blueprint lookup relocated to v1 namespaces (see hack/kyverno-test.sh): the items are Namespaces
        # that carry a CompositionDefinition's two relevant fields, its label and its status.kind.
        items = [{"apiVersion": "v1", "kind": "Namespace",
                  "metadata": dict({"name": x["name"]},
                                   **({"labels": {"krateo.io/blueprint-contract": "true"}} if x.get("blueprint") else {})),
                  "status": {"kind": x["kind"]}} for x in defs]
        items.append({"apiVersion": "v1", "kind": "Namespace",
                      "metadata": {"name": "platform-thing"}, "status": {"kind": "Platform"}})
        open(os.path.join(d, "context.yaml"), "w").write(json.dumps({
            "apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Context", "metadata": {"name": "context"},
            "spec": {"resources": items}}))
        kind, rname = "Deployment", "web"
        reg = True  # the test file names its context
    elif reg:
        # The CompositionDefinition demo in krateo-system. Its record is blueprint-record-demo in the record namespace
        # (case key `rec`, absent when null; default: the chart the CompositionDefinition installs). Decoys that must
        # never be found for it: another blueprint's record, a same-named record in another namespace, and a descriptor
        # ConfigMap (which the policy no longer looks for).
        chart = dict(CDCHART, **c.get("chart", {}))
        res = {"apiVersion": "core.krateo.io/v1alpha1", "kind": "CompositionDefinition",
               "metadata": {"name": "demo", "namespace": "krateo-system"}, "spec": {"chart": chart}}
        if c.get("labels"):
            res["metadata"]["labels"] = c["labels"]
        resources = [descriptor_cm({"raw": "x"}, "demo-blueprint-descriptor", "krateo-system"),
                     record_cm("blueprint-record-other", RECNS, "oci://ghcr.io/example/charts/demo", "1.0.0", "v2",
                               {"version": "1.0.0", "digest": "sha256:" + "a" * 64}),
                     record_cm("blueprint-record-demo", "other", "oci://ghcr.io/example/charts/demo", "1.0.0", "v2",
                               {"version": "1.0.0", "digest": "sha256:" + "a" * 64})]
        rec = c.get("rec", {})
        if rec is not None:
            ap = rec.get("approved")
            resources.append(record_cm("blueprint-record-demo", RECNS, rec.get("url", CDCHART["url"]), rec.get("version", CDCHART["version"]),
                                       rec.get("contract"), ap))
        open(os.path.join(d, "context.yaml"), "w").write(json.dumps({
            "apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Context", "metadata": {"name": "context"},
            "spec": {"resources": resources}}))
        kind, rname = "CompositionDefinition", "demo"
    else:
        nsname = {"plain": "krateo-system"}.get(nsk, "bp-sbx-r0123456789ab")
        res = descriptor_cm(c, "descriptor-test", nsname)
        kind, rname = "ConfigMap", "descriptor-test"
        labels = dict(NS[nsk], **{"kubernetes.io/metadata.name": nsname})
        values = {"namespaceSelector": [{"name": nsname, "labels": labels}]}
    open(os.path.join(d, "resource.yaml"), "w").write(json.dumps(res))
    open(os.path.join(d, "policy.yaml"), "w").write(open(pol).read())
    want = c["result"]
    test = {
        "apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Test", "metadata": {"name": c["name"]},
        "policies": ["policy.yaml"], "resources": ["resource.yaml"], **({"context": "context.yaml"} if reg else {}),
        **({"values": values} if values else {}),
        "results": [{"policy": polname, "isValidatingPolicy": True, "kind": kind, "resources": [rname], "result": want}]}
    open(os.path.join(d, "kyverno-test.yaml"), "w").write(json.dumps(test))
    out = subprocess.run(["kyverno", "test", d, "--detailed-results", "--remove-color", "-o", "json"], capture_output=True, text=True)
    text = out.stdout + out.stderr
    problems = []
    if out.returncode != 0 or "1 tests passed and 0 tests failed" not in text:
        problems.append("kyverno test did not pass: " + " | ".join(l for l in text.splitlines() if l.strip())[-600:])
    # The result row from kyverno's structured output (-o json, --detailed-results): the message is whole. The default table
    # prints a row at most 300 characters (printer.RowCharLimit in the kyverno CLI), which cuts a long message short.
    message = None
    start = text.find("[\n")
    if start >= 0:
        try:
            rows, _ = json.JSONDecoder().raw_decode(text[start:])
            message = rows[0].get("Message") if rows else None
        except ValueError:
            problems.append("the kyverno JSON result could not be read: " + text[start:start + 200])
    if "msg" in c:
        expected = spec["messages"][c["msg"]]
        if message != expected:
            problems.append("message\n   want: %r\n   got:  %r" % (expected, message))
        if message and "planted-" in message:  # a refusal names the field and the reason, never a value that was entered
            problems.append("a planted value is in the message: %r" % message)
    elif want == "error" and not (message or "").startswith(c["errPrefix"]):
        problems.append("expected an evaluation error starting %r, got %r" % (c["errPrefix"], message))
    elif want == "skip" and message != "Excluded":
        problems.append("an object outside the policy's selectors was evaluated: %r" % message)
    elif want == "pass" and message != "success":
        problems.append("an admitted case did not report success: %r" % message)
    label = c["name"] if kind_of in ("registration", "podidentity", "resourcerequests") or "only" in c else "%s [%s]" % (c["name"], kind_of)
    print("%s %-62s %s%s" % ("FAIL" if problems else "ok  ", label, {"pass": "allow", "skip": "skip ", "fail": "deny ", "error": "error"}[want],
                             ("" if "msg" not in c else "  " + c["msg"])))
    for p in problems:
        print("   " + p)
    if problems:
        failures.append(label)
print("\n%d runs of %d cases, %d failed" % (len(runs), len(spec["cases"]), len(failures)))
sys.exit(1 if failures else 0)
