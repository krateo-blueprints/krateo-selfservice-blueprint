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

# Every call of the kyverno CLI has a time limit (seconds, KYVERNO_CALL_TIMEOUT, default 120): a call that does not answer in time ends as a failed
# case that names the case, instead of holding the whole job until its own limit. A call that is cut short is returned with exit code 124 and the
# message in its error output, so every check below that reads the output fails on it.
CALL_TIMEOUT = int(os.environ.get("KYVERNO_CALL_TIMEOUT", "120"))


def kyverno(args, case):
    try:
        return subprocess.run(["kyverno"] + args, capture_output=True, text=True, timeout=CALL_TIMEOUT)
    except subprocess.TimeoutExpired:
        return subprocess.CompletedProcess(["kyverno"] + args, 124, "", "TIMEOUT: kyverno %s did not answer within %d s for the case %s" % (args[0], CALL_TIMEOUT, case))

cases_file, rendered, work = sys.argv[1:4]
spec = json.load(open(cases_file))

BG = "system:serviceaccount:kyverno:kyverno-background-controller"
CLEANUP = "system:serviceaccount:kyverno:kyverno-cleanup-controller"
USERS = {
    "approver": {"username": "admin-a", "groups": ["admins", "system:authenticated"]},
    "tenant": {"username": "alice", "groups": ["tenants", "system:authenticated"]},
    "approver-agent": {"username": "admin-a", "groups": ["admins", "krateo:principal:delegated", "system:authenticated"]},
    "approver-gold-agent": {"username": "admin-a", "groups": ["admins", "krateo:loa:2", "krateo:principal:delegated", "system:authenticated"]},
    "nogroups": {"username": "alice"},
    # The typed-values guard asks for the step-up group (the installer maps acr gold to it) on top of approverGroups.
    "approver-gold": {"username": "admin-a", "groups": ["admins", "krateo:loa:2", "system:authenticated"]},
    "tenant-gold": {"username": "alice", "groups": ["tenants", "krateo:loa:2", "system:authenticated"]},
    "gold-only": {"username": "gina", "groups": ["krateo:loa:2"]},
    "platform": {"username": BG, "groups": ["system:serviceaccounts", "system:serviceaccounts:kyverno"]},
    "cleanup": {"username": CLEANUP, "groups": ["system:serviceaccounts", "system:serviceaccounts:kyverno"]},
    "runner-own": {"username": "system:serviceaccount:krateo-sandbox:sandbox-runner", "groups": ["system:serviceaccounts"],
                   "extra": {"authentication.kubernetes.io/pod-name": ["sandbox-runner-r1-abcde"]}},
    "runner-other-pod": {"username": "system:serviceaccount:krateo-sandbox:sandbox-runner", "groups": ["system:serviceaccounts"],
                         "extra": {"authentication.kubernetes.io/pod-name": ["sandbox-runner-r2-zzzzz"]}},
    "runner-no-pod": {"username": "system:serviceaccount:krateo-sandbox:sandbox-runner", "groups": ["system:serviceaccounts"]},
    # The real runner's account is per run: sandbox-runner-<runId>.
    "run-sa-own": {"username": "system:serviceaccount:krateo-sandbox:sandbox-runner-r1", "groups": ["system:serviceaccounts"],
                   "extra": {"authentication.kubernetes.io/pod-name": ["sandbox-runner-r1-abcde"]}},
    "run-sa-of-another-run": {"username": "system:serviceaccount:krateo-sandbox:sandbox-runner-r2", "groups": ["system:serviceaccounts"],
                              "extra": {"authentication.kubernetes.io/pod-name": ["sandbox-runner-r1-abcde"]}},
    "run-sa-other-pod": {"username": "system:serviceaccount:krateo-sandbox:sandbox-runner-r1", "groups": ["system:serviceaccounts"],
                         "extra": {"authentication.kubernetes.io/pod-name": ["sandbox-runner-r2-zzzzz"]}},
    "other-sa": {"username": "system:serviceaccount:other:kyverno-background-controller", "groups": ["system:serviceaccounts"]},
}
SBX, RECNS = "krateo-sandbox", "krateo-blueprint-records"
VALNS = "krateo-blueprint-sandbox-values"  # the typed test values live in a namespace of their own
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


def record(kind, bp, extra=None):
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
    for k, v in (extra or {}).items():  # a null value removes the key
        if v is None:
            d.pop(k, None)
        else:
            d[k] = v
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
    if c.get("typed"):  # the policies as rendered with the typed test values on (hack/kyverno-test.sh)
        return {"run": ("run-policy-typed.yaml", "GeneratingPolicy"), "reason": ("reason-guard-typed.yaml", "ValidatingPolicy"),
                "namespace": ("namespace-guard-typed.yaml", "ValidatingPolicy"), "writeback": ("writeback-typed-cli.yaml", "MutatingPolicy")}[c["p"]]
    if c.get("real"):  # the policies as rendered with runner.mode real (hack/kyverno-test.sh)
        return {"run": ("run-policy-real.yaml", "GeneratingPolicy"), "reason": ("reason-guard-real.yaml", "ValidatingPolicy"),
                "request": ("request-policy-real.yaml", "ValidatingPolicy"), "stamp": ("request-policy-real.yaml", "MutatingPolicy"),
                "writeback": ("writeback-real-cli.yaml", "MutatingPolicy")}[c["p"]]
    return {"values": ("values-guard.yaml", "ValidatingPolicy"), "values-stamp": ("values-guard.yaml", "MutatingPolicy"),
            "request": ("request-policy.yaml", "ValidatingPolicy"), "stamp": ("request-policy.yaml", "MutatingPolicy"),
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


# The values hack/kyverno-test.sh renders the real-mode policies with.
DNS_CIDR = "192.0.2.53/32"
REAL_DEADLINE = "2026-12-05T08:15:00Z"  # REAL_CREATED + startAfterSeconds 600 + observationSeconds 300
REAL_CREATED = "2026-12-05T08:00:00Z"


def real_objects(bp, rid, ns, labels, digest, metering="host", usage="", contract="", typed=None, typed_doc_bytes=""):
    """What the run policy generates beyond the stub's, and instead of the stub's, with runner.mode real."""
    sa = "sandbox-runner-" + rid
    subject = [{"kind": "ServiceAccount", "name": sa, "namespace": SBX}]
    def np(name, spec):
        return {"apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy", "metadata": {"name": name, "namespace": ns}, "spec": spec}
    inns = [
        {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "RoleBinding", "metadata": {"name": "sandbox-runner", "namespace": ns},
         "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": "krateo-sandbox-runner"}, "subjects": subject},
        np("allow-dns", {"podSelector": {}, "policyTypes": ["Egress"], "egress": [{
            "to": [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "kube-system"}}, "podSelector": {"matchLabels": {"k8s-app": "kube-dns"}}},
                   {"ipBlock": {"cidr": DNS_CIDR}}],
            "ports": [{"protocol": "UDP", "port": 53}, {"protocol": "TCP", "port": 53}]}]}),
        np("allow-same-namespace", {"podSelector": {}, "policyTypes": ["Ingress", "Egress"],
            "ingress": [{"from": [{"podSelector": {}}]}], "egress": [{"to": [{"podSelector": {}}]}]}),
        np("collector-egress-gateway", {"podSelector": {"matchLabels": {"app.kubernetes.io/name": "opentelemetry-collector", "app.kubernetes.io/instance": "sandbox-collector"}},
            "policyTypes": ["Egress"], "egress": [{
            "to": [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "krateo-system"}},
                    "podSelector": {"matchLabels": {"app.kubernetes.io/component": "krateo-otel-gateway"}}}],
            "ports": [{"protocol": "TCP", "port": 4317}]}]}),
    ]
    access = [
        {"apiVersion": "v1", "kind": "ServiceAccount", "metadata": {"name": sa, "namespace": SBX, "labels": labels}},
        {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "RoleBinding", "metadata": {"name": sa, "namespace": SBX, "labels": labels},
         "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": "sandbox-runner"}, "subjects": subject},
    ]
    env = [("RUN_ID", rid), ("RUN_NAMESPACE", ns), ("BLUEPRINT", bp), ("CHART_URL", "oci://x/" + bp), ("CHART_VERSION", "1.0.0"), ("CHART_DIGEST", digest), ("CONTRACT_VERSION", contract)]
    if typed is not None:  # the typed test values are on: TYPED_VALUES is v1 only when the run has a copy
        env.append(("TYPED_VALUES", "v1" if typed != "none" else ""))
    env = [{"name": k, "value": v} for k, v in env]
    if typed is not None:  # the typed bytes come from the pod's own annotation through the downward API (a fieldRef: nothing is expanded in it)
        env.append({"name": "TYPED_VALUES_DOC", "valueFrom": {"fieldRef": {"fieldPath": "metadata.annotations['krateo.io/sandbox-typed-values']"}}})
    env += [{"name": "POD", "valueFrom": {"fieldRef": {"fieldPath": "metadata.name"}}},
            {"name": "POD_NAMESPACE", "valueFrom": {"fieldRef": {"fieldPath": "metadata.namespace"}}}]
    env += [{"name": k, "value": v} for k, v in [
        ("COLLECTOR_CHART", "oci://ghcr.io/krateo-platformops/charts/otel-collector-daemonset"), ("COLLECTOR_VERSION", "0.1.48"),
        ("COLLECTOR_DIGEST", "sha256:83abadcc5538befcb0ae88be77f389f94e7f5149a3c1545e3c8cd9560b676e64"),
        ("GATEWAY_ENDPOINT", "krateo-otel-gateway.krateo-system.svc:4317"), ("SANDBOX_DEADLINE", REAL_DEADLINE), ("METERING", metering), ("SANDBOX_DECLARED", usage), ("SETTLE_SECONDS", "120"),
        ("INSTALL_TIMEOUT", "600"), ("COLLECTOR_TIMEOUT", "180"), ("PULL_TIMEOUT", "120"), ("PLAIN_HTTP_REGISTRIES", "")]]
    job = {"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": "sandbox-runner-" + rid, "namespace": SBX, "labels": labels},
           "spec": {"backoffLimit": 0, "activeDeadlineSeconds": 2700, "template": {"metadata": {"labels": labels, **({"annotations": ({"krateo.io/sandbox-typed-values": typed_doc_bytes} if typed_doc_bytes else {})} if typed is not None else {})}, "spec": {
               "serviceAccountName": sa, "restartPolicy": "Never",
               "securityContext": {"runAsNonRoot": True, "runAsUser": 100, "seccompProfile": {"type": "RuntimeDefault"}},
               "containers": [{"name": "runner", "image": "ghcr.io/krateo-blueprints/blueprint-sandbox-runner:0.0.0-ci", "env": env,
                   "resources": {"requests": {"cpu": "100m", "memory": "128Mi"}, "limits": {"cpu": "1", "memory": "512Mi"}},
                   "securityContext": {"allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True, "capabilities": {"drop": ["ALL"]}},
                   "volumeMounts": [{"name": "tmp", "mountPath": "/tmp"}]}],
               "volumes": [{"name": "tmp", "emptyDir": {}}]}}}}
    vlabels = {"krateo.io/sandbox-run-id": rid, "krateo.io/sandbox-blueprint": bp, "krateo.io/sandbox-role": "verdict"}
    venv = [{"name": k, "value": v} for k, v in [
        ("RUN_ID", rid), ("BLUEPRINT", bp), ("RUNNER_NAMESPACE", SBX), ("RUNNER_JOB", "sandbox-runner-" + rid),
        ("RESULT_NAMESPACE", "krateo-sandbox-verdict"), ("RESULT_TTL", "2h"), ("SANDBOX_DEADLINE", REAL_DEADLINE), ("METERING", metering),
        ("DECLARED", usage), ("WAIT_TIMEOUT", "2700"), ("CALL_TIMEOUT", "15"), ("ATTEMPTS", "3"), ("RETRY_SECONDS", "20"), ("ENDPOINT_SECRET", "clickhouse-sandbox-endpoint")]]
    vjob = {"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": "sandbox-verdict-" + rid, "namespace": "krateo-sandbox-verdict", "labels": vlabels},
            "spec": {"backoffLimit": 0, "activeDeadlineSeconds": 1425, "template": {
                "metadata": {"labels": {"krateo.io/sandbox-run-id": rid, "krateo.io/sandbox-role": "verdict"}}, "spec": {
                "serviceAccountName": "sandbox-verdict", "restartPolicy": "Never",
                "securityContext": {"runAsNonRoot": True, "runAsUser": 100, "fsGroup": 100, "seccompProfile": {"type": "RuntimeDefault"}},
                "containers": [{"name": "verdict", "image": "ghcr.io/krateo-blueprints/blueprint-sandbox-runner:0.0.0-ci", "command": ["/verdict"], "env": venv,
                    "resources": {"requests": {"cpu": "10m", "memory": "32Mi"}, "limits": {"cpu": "200m", "memory": "128Mi"}},
                    "securityContext": {"allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True, "capabilities": {"drop": ["ALL"]}},
                    "volumeMounts": [{"name": "clickhouse", "mountPath": "/clickhouse", "readOnly": True}] if metering == "adapter" else []}],
                "volumes": [{"name": "clickhouse", "secret": {"secretName": "clickhouse-sandbox-endpoint", "defaultMode": 288, "optional": True}}] if metering == "adapter" else []}}}}
    return inns, access, job, vjob


def generated(bp, uid, digest, requester, real=False, metering="host", usage="", contract="", typed_doc=False):
    """typed_doc: False when the typed values are off; None when on and there is no object; else the document (a string)."""
    rid = "r" + uid.replace("-", "")[:12]
    ns = "bp-sbx-" + rid
    labels = {"krateo.io/sandbox-run-id": rid, "krateo.io/sandbox-blueprint": bp}
    if real:
        thash = None if typed_doc is False else ("none" if not typed_doc else hashlib.sha256(typed_doc.encode("utf-8")).hexdigest())
        inns, access, job, vjob = real_objects(bp, rid, ns, labels, digest, metering, usage, contract, thash, typed_doc or "")
    objs = [
        {"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": ns,
            "labels": dict(labels, **{"cleanup.kyverno.io/ttl": "2h", "pod-security.kubernetes.io/enforce": "baseline", "pod-security.kubernetes.io/warn": "restricted"},
                              **({"krateo.io/contract-version": "v2"} if contract == "v2" else {})),
            "annotations": {"krateo.io/blueprint": bp, "krateo.io/tenant-username": "sandbox-test", "krateo.io/chart-digest": digest, "krateo.io/requested-by": requester,
                                **({"krateo.io/chart-metering": metering} if real else {}),
                                **({"krateo.io/typed-values-sha256": thash} if real and typed_doc is not False else {})}}},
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
             "containers": [{"name": "runner", "image": "curlimages/curl:8.24.0@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c", "command": ["sh", "/stub/run.sh"],
                 "env": [{"name": "BLUEPRINT", "value": bp}, {"name": "SLEEP", "value": "5"},
                         {"name": "NS", "valueFrom": {"fieldRef": {"fieldPath": "metadata.namespace"}}},
                         {"name": "POD", "valueFrom": {"fieldRef": {"fieldPath": "metadata.name"}}},
                         {"name": "JOB", "valueFrom": {"fieldRef": {"fieldPath": "metadata.labels['job-name']"}}}],
                 "securityContext": {"allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}},
                 "volumeMounts": [{"name": "stub", "mountPath": "/stub"}]}],
             "volumes": [{"name": "stub", "configMap": {"name": "sandbox-runner-stub"}}]}}}}]
    if real:
        # the namespace, quota, limits and default-deny are the same; the run namespace's binding and policies, the run's
        # account in the sandbox namespace, and the Job are the real ones
        objs = objs[:4] + inns + access + [job, vjob]
    return rid, objs


import hashlib


# Stand-ins for strings shaped like credentials, assembled here so that no file of the repository holds one.
FAKE = {"@@pem@@": "-----" + "BEGIN EXAMPLE-----", "@@jwt@@": "ey" + "Jhbm9uZSJ9ZXhhbXBsZQ.ey" + "Jzb21lIjoiZXhhbXBsZSJ9",
        "@@aws@@": "AK" + "IA" + "0" * 16, "@@ghp@@": "gh" + "p_" + "x" * 20, "@@gho@@": "gh" + "o_" + "x" * 20, "@@ghs@@": "gh" + "s_" + "x" * 20,
        "@@ghpat@@": "github" + "_pat_" + "x" * 20, "@@glpat@@": "glp" + "at-" + "x" * 20,
        "@@mixed16@@": "Xy9k" + "Q2Lm" + "N8pR" + "t5Vw", "@@mixed16b@@": "Ab3d" + "E6gH" + "9jK2" + "mN5p",
        "@@hex20@@": "0123456789" + "abcdef" + "0123", "@@hex20b@@": "abcdef" + "0123456789" + "abcd", "@@hex15@@": "abcdef" + "012345678",
        "@@redisurl@@": "red" + "is://" + ":" + "Zq8r" + "T2xw" + "@cache.internal:6379", "@@asia@@": "AS" + "IA" + "0" * 16,
        "@@aiza@@": "AI" + "za" + "x" * 35, "@@sk@@": "s" + "k-" + "x" * 24, "@@npm@@": "np" + "m_" + "x" * 30, "@@xox@@": "xo" + "xb-" + "1234567890" + "abc",
        "@@basic@@": "Ba" + "sic " + "dXNlcjpw" + "YXNz", "@@slack@@": "https://hooks." + "slack.com/" + "services/" + "T0/B0/" + "xxxx",
        "@@pwdeq@@": "Server=db;Pass" + "word=" + "Zq8rT2x", "@@pwdeqlow@@": "host=db;pw" + "d=" + "Zq8rT2x"}


def values_doc(c):
    """The document of a values case: "doc" as written, or one generated: {"bytes": n} (n bytes of ASCII), {"mb": n} (n two-byte
    characters, so n characters and 2n bytes), {"depth": n} (n nested maps, the innermost holding one scalar)."""
    g = c.get("gen")
    if g is None:
        doc = c.get("doc", "a: 1\n")
        for k, v in FAKE.items():
            doc = doc.replace(k, v)
        return doc
    if "bytes" in g:
        return "k: " + "a" * (g["bytes"] - 4) + "\n"
    if "mb" in g:
        return "k: " + "\u00e9" * g["mb"] + "\n"
    if "depth" in g:
        n, out = g["depth"], ""
        for i in range(n):
            out += "  " * i + ("a:\n" if i < n - 1 else "a: 1\n")
        return out
    raise SystemExit("unknown gen " + repr(g))


def values_object(c, user):
    """The ConfigMap a values case submits. The stamps are what the stamp policy sets (who, when, sha256 of the exact bytes), unless the case
    changes them: the guard judges the object AFTER the mutation."""
    bp = c.get("bp", "web")
    doc = values_doc(c)
    ann = {"krateo.io/values-set-by": user["username"], "krateo.io/values-set-at": "2026-12-05T08:00:00Z",
           "krateo.io/values-sha256": hashlib.sha256(doc.encode("utf-8")).hexdigest()}
    ann = merged(ann, c.get("annotations"))
    data = {"values.yaml": doc} if "data" not in c else c["data"]
    o = cm(c.get("object", "blueprint-sandbox-values-" + bp), VALNS, data, labels=c.get("labels"), annotations=ann)
    if c.get("binary"):
        o["binaryData"] = {"values.yaml": "YTogMQo="}
    return o


def build(c, d):
    """Writes resource, context and expectations into d; returns (kind, resource name, result fields, multi-doc writer)."""
    p, bp = c["p"], c.get("bp", "web")
    ctx, extra, res = [], {}, None
    if p in ("request", "stamp", "run"):
        stamped = {"krateo.io/requested-by": "admin-a", "krateo.io/chart-digest": DIGEST, "krateo.io/chart-version": "1.0.0", "krateo.io/chart-url": c.get("stamp_url", "oci://x/" + bp)}
        stamped["krateo.io/chart-contract"] = c.get("contract", "")
        if c.get("real"):
            stamped.update({"krateo.io/chart-metering": c.get("metering", "host"), "krateo.io/chart-usage": c.get("usage", "")})
        ann = merged(stamped if p != "stamp" else {}, c.get("annotations"))
        lab = merged({"cleanup.kyverno.io/ttl": "2h"} if p == "request" else {}, c.get("labels"))
        name = c.get("object", "run-" + bp)
        data = c.get("data", {"blueprint": bp})
        res = cm(name, SBX, data if data is not None else None, labels=lab, annotations=ann)
        res["metadata"]["uid"] = c.get("uid", UID)
        if c.get("real"):
            res["metadata"]["creationTimestamp"] = REAL_CREATED
        if p != "run" and c.get("record", "valid") != "none":
            rx = dict(c.get("record_extra") or {})
            if c.get("contract") == "v2":
                rx["contract.version"] = "v2"
            ctx.append(cm("blueprint-record-" + bp, RECNS, record(c.get("record", "valid"), bp, rx)))
        if p == "run" and c.get("typed"):  # the blueprint's record is there in a real run; the CLI cannot list a namespace that holds nothing
            ctx.append(cm("blueprint-record-" + bp, RECNS, record("valid", bp)))
        if p == "run" and c.get("other_typed"):  # a values object of ANOTHER blueprint is there and must not be read
            ctx.append(cm("blueprint-sandbox-values-api", VALNS, {"values.yaml": "x: 1\n"}))
        if p == "run" and c.get("typed") and c.get("typed_doc") is not None:
            ctx.append(cm("blueprint-sandbox-values-" + bp, VALNS, {"values.yaml": c["typed_doc"]}))
        for i in range(c.get("running", 0)):
            ctx.append(namespace("bp-sbx-r%012d" % i))
        ctx.append(namespace("tenant-alice"))  # a namespace that is not a run namespace is not counted
    elif p in ("values", "values-stamp"):
        res = values_object(c, USERS[c["user"]])
        if p == "values-stamp":
            res["metadata"]["annotations"] = {}
        if c.get("record", "valid") != "none":
            ctx.append(cm("blueprint-record-" + c.get("bp", "web"), RECNS, record("valid", c.get("bp", "web"))))
        ctx.append(namespace("tenant-alice"))
    elif p == "reason":
        res = {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "sandbox-runner-r1-abcde", "namespace": SBX,
               "annotations": c.get("annotations", {}), "labels": c.get("labels", {})}, "spec": {"containers": [{"name": "runner", "image": "x"}]}}
    elif p == "namespace":
        res = namespace(c["ns"], c.get("labels"), c.get("annotations"))
    elif p == "writeback":
        res = None
    elif p in ("teardown", "teardown-pods"):
        res = None
    return res, ctx, extra


def contract_expect(c, bp, exp):
    """tested-contract in the write-back patch: a stamped run writes v2 on a pass and the empty string on a failure; an
    unstamped run removes the key when it is there (a real deletion) and changes nothing when it is not."""
    key = bp + ".tested-contract"
    if c.get("contract") == "v2":
        exp["data"][key] = "v2" if c["last-test"].startswith("Passed") else ""
    else:
        exp["data"].pop(key, None)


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
    if p in ("request", "stamp", "run", "namespace", "reason", "values", "values-stamp"):
        res, ctx, _ = build(c, d)
        dump(os.path.join(d, "resource.yaml"), res)
        test["resources"] = ["resource.yaml"]
        rname = res["metadata"]["name"]
        kind = res["kind"]
    if p == "values-stamp":
        # The stamp carries a clock (values-set-at), which a kyverno test's patchedResources cannot compare: apply the policy and read the
        # annotations of the result. Expected: set-by = the requester, sha256 = the digest of the exact bytes, set-at an RFC 3339 time.
        dump(os.path.join(d, "userinfo.yaml"), {"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "UserInfo", "metadata": {"name": "user"}, "userInfo": USERS[c["user"]]})
        res["metadata"]["annotations"] = c.get("preset") or {}
        dump(os.path.join(d, "resource.yaml"), res)
        out = kyverno(["apply", os.path.join(d, "policy.yaml"), "--resource", os.path.join(d, "resource.yaml"),
                       "--userinfo", os.path.join(d, "userinfo.yaml")], c["name"])
        text = out.stdout + out.stderr
        got = dict(re.findall(r"^\s+(krateo\.io/values-[a-z0-9-]+): \"?([^\"\n]+)\"?$", text, re.M))
        want_sha = hashlib.sha256(values_doc(c).encode("utf-8")).hexdigest()
        problems = [text] if out.returncode == 124 else []
        if got.get("krateo.io/values-set-by") != USERS[c["user"]]["username"]:
            problems.append("values-set-by: %r" % got.get("krateo.io/values-set-by"))
        if got.get("krateo.io/values-sha256") != want_sha:
            problems.append("values-sha256: %r want %r" % (got.get("krateo.io/values-sha256"), want_sha))
        if not re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?(Z|[+-]\d\d:\d\d)", got.get("krateo.io/values-set-at", "")):
            problems.append("values-set-at: %r" % got.get("krateo.io/values-set-at"))
        print("%s %-44s %s" % ("FAIL" if problems else "ok  ", c["name"], result))
        for q in problems:
            print("   " + q)
        if problems:
            failures.append(c["name"])
        continue
    if p in ("request", "namespace", "reason", "values"):
        dump(os.path.join(d, "userinfo.yaml"), {"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "UserInfo", "metadata": {"name": "user"}, "userInfo": USERS[c["user"]]})
        test["userinfo"] = "userinfo.yaml"
        test["results"] = [{"policy": {"request": "krateo-sandbox-request", "namespace": "krateo-sandbox-namespace", "reason": "krateo-sandbox-reason", "values": "krateo-sandbox-values"}[p], "isValidatingPolicy": True,
                            "kind": kind, "resources": [rname], "operation": op, "result": result}]
    elif p == "stamp":
        dump(os.path.join(d, "userinfo.yaml"), {"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "UserInfo", "metadata": {"name": "user"}, "userInfo": USERS[c["user"]]})
        test["userinfo"] = "userinfo.yaml"
        r = {"policy": "krateo-sandbox-request-stamp", "isMutatingPolicy": True, "kind": kind, "resources": [rname], "result": result}
        if "patched" in c:
            exp = copy.deepcopy(res)
            exp["metadata"]["labels"] = {"cleanup.kyverno.io/ttl": "2h"}
            exp["metadata"]["annotations"] = dict({"krateo.io/chart-contract": c.get("contract", "")}, **c["patched"])
            dump(os.path.join(d, "patched.yaml"), exp)
            r["patchedResources"] = "patched.yaml"
        test["results"] = [r]
    elif p == "run":
        r = {"policy": "krateo-sandbox-run", "isGeneratingPolicy": True, "kind": kind, "resources": [rname], "result": result}
        if result == "pass":
            rid, objs = generated(bp, c.get("uid", UID), c.get("digest", DIGEST), c.get("requester", "admin-a"), c.get("real", False), c.get("metering", "host"), c.get("usage", ""), c.get("contract", ""),
                                  (c.get("typed_doc") or "") if c.get("typed") else False)
            with open(os.path.join(d, "generated.yaml"), "w") as f:
                f.write("\n---\n".join(json.dumps(o) for o in objs))
            r["generatedResource"] = "generated.yaml"
        test["results"] = [r]
    elif p == "writeback" and not c.get("real"):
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
            if c.get("contract") == "v2":
                ns_labels["krateo.io/contract-version"] = "v2"
            ns_ann = {"krateo.io/blueprint": bp if ns_ok != "other-blueprint" else "api", "krateo.io/chart-digest": c.get("digest", DIGEST)}
            if c.get("digest") == "":
                del ns_ann["krateo.io/chart-digest"]
            ctx.append(namespace("bp-sbx-" + rid, ns_labels, ns_ann))
        if c.get("verdict", "pass") != "none":
            ctx.append(cm("sandbox-stub-verdict", SBX, {"verdict": c.get("verdict", "pass")}))
        target = cm("blueprint-rollout", "krateo-system", {"web.stage": "platform", "api.stage": "all", "api.last-test": "Passed;rold;2026-01-01T00:00:00Z", "api.tested-digest": "sha256:old"})
        target["data"].update(c.get("rollout_data", {}))
        ctx.append(copy.deepcopy(target))
        dump(os.path.join(d, "job.yaml"), job)
        dump(os.path.join(d, "target.yaml"), target)
        exp = copy.deepcopy(target)
        exp["metadata"]["labels"] = {"app.kubernetes.io/managed-by": "kyverno"}  # the CLI's own stamp on a mutated target
        if c.get("last-test"):
            exp["data"][bp + ".last-test"] = c["last-test"]
            exp["data"][bp + ".tested-digest"] = c.get("tested", DIGEST)
            contract_expect(c, bp, exp)
        dump(os.path.join(d, "patched.yaml"), exp)
        test.update({"resources": ["job.yaml"], "targetResources": ["target.yaml"]})
        test["results"] = [{"policy": "krateo-sandbox-writeback", "isMutatingPolicy": True, "kind": "ConfigMap", "resources": ["blueprint-rollout"],
                            "patchedResources": "patched.yaml", "operation": "UPDATE", "result": result}]
        kind = "ConfigMap"
    elif p == "writeback" and c.get("real"):
        # Real mode: the trigger is the platform's verdict Job in krateo-system; the runner Job, its pod, the run namespace, the
        # result ConfigMap and the rollout ConfigMap are what the policy reads.
        rid = c.get("runId", RID)
        vjob = {"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": "sandbox-verdict-" + rid, "namespace": "krateo-sandbox-verdict",
                "labels": {"krateo.io/sandbox-run-id": rid, "krateo.io/sandbox-blueprint": bp, "krateo.io/sandbox-role": "verdict"}},
                "status": {"conditions": c["conditions"]}}
        rjob = {"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": "sandbox-runner-" + rid, "namespace": SBX,
                "labels": {"krateo.io/sandbox-run-id": rid, "krateo.io/sandbox-blueprint": bp}},
                "status": {"conditions": c.get("runner", [{"type": "Complete", "status": "True", "lastTransitionTime": "2026-12-05T08:09:00Z"}])}}
        pod = {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "sandbox-runner-" + rid + "-abcde", "namespace": SBX,
               "labels": {"job-name": "sandbox-runner-" + rid}}}
        pann = {}
        if c.get("runner_reason"):
            pann["krateo.io/sandbox-reason"] = c["runner_reason"]
        pann.update(c.get("pod_annotations") or {})
        if pann:
            pod["metadata"]["annotations"] = pann
        ctx = [vjob, rjob, pod]
        ns_ok = c.get("namespace", "ok")
        if ns_ok != "missing":
            ns_labels = {"krateo.io/sandbox-run-id": rid, "krateo.io/sandbox-blueprint": bp}
            if c.get("contract") == "v2":
                ns_labels["krateo.io/contract-version"] = "v2"
            ns_ann = {"krateo.io/blueprint": bp, "krateo.io/chart-digest": c.get("digest", DIGEST)}
            if c.get("metering", "host") != "absent":
                ns_ann["krateo.io/chart-metering"] = c.get("metering", "host")
            ns_ann.update(c.get("ns_annotations") or {})
            ctx.append(namespace("bp-sbx-" + rid, ns_labels, ns_ann))
        if c.get("result_cm") is not None:
            data = {"schema": "1", "runId": rid, "blueprint": bp, "deadline": REAL_DEADLINE, "evaluatedAt": REAL_DEADLINE}
            data.update(c["result_cm"])
            ctx.append(cm("sandbox-verdict-" + rid, "krateo-sandbox-verdict", data))
        target = cm("blueprint-rollout", "krateo-system", {"web.stage": "platform", "api.stage": "all", "api.last-test": "Passed;rold;2026-01-01T00:00:00Z", "api.tested-digest": "sha256:old"})
        target["data"].update(c.get("rollout_data", {}))
        ctx.append(copy.deepcopy(target))
        dump(os.path.join(d, "job.yaml"), vjob)
        dump(os.path.join(d, "target.yaml"), target)
        exp = copy.deepcopy(target)
        exp["metadata"]["labels"] = {"app.kubernetes.io/managed-by": "kyverno"}
        if c.get("last-test"):
            exp["data"][bp + ".last-test"] = c["last-test"]
            exp["data"][bp + ".tested-digest"] = c.get("tested", DIGEST)
            contract_expect(c, bp, exp)
            if c.get("typed"):
                exp["data"][bp + ".tested-values-typed"] = c["typed_expect"]
                exp["data"][bp + ".tested-values-chart"] = c["chart_expect"]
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
    out = kyverno(["test", d, "--detailed-results", "--remove-color"], c["name"])
    text = out.stdout + out.stderr
    problems = []
    if out.returncode != 0 or re.search(r"[1-9][0-9]* tests failed", text) or "0 tests passed" in text:
        problems.append("kyverno test did not pass: " + " | ".join(l for l in text.splitlines() if l.strip())[-700:])
    if p == "run" and c.get("typed") and result == "pass":
        # The CLI's generatedResource check flags an object that is generated and not expected, but NOT one that is expected and missing
        # (measured: a policy that never generates the copy passes). So the set of generated (kind, name) is compared here, both ways.
        outdir = os.path.join(d, "generated-out")
        os.makedirs(outdir)
        ap = kyverno(["apply", os.path.join(d, "policy.yaml"), "--resource", os.path.join(d, "resource.yaml"),
                      "--context-file", os.path.join(d, "context.yaml"), "-o", outdir], c["name"])
        if ap.returncode == 124:
            problems.append(ap.stderr)
        got = set()
        for f in os.listdir(outdir):
            for doc in re.split(r"^---\s*$", open(os.path.join(outdir, f)).read(), flags=re.M):
                kind = re.search(r"^kind: (\S+)\s*$", doc, re.M)
                name = re.search(r"^metadata:\n(?:(?:[ ]{4}.*|)\n)*?[ ]{4}name: (\S+)\s*$", doc, re.M)
                if kind and name:
                    got.add((kind.group(1), name.group(1)))
        want_set = {(o["kind"], o["metadata"]["name"]) for o in objs}
        if got != want_set:
            problems.append("generated objects differ: missing %s, unexpected %s" % (sorted(want_set - got), sorted(got - want_set)))
    msg = message_of(text)
    # No message may carry a typed value: every case document that holds the marker UNIQMARK must not see it come back, in the message
    # or anywhere in the CLI's output (an evaluator's error text included).
    if "UNIQMARK" in json.dumps(c) and "UNIQMARK" in text:
        problems.append("a typed value came back in the output of the CLI (the marker UNIQMARK appears)")
    if want_msg is not None:
        if msg != want_msg:
            problems.append("message\n   want: %r\n   got:  %r" % (want_msg, msg))
    elif result == "pass" and p in ("request", "namespace", "values") and msg != "success":
        problems.append("an admitted request did not report success: %r" % msg)
    print("%s %-44s %-9s %s" % ("FAIL" if problems else "ok  ", c["name"], result, ("" if want_msg is None else want_msg)[:110]))
    for q in problems:
        print("   " + q)
    if problems:
        failures.append(c["name"])
print("\n%d cases, %d failed" % (total, len(failures)))
sys.exit(1 if failures else 0)
