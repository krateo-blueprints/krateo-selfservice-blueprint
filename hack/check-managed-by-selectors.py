#!/usr/bin/env python3
"""Every selector over host pods that names vcluster.loft.sh/managed-by with a value must also name vcluster.loft.sh/namespace.

The syncer writes both labels on every host pod it creates, after the tenant's own labels, so a tenant cannot override them. The
managed-by label alone only says "a pod of this child": a pod in any namespace of the child that copies an application's labels
would match. The namespace label pins the selector to the namespace the component really runs in.

A mapping that has the key managed-by with a value (a Service selector, a NetworkPolicy matchLabels) must have the namespace key
beside it, at the same indent. The DoesNotExist form (`- key: ...`) selects the platform's own pods and is not a mapping key.
EXCEPTIONS lists justified exceptions as "file:line-text-fragment"; it is empty and should stay so.

usage: check-managed-by-selectors.py [--self-test] [dir ...]   (default: chart/templates)
"""
import os, re, sys

EXCEPTIONS = []
KEY = re.compile(r"^(\s*)vcluster\.loft\.sh/managed-by:\s*\S")
NS = "vcluster.loft.sh/namespace:"


def scan(text, name):
    problems = []
    lines = text.split("\n")
    in_comment = False
    for i, line in enumerate(lines):
        if "{{/*" in line or "{{- /*" in line:
            in_comment = True
        was = in_comment
        if "*/}}" in line or "*/ -}}" in line or "*/ }}" in line:
            in_comment = False
        if was:
            continue
        m = KEY.match(line)
        if not m:
            continue
        indent = len(m.group(1))
        found = False
        for rng in (range(i - 1, -1, -1), range(i + 1, len(lines))):
            for j in rng:
                l = lines[j]
                if not l.strip():
                    break
                ind = len(l) - len(l.lstrip())
                if ind < indent:
                    break
                if ind == indent and l.strip().startswith(NS):
                    found = True
        if not found and not any(e in f"{name}:{line.strip()}" for e in EXCEPTIONS):
            problems.append(f"{name}:{i + 1}: {line.strip()} has no {NS} beside it")
    return problems


def files(dirs):
    for d in dirs:
        for r, _, fs in os.walk(d):
            for f in sorted(fs):
                # "._name" files are macOS metadata (AppleDouble) that a tar made on a Mac carries along: not chart files
                if f.endswith((".yaml", ".tpl")) and not f.startswith("._"):
                    yield os.path.join(r, f)


def main(argv):
    if argv and argv[0] == "--self-test":
        bad = "sel:\n  a: b\n  vcluster.loft.sh/managed-by: x\n"
        good = "sel:\n  vcluster.loft.sh/managed-by: x\n  vcluster.loft.sh/namespace: y\n"
        expr = "e:\n  - key: vcluster.loft.sh/managed-by\n    operator: DoesNotExist\n"
        cmt = "{{/*\n  vcluster.loft.sh/managed-by: a\n*/}}\n"
        assert len(scan(bad, "bad")) == 1, "a selector without the namespace key was not caught"
        assert scan(good, "good") == [] and scan(expr, "expr") == [] and scan(cmt, "cmt") == [], "a clean input was flagged"
        print("self-test ok")
        return 0
    dirs = argv or ["chart/templates"]
    n = 0
    problems = []
    for f in files(dirs):
        try:
            text = open(f, encoding="utf-8").read()
        except UnicodeDecodeError as e:
            problems.append(f"{f}: not UTF-8 text ({e.reason} at byte {e.start}); the check cannot read it")
            continue
        n += len(re.findall(r"^\s*vcluster\.loft\.sh/managed-by:\s*\S", text, re.M))
        problems += scan(text, f)
    for p in problems:
        print("FAIL:", p)
    if not n:
        print("FAIL: no selector on vcluster.loft.sh/managed-by found: the check looks at nothing")
        return 1
    print(f"{n} managed-by selector line(s) checked, {len(problems)} without the namespace label")
    return 1 if problems else 0


sys.exit(main(sys.argv[1:]))
