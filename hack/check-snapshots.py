#!/usr/bin/env python3
"""Snapshots are the committed answer of a matchSnapshot assertion. helm-unittest 1.2.1 has no option that refuses a missing one:
an empty file, `{}`, or a deleted entry is quietly WRITTEN again by the next run, and the test passes against itself. So this
checks, around the run (hack/unittest-chart.sh):

  pre  <tests-dir>                      before the run, against the repository: no snapshot file is empty or `{}`, and every
                                        matchSnapshot assertion has its stored entry (file <suite>.snap, key = the test's `it`,
                                        entries 1..N for its N assertions);
  post <run-tests-dir> <tests-dir>      after the run: the run changed no file in __snapshot__ (nothing written, nothing rewritten).

The vcluster_config_determinism_* suites are exempt: they snapshot at run time on purpose and hack/vcluster-config-determinism.sh
compares the sides itself; their snapshots are never committed.
Exit 1 naming each file. Needs PyYAML."""
import glob, os, sys, yaml

EXEMPT = "vcluster_config_determinism_"


def snap_dir(tests):
    return os.path.join(tests, "__snapshot__")


def suites(tests):
    for f in sorted(glob.glob(os.path.join(tests, "*_test.yaml"))):
        if os.path.basename(f).startswith(EXEMPT):
            continue
        for doc in yaml.safe_load_all(open(f)):
            if isinstance(doc, dict):
                yield f, doc


def count(asserts):
    return sum(1 for a in (asserts or []) if isinstance(a, dict) and "matchSnapshot" in a)


def pre(tests):
    bad = []
    d = snap_dir(tests)
    for f in sorted(glob.glob(os.path.join(d, "*.snap"))):
        if os.path.basename(f).startswith(EXEMPT):
            continue
        text = open(f).read().strip()
        if text in ("", "{}"):
            bad.append(f"{f}: the snapshot file is empty")
    needed = 0
    for f, doc in suites(tests):
        for t in doc.get("tests") or []:
            n = count(t.get("asserts"))
            if not n:
                continue
            needed += n
            snap = os.path.join(d, os.path.basename(f) + ".snap")
            if not os.path.isfile(snap):
                bad.append(f"{snap}: missing, but {f} test {t.get('it')!r} asserts matchSnapshot")
                continue
            stored = yaml.safe_load(open(snap)) or {}
            entries = stored.get(t.get("it")) or {}
            for i in range(1, n + 1):
                if i not in entries and str(i) not in entries:
                    bad.append(f"{snap}: no stored entry {i} for test {t.get('it')!r}")
    if needed == 0:
        bad.append(f"VOID: no matchSnapshot assertion found under {tests}; is the directory right?")
    return bad


def post(run_tests, tests):
    bad = []
    a, b = snap_dir(run_tests), snap_dir(tests)
    names = lambda d: {n for n in os.listdir(d) if not n.startswith(EXEMPT)} if os.path.isdir(d) else set()
    for n in sorted(names(a) | names(b)):
        fa, fb = os.path.join(a, n), os.path.join(b, n)
        if not os.path.exists(fb):
            bad.append(f"{fb}: the run wrote a snapshot that is not committed")
        elif not os.path.exists(fa):
            bad.append(f"{fb}: the run removed this committed snapshot")
        elif open(fa, "rb").read() != open(fb, "rb").read():
            bad.append(f"{fb}: the run changed this snapshot; review it and commit it (run hack/unittest-chart.sh -u)")
    return bad


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode == "pre" and len(sys.argv) == 3:
        bad = pre(sys.argv[2])
    elif mode == "post" and len(sys.argv) == 4:
        bad = post(sys.argv[2], sys.argv[3])
    else:
        sys.exit("usage: check-snapshots.py pre <tests-dir> | post <run-tests-dir> <tests-dir>")
    for line in bad:
        print(f"::error::{line}")
    if bad:
        sys.exit(1)
    print(f"snapshots {mode}: ok")
