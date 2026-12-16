#!/usr/bin/env python3
"""Fail if a job starts a kind cluster without the docker-mirror composite action.

A job starts a kind cluster when it uses helm/kind-action, or when a script it runs (followed through the
scripts that script calls) runs `kind create cluster`. Such a job must use ./.github/actions/docker-mirror,
so the kindest/node pull goes through mirror.gcr.io and not through Docker Hub's anonymous rate limit (429).
Run from the repository root; a planted control: `check-docker-mirror.py --self-test`.
"""
import pathlib, re, sys

import yaml

ROOT = pathlib.Path(".")
ACTION = "./.github/actions/docker-mirror"
SCRIPT = re.compile(r"[A-Za-z0-9_./-]+\.(?:sh|py)\b")
KIND_CREATE = re.compile(r"^[^#\n]*\bkind\s+create\s+cluster\b", re.M)


def starts_kind(text, seen, depth=0):
    if KIND_CREATE.search(text):
        return True
    if depth > 4:
        return False
    for ref in SCRIPT.findall(text):
        p = (ROOT / ref)
        if p.is_file() and p not in seen:
            seen.add(p)
            if starts_kind(p.read_text(errors="replace"), seen, depth + 1):
                return True
    return False


def job_starts_kind(job):
    steps = job.get("steps") or []
    for st in steps:
        if str(st.get("uses", "")).startswith("helm/kind-action@"):
            return True
    return starts_kind("\n".join(str(st.get("run", "")) for st in steps), set())


def job_uses_mirror(job):
    return any(st.get("uses") == ACTION for st in job.get("steps") or [])


def main():
    bad = 0
    for wf in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
        for name, job in (yaml.safe_load(wf.read_text()).get("jobs") or {}).items():
            if job_starts_kind(job) and not job_uses_mirror(job):
                bad += 1
                print(f"::error file={wf}::job {name} starts a kind cluster without `uses: {ACTION}` (Docker Hub anonymous pulls hit 429)")
    return 1 if bad else 0


def self_test():
    kind = {"steps": [{"uses": "helm/kind-action@abc"}]}
    assert job_starts_kind(kind) and not job_uses_mirror(kind)
    assert job_starts_kind({"steps": [{"run": "kind create cluster --name x"}]})
    assert not job_starts_kind({"steps": [{"run": "# kind create cluster\necho hi"}]})
    ok = {"steps": [{"uses": ACTION}, {"uses": "helm/kind-action@abc"}]}
    assert job_starts_kind(ok) and job_uses_mirror(ok)
    print("check-docker-mirror self-test ok")
    return 0


if __name__ == "__main__":
    sys.exit(self_test() if "--self-test" in sys.argv else main())
