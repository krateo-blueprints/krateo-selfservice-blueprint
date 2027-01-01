#!/usr/bin/env python3
"""Compares the platforms' own inner installers (childKrateo.installer.platforms) with the platforms that exist and the installers' own pins.

Run it before and after every change of the profile. The chart refuses what one platform's render can see; this sees the rest: an entry
that belongs to no platform, a part name the installer does not know, a part held below what the installer pins, and a part that goes back
because its hold was taken out.

  check-own-installers.py --profile PROFILE.json --platforms VCLUSTERS.json --pins DIR [--fetch]
      PROFILE.json    kubectl get childplatformprofile default -o json (before a change: the same object with the change made)
      VCLUSTERS.json  kubectl get vclusters.composition.krateo.io -A -o json; read for names, versions and holds only
      DIR             <version>.yaml per installer version: that chart's files/component-pins.min.yaml. --fetch gets a missing one
                      anonymously from the chart's own registry (ghcr.io) and keeps it in DIR
  check-own-installers.py --self-test

Exit 1 on any RED line, 2 when something could not be read. NOTE lines are for reading and never red.
"""
import argparse, copy, io, json, pathlib, re, sys, tarfile, tempfile, urllib.request
import yaml

EXACT = re.compile(r"(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?")
DAEMONSET = "otel-collector-daemonset"
DAEMONSET_MIN = [("0.0.0", "0.1.40"), ("0.3.990", "0.1.59")]    # (inner installer from, collector at least); as chart/templates/vcluster.yaml
# An installer writes the settings of the version it pins. A part held BELOW that pin gets settings meant for a newer one, so such a hold is
# red unless exactly this combination was run on a test platform: {part: {held version: installer versions}}
PROVEN = {DAEMONSET: {"0.1.60": ["0.3.1095", "0.3.1096"]}}
CHART = "krateo-platformops/charts/installer"


class Unreadable(Exception):
    pass


def order(v):
    """Sort key of a semantic version: build data does not count, a pre-release is older than its release."""
    core, _, pre = v.split("+")[0].partition("-")
    parts = [(0, int(p), "") if p.isdigit() else (1, 0, p) for p in pre.split(".")] if pre else []
    return [int(x) for x in core.split(".")], not pre, parts


def exact(v):
    return isinstance(v, str) and EXACT.fullmatch(v) is not None


def older(a, b):
    return exact(a) and exact(b) and order(a) < order(b)


def fetch(version):
    def get(url, headers=None):
        with urllib.request.urlopen(urllib.request.Request(url, headers=headers or {}), timeout=60) as r:
            return r.read()
    token = json.loads(get("https://ghcr.io/token?scope=repository:%s:pull" % CHART))["token"]
    auth = {"Authorization": "Bearer " + token}
    manifest = json.loads(get("https://ghcr.io/v2/%s/manifests/%s" % (CHART, version), {**auth, "Accept": "application/vnd.oci.image.manifest.v1+json"}))
    blob = get("https://ghcr.io/v2/%s/blobs/%s" % (CHART, manifest["layers"][0]["digest"]), auth)
    with tarfile.open(fileobj=io.BytesIO(blob)) as t:
        return t.extractfile("installer/files/component-pins.min.yaml").read().decode()


def pins(folder, version, may_fetch):
    f = pathlib.Path(folder) / (version + ".yaml")
    if not f.is_file():
        if not may_fetch:
            raise Unreadable("no pins of installer %s: %s is missing" % (version, f.name))
        try:
            f.write_text(fetch(version))
        except Exception as e:
            raise Unreadable("the pins of installer %s cannot be fetched: %s" % (version, e))
    found = {c["name"]: str(c["version"]) for c in (yaml.safe_load(f.read_text()) or {}).get("components") or [] if "version" in c}
    if not found:
        raise Unreadable("%s names no part" % f.name)
    return found


def live(vcluster, release):
    """(installer version, {part: held version}) that this platform's object carries, or (None, {})."""
    for h in vcluster["spec"]["experimental"]["deploy"]["vcluster"]["helm"]:
        if h["release"]["name"] == release:
            values = yaml.safe_load(h.get("values") or "") or {}
            return str(h["chart"]["version"]), {c["name"]: str(c["version"]) for c in values.get("components") or [] if "version" in c}
    return None, {}


def judge(profile, platforms, pins_of):
    """[(RED or NOTE, text)]. pins_of(version) gives {part: version}."""
    out = []
    red, note = (lambda t: out.append(("RED", t))), (lambda t: out.append(("NOTE", t)))
    kr = profile["spec"]["childKrateo"]; default = kr["installer"]; entries = default.get("platforms") or []
    there = {(p["metadata"]["namespace"], p["metadata"]["name"]): p for p in platforms}
    own = {}
    for e in entries:
        key = (e.get("namespace"), e.get("name")); label = "%s/%s" % key
        if key in own:
            red("%s has more than one entry" % label); continue
        own[key] = e
        if key not in there:
            red("%s: the entry is for no platform that exists; the platform it was meant for has the default" % label)
        for part in sorted(set(default.get("componentVersions") or {}) - set(e.get("componentVersions") or {})):
            note("%s: the default holds %s, this entry does not" % (label, part))
    for key, p in sorted([(k, there.get(k)) for k in set(there) | set(own)], key=lambda x: str(x[0])):
        label = "%s/%s" % key; e = own.get(key); cfg = e or default
        version, holds = cfg.get("version"), cfg.get("componentVersions") or {}
        if not exact(version):
            red("%s: the installer version is not an exact version" % label); continue
        known = pins_of(version)
        for part, v in sorted(holds.items()):
            if part not in known:
                red("%s: %s is no part of installer %s" % (label, part, version))
            if not exact(v):
                red("%s: %s is not held at an exact version" % (label, part))
            elif part == DAEMONSET:
                least = [m for since, m in DAEMONSET_MIN if not older(version, since)][-1]
                if older(v, least):
                    red("%s: %s is held below %s, the lowest that starts with installer %s" % (label, part, least, version))
            if part in known and older(v, known[part]) and version not in PROVEN.get(part, {}).get(v, []):
                red("%s: %s is held at %s, but installer %s writes settings for %s; proven combination needed" % (label, part, v, version, known[part]))
        if p is None:
            continue
        now, held = live(p, kr["releaseName"])
        if now is None:
            note("%s: its object names no installer yet" % label); continue
        print("%s: installer %s -> %s (%s)" % (label, now, version, "own entry" if e else "default"))
        if not e and str(((p.get("metadata") or {}).get("annotations") or {}).get("selfservice.krateo.io/installer-choice") or "").startswith("own/"):
            note("%s: has an entry today and none in this list: it goes to the default, installer %s. A list is replaced as a whole" % (label, version))
        if e and e.get("allowDowngradeFrom") == now:
            note("%s: going back from %s is permitted" % (label, now)); continue
        if older(version, now):
            red("%s: the installer would go back from %s to %s" % (label, now, version))
        before = {**(pins_of(now) if exact(now) else {}), **{k: v for k, v in held.items() if k in known}}
        after = {**known, **holds}
        for part in sorted(set(before) & set(after)):
            if older(after[part], before[part]):
                red("%s: %s would go back from %s to %s" % (label, part, before[part], after[part]))
    return out


def self_test():
    P = {"1.0.0": {"a": "1.0.0", "b": "1.0.0", DAEMONSET: "0.1.60"}, "1.1.0": {"a": "1.1.0", "b": "1.1.0", DAEMONSET: "0.1.70"}, "0.3.989": {"a": "1.0.0", DAEMONSET: "0.1.57"},
         "0.3.1095": {"a": "1.1.0", "b": "1.1.0", DAEMONSET: "0.1.69"}}
    def vc(ns, name, version, held=()):
        values = "components:\n" + "".join("  - name: %s\n    version: %s\n" % h for h in held) if held else ""
        return {"metadata": {"namespace": ns, "name": name}, "spec": {"experimental": {"deploy": {"vcluster": {"helm": [
            {"release": {"name": "installer"}, "chart": {"version": version}, "values": values}]}}}}}
    def entry(**kw):
        return {**{"namespace": "tenant-a", "name": "a", "version": "1.1.0", "componentVersions": {}}, **kw}
    def run(entries, platforms=None, **default):
        prof = {"spec": {"childKrateo": {"releaseName": "installer", "installer": {**{"version": "1.0.0", "componentVersions": {}, "platforms": entries}, **default}}}}
        return [t for k, t in judge(prof, platforms or [vc("tenant-a", "a", "1.0.0"), vc("tenant-b", "b", "1.0.0")], P.__getitem__) if k == "RED"]
    cases = [
        ("no list", run([]), None),
        ("one platform goes up", run([entry()]), None),
        ("a known part is held", run([entry(componentVersions={"a": "1.1.5"})]), None),
        ("a permitted way back", run([entry(version="1.0.0", allowDowngradeFrom="1.1.0")], [vc("tenant-a", "a", "1.1.0")]), None),
        ("no such platform", run([entry(name="typo")]), "for no platform that exists"),
        ("two entries for one platform", run([entry(), entry()]), "more than one entry"),
        ("a version that is not exact", run([entry(version="v1.1.0")]), "not an exact version"),
        ("a part the installer does not know", run([entry(componentVersions={"nope": "1.0.0"})]), "nope is no part of installer 1.1.0"),
        ("the daemonset collector too old", run([entry(version="0.3.989", componentVersions={DAEMONSET: "0.1.39"})]), "is held below 0.1.40"),
        ("the daemonset collector too old for this installer", run([entry(componentVersions={DAEMONSET: "0.1.58"})]), "is held below 0.1.59"),
        ("a part held below the installer's pin", run([entry(componentVersions={"a": "1.0.5"})]), "a is held at 1.0.5, but installer 1.1.0 writes settings for 1.1.0; proven combination needed"),
        ("the same below the default's pin", run([], componentVersions={"a": "0.9.9"}), "a is held at 0.9.9, but installer 1.0.0 writes settings for 1.0.0"),
        ("a proven combination below the pin", run([entry(version="0.3.1095", componentVersions={DAEMONSET: "0.1.60"})], [vc("tenant-a", "a", "0.3.989")]), None),
        ("the proven part version with another installer", run([entry(componentVersions={DAEMONSET: "0.1.60"})]), "is held at 0.1.60, but installer 1.1.0"),
        ("the entry was removed and the default is older", run([], [vc("tenant-a", "a", "1.1.0")]), "the installer would go back from 1.1.0 to 1.0.0"),
        ("a permission for another version", run([entry(version="1.0.0", allowDowngradeFrom="1.0.9")], [vc("tenant-a", "a", "1.1.0")]), "the installer would go back"),
        ("a removed hold was newer than the pin", run([entry()], [vc("tenant-a", "a", "1.1.0", [("b", "1.2.0")])]), "b would go back from 1.2.0 to 1.1.0"),
        ("a hold below what runs", run([entry(componentVersions={"a": "0.9.0"})]), "a would go back from 1.0.0 to 0.9.0"),
    ]
    def left_out(entries):
        b = vc("tenant-b", "b", "1.0.0"); b["metadata"]["annotations"] = {"selfservice.krateo.io/installer-choice": "own/1.0.0"}
        prof = {"spec": {"childKrateo": {"releaseName": "installer", "installer": {"version": "1.1.0", "platforms": entries}}}}
        return [t for k, t in judge(prof, [vc("tenant-a", "a", "1.0.0"), b], P.__getitem__) if k == "NOTE" and "none in this list" in t]
    cases += [("an entry left out of the new list is named", left_out([entry()]), "tenant-b/b: has an entry today and none in this list: it goes to the default, installer 1.1.0"),
              ("every entry is given again", left_out([entry(), entry(namespace="tenant-b", name="b", version="1.0.0")]), None)]
    bad = 0
    for name, reds, want in cases:
        ok = (not reds) if want is None else any(want in r for r in reds)
        bad += not ok; print("%s  self-test: %s: %s" % ("PASS" if ok else "FAIL", name, "; ".join(reds) or "nothing red"))
    return 1 if bad else 0


def main():
    a = argparse.ArgumentParser(); [a.add_argument("--" + n) for n in ("profile", "platforms", "pins")]
    a.add_argument("--fetch", action="store_true"); a.add_argument("--self-test", action="store_true"); a = a.parse_args()
    if a.self_test:
        return self_test()
    try:
        if not (a.profile and a.platforms and a.pins):
            raise Unreadable("--profile, --platforms and --pins are all needed")
        profile, platforms = (json.loads(pathlib.Path(f).read_text()) for f in (a.profile, a.platforms))
        if not platforms.get("items"):
            raise Unreadable("the list of platforms is empty: that is not read as 'no platform'")
        cache = {}
        def pins_of(v):
            return cache.setdefault(v, None) or cache.update({v: pins(a.pins, v, a.fetch)}) or cache[v]
        found = judge(profile, platforms["items"], pins_of)
    except (Unreadable, KeyError, OSError, ValueError, yaml.YAMLError) as e:
        print("NOT READ  %s: %s" % (type(e).__name__, e)); return 2
    for kind, text in found:
        print("%s  %s" % (kind, text))
    reds = sum(k == "RED" for k, _ in found)
    print("%d red" % reds)
    return 1 if reds else 0


if __name__ == "__main__":
    sys.exit(main())
