#!/usr/bin/env python3
"""Print the newest semver tag whose release was actually published.

A tag is not a release: a tag whose release workflow refused (for example for an unassembled changelog) publishes
nothing, yet stays a tag forever. The newest version counts as published only when BOTH the chart
ghcr.io/krateo-blueprints/charts/selfservice-krateo:<v> and the image ghcr.io/krateo-blueprints/blueprint-sandbox-runner:<v>
have a manifest (anonymous pull). The newest LIMIT versions are tried; none published fails loudly.

Usage: latest-published.py <tags-file>   (one tag per line)      latest-published.py --self-test
"""
import json
import sys
import urllib.error
import urllib.request

LIMIT = 10
REFS = ("krateo-blueprints/charts/selfservice-krateo", "krateo-blueprints/blueprint-sandbox-runner")
ACCEPT = ", ".join((
    "application/vnd.oci.image.manifest.v1+json", "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json", "application/vnd.docker.distribution.manifest.list.v2+json"))


def has_manifest(repo, tag):
    """True when ghcr has the manifest, False when it answers 404; anything else raises (never read as absence)."""
    with urllib.request.urlopen(f"https://ghcr.io/token?scope=repository:{repo}:pull", timeout=30) as r:
        token = json.load(r)["token"]
    req = urllib.request.Request(f"https://ghcr.io/v2/{repo}/manifests/{tag}", method="HEAD",
                                 headers={"Authorization": f"Bearer {token}", "Accept": ACCEPT})
    try:
        with urllib.request.urlopen(req, timeout=30):
            return True
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return False
        raise


def semver(t):
    return tuple(int(x) for x in t.split("."))


def pick(tags, probe, log=lambda m: print(m, file=sys.stderr)):
    vs = sorted({t for t in tags if t.count(".") == 2 and all(p.isdigit() for p in t.split("."))}, key=semver, reverse=True)[:LIMIT]
    for v in vs:
        missing = [r for r in REFS if not probe(r, v)]
        if not missing:
            return v
        log(f"skipped {v}: not published, no manifest for {', '.join(missing)}")
    raise SystemExit(f"::error::none of the newest {LIMIT} tags ({', '.join(vs) or 'no tags'}) has both its chart and its sandbox runner image published")


def self_test():
    logs = []
    published = {("krateo-blueprints/charts/selfservice-krateo", "1.0.8"), ("krateo-blueprints/blueprint-sandbox-runner", "1.0.8"),
                 ("krateo-blueprints/charts/selfservice-krateo", "1.0.9")}  # 1.0.9: chart only
    probe = lambda r, v: (r, v) in published
    tags = ["1.0.10", "1.0.9", "1.0.8", "1.0.7", "latest", "1.0.8-rc1"]
    got = pick(tags, probe, logs.append)
    assert got == "1.0.8", got  # numeric order (1.0.10 > 1.0.9), non-semver ignored, half-published skipped
    assert len(logs) == 2 and "1.0.10" in logs[0] and "1.0.9" in logs[1], logs
    try:
        pick(tags, lambda r, v: False, lambda m: None)
        raise AssertionError("expected failure when nothing is published")
    except SystemExit as e:
        assert "none of the newest" in str(e)
    print("latest-published self-test ok")


if __name__ == "__main__":
    if "--self-test" in sys.argv:
        self_test()
    else:
        print(pick(open(sys.argv[1]).read().split(), has_manifest))
