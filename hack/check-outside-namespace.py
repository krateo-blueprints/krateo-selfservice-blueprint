#!/usr/bin/env python3
"""Every object the chart writes OUTSIDE the customer's namespace names that namespace as its owner, or is on the list below with a reason.

The cluster's garbage collector then removes the object together with the namespace. For that the template must include
selfservice-krateo.ownedByNamespace. Read from the text of chart/templates/*.yaml: a manifest starts at a `kind:` line in column 0, and
its namespace is the `  namespace:` line of its metadata. Manifests built by the _*.tpl helpers are not read: those are objects of the
child cluster, which go with the child. No helm and no cluster.

  check-outside-namespace.py [--self-test] [TEMPLATES_DIR]
"""
import os
import re
import sys

INCLUDE = 'include "selfservice-krateo.ownedByNamespace"'
# (file, kind, the namespace expression as written, or None for a manifest without one): why it carries no owner.
EXCEPT = {
    ("log-shipper.yaml", "ServiceAccount", "{{ $s.shipperNamespace }}"): "removed by their controller",
    ("log-shipper.yaml", "SecretStore", "{{ $s.shipperNamespace }}"): "removed by their controller",
    ("log-shipper.yaml", "ExternalSecret", "{{ $s.shipperNamespace }}"): "removed by their controller",
    ("log-shipper.yaml", "Role", "{{ $s.shipperNamespace }}"): "removed by their controller",
    ("log-shipper.yaml", "RoleBinding", "{{ $s.shipperNamespace }}"): "removed by their controller",
    ("log-shipper.yaml", "OtelCollectorDaemonset", "{{ $s.shipperNamespace }}"): "removed by their controller",
    ("vcluster.yaml", "ConfigMap", "%s"): "text of a manifest applied in the child cluster",
    ("vcluster.yaml", "Namespace", None): "text of a manifest applied in the child cluster",
}


def inside(expr, text):
    """True when the expression names the release's own namespace."""
    if expr in ("{{ .Release.Namespace }}", "{{ $.Release.Namespace }}"):
        return True
    if expr == "{{ $ns }}":
        return bool(re.search(r"\$ns\s*:=\s*\$?\.Release\.Namespace\s*-?\}\}", text))
    # log-shipper's tenantNamespace is the release namespace (_log-shipper.tpl)
    return expr == "{{ $s.tenantNamespace }}"


def read(name, text):
    """(problems, exceptions used) of one template."""
    lines, problems, used = text.split("\n"), [], set()
    starts = [i for i, line in enumerate(lines) if line.startswith("kind:")]
    for n, i in enumerate(starts):
        end = starts[n + 1] if n + 1 < len(starts) else len(lines)
        for j in range(i + 1, end):
            if lines[j].startswith("---"):
                end = j
                break
        kind, namespace = lines[i].split(":", 1)[1].strip(), None
        for line in lines[i + 1:end]:
            if re.match(r"(spec|data|stringData|rules|roleRef|subjects):", line):
                break
            found = re.match(r"  namespace:\s*(.*?)\s*$", line)
            if found:
                namespace = found.group(1)
                break
        if namespace is not None and inside(namespace, text):
            continue
        if any(INCLUDE in line for line in lines[i:end]):
            continue
        if (name, kind, namespace) in EXCEPT:
            used.add((name, kind, namespace))
            continue
        problems.append("%s:%d: %s in namespace %s is outside the customer's namespace and has no owner: include selfservice-krateo.ownedByNamespace, or add it to EXCEPT with a reason" % (name, i + 1, kind, namespace))
    return problems, used


def self_test():
    outside = "kind: Secret\nmetadata:\n  name: a\n  namespace: {{ $brokerNs }}\n"
    cases = [
        ("an outside object without the owner is refused", outside, 1),
        ("with the owner it passes", outside + '  {{- ' + INCLUDE + ' (list) }}\n', 0),
        ("the owner of the next manifest does not count", outside + "---\nkind: Secret\nmetadata:\n  namespace: {{ .Release.Namespace }}\n  {{- " + INCLUDE + " }}\n", 1),
        ("inside the release namespace it passes", "kind: Secret\nmetadata:\n  namespace: {{ .Release.Namespace }}\n", 0),
        ("$ns passes only when it is the release namespace", "{{- $ns := .Values.other }}\nkind: Secret\nmetadata:\n  namespace: {{ $ns }}\n", 1),
        ("a manifest without a namespace is refused", "kind: ClusterRole\nmetadata:\n  name: a\n", 1),
    ]
    bad = [title for title, text, want in cases if len(read("planted.yaml", text)[0]) != want]
    for title in bad:
        print("FAIL self-test: " + title)
    if not bad:
        print("ok   self-test: %d planted cases" % len(cases))
    return 1 if bad else 0


def main(argv):
    if argv[:1] == ["--self-test"]:
        return self_test()
    root = argv[0] if argv else os.path.join("chart", "templates")
    problems, used = [], set()
    for name in sorted(os.listdir(root)):
        if not name.endswith(".yaml"):
            continue
        with open(os.path.join(root, name), encoding="utf-8") as handle:
            found, taken = read(name, handle.read())
        problems += found
        used |= taken
    problems += ["EXCEPT names %s, which no template holds: remove the line" % (key,) for key in EXCEPT if key not in used]
    for problem in problems:
        print("FAIL " + problem)
    if not problems:
        print("ok   every object outside the customer's namespace has its owner or a reason (%d exceptions)" % len(EXCEPT))
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
