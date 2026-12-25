#!/usr/bin/env python3
"""The ConfigMap cmp-tag-properties of this chart: what it holds, what it refuses, and that it works without GitHub.

Everybody signed in may be given read access to this ONE object because it holds tag names and nothing else, so the test fails when any
template writes an entry other than `keys` and `names` into it (a planted third entry proves the check can fail).
Checked here (helm template on throwaway copies of the chart with their own files/tag-properties.yaml; invented keys and names only):
  - with GitHub definitions off, no org and no configurationName: only the ConfigMap is rendered (and nothing else);
  - the ConfigMap holds exactly keys and, when the file has names, names (JSON, key -> {en, it}); no names in the file: no names entry;
  - refusals, each with a control that renders: a key with a character outside letters, digits, - and _ ; a key over 63 characters; a
    duplicate key; a name without a key; a name without en; a text over 40 characters; a text with a control character, < or >;
    a language other than en and it; a name that is not a map; a refusal never prints a key or a name;
  - nothing else in the chart writes cmp-tag-properties (every template that mentions it is the one template that is checked);
  - the check itself fails on a planted third entry.
Usage: python3 -I tests/test_tag_list.py   (helm and PyYAML on PATH; run from anywhere)"""
import json, os, re, shutil, subprocess, sys, tempfile
import yaml

CHART = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
fails = []


def check(c, m):
    print(("PASS  " if c else "FAIL  ") + m)
    if not c: fails.append(m)


def copy():
    d = tempfile.mkdtemp()
    t = os.path.join(d, "c")
    shutil.copytree(CHART, t)
    p = os.path.join(t, "Chart.yaml")
    txt = open(p).read()
    open(p, "w").write(re.sub(r"(?m)^version: .*$", "version: 0.0.1", txt))
    return t


def render(t, src=None, *sets):
    if src is not None:
        open(os.path.join(t, "files", "tag-properties.yaml"), "w").write(yaml.safe_dump(src, sort_keys=False, allow_unicode=True))
    a = ["helm", "template", "gpd", t] + [x for s in sets for x in ("--set", s)]
    return subprocess.run(a, capture_output=True, text=True)


def docs(r): return [d for d in yaml.safe_load_all(r.stdout) if d]


def only_keys_and_names(r):
    cm = [d for d in docs(r) if d.get("kind") == "ConfigMap" and d["metadata"]["name"] == "cmp-tag-properties"]
    return len(cm) == 1 and set(cm[0]["data"]) <= {"keys", "names"} and "keys" in cm[0]["data"]


GOOD = {"keys": ["billing", "owner"], "properties": [{"name": "billing", "valueType": "string"}, {"name": "owner", "valueType": "string"}],
        "names": {"billing": {"en": "Billing", "it": "Fatturazione"}, "owner": {"en": "Owner"}}}
OFF = ["githubDefinitions=false", "publishToChildren=true"]
t = copy()

r = render(t, GOOD, *OFF)
check(r.returncode == 0, "GitHub definitions off, no org, no configurationName: renders")
d = docs(r)
check([x["kind"] for x in d] == ["ConfigMap"], "...and renders the ConfigMap only")
data = d[0]["data"] if d else {}
check(data.get("keys") == "billing,owner", "keys: comma separated, in the order of the file")
check(json.loads(data.get("names", "null")) == GOOD["names"], "names: JSON, key -> {en, it}, it optional")
check(set(data) == {"keys", "names"}, "the ConfigMap holds exactly keys and names")
check(only_keys_and_names(r), "checker: only keys and names")

noname = {k: v for k, v in GOOD.items() if k != "names"}
r = render(t, noname, *OFF)
check(r.returncode == 0 and set(docs(r)[0]["data"]) == {"keys"}, "a file without names: no names entry")

r = render(t, GOOD, "githubDefinitions=false")
check(r.returncode == 0 and docs(r) == [], "definitions off and publishToChildren off: nothing at all")
r = render(t, GOOD, "publishToChildren=true")
check(r.returncode != 0 and "org is required" in r.stderr, "definitions ON keeps requiring org (as before)")
r = render(t, GOOD, "publishToChildren=true", "org=example-org")
check(r.returncode != 0 and "configurationName is required" in r.stderr, "definitions ON keeps requiring configurationName (as before)")


def bad(label, mut, needle):
    import copy as c
    s = c.deepcopy(GOOD); mut(s)
    r = render(t, s, *OFF)
    ok = r.returncode != 0 and needle in r.stderr
    secret = ("PLANTED-SECRET" in r.stderr) or ("billing" in r.stderr.replace("tag-properties", "")) or ("Fatturazione" in r.stderr)
    check(ok and not secret, f"refused: {label}" + ("" if ok else f" :: {r.stderr[:200]}") + (" (the message printed a key or a name)" if secret else ""))


def setkeys(s, k): s["keys"] = k; s["names"] = {}


bad("a key with a space", lambda s: setkeys(s, ["bill ing"]), "key number 1")
bad("a key with a dot", lambda s: setkeys(s, ["owner", "team.name"]), "no dot, no slash")
bad("a key with a slash", lambda s: setkeys(s, ["a/b"]), "key number 1")
bad("a key starting with a dash", lambda s: setkeys(s, ["owner", "-x"]), "key number 2")
bad("a key over 63 characters", lambda s: setkeys(s, ["a" * 64]), "key number 1")
bad("a duplicate key", lambda s: setkeys(s, ["owner", "owner"]), "listed twice")
bad("a name without a key", lambda s: s["names"].update({"zzz": {"en": "Zed"}}), "not in keys")
bad("a name without en", lambda s: s["names"].update({"billing": {"it": "Fatturazione"}}), "no en text")
bad("a text over 40 characters", lambda s: s["names"].update({"billing": {"en": "x" * 41}}), "1 to 40 characters")
bad("an empty text", lambda s: s["names"].update({"billing": {"en": ""}}), "1 to 40 characters")
bad("a control character", lambda s: s["names"].update({"billing": {"en": "a\nb PLANTED-SECRET"}}), "plain text")
bad("a < in a text", lambda s: s["names"].update({"billing": {"en": "<b>x"}}), "plain text")
bad("a language other than en and it", lambda s: s["names"].update({"billing": {"en": "Billing", "de": "Abrechnung"}}), "language other than")
bad("a name that is not a map", lambda s: s["names"].update({"billing": "Billing"}), "must be a map")
r = render(t, dict(GOOD, names={"billing": {"en": "x" * 40, "it": "è" * 40}}), *OFF)
check(r.returncode == 0, "CONTROL: texts of exactly 40 characters (accents counted as one) render")
r = render(t, dict(GOOD, keys=["a" * 63, "A1_b-c_d"], names={}), *OFF)
check(r.returncode == 0, "CONTROL: a key of 63 characters and one with _ and - render")

# read access: off by default, exactly one get on exactly one name when on
r = render(t, GOOD, *OFF)
check(all(d["kind"] not in ("Role", "RoleBinding") for d in docs(r)), "read access is off by default: no Role, no RoleBinding")
r = render(t, GOOD, *OFF, "readForSignedIn=true")
ro = [d for d in docs(r) if d["kind"] == "Role"]
rb = [d for d in docs(r) if d["kind"] == "RoleBinding"]
check(len(ro) == 1 and ro[0]["rules"] == [{"apiGroups": [""], "resources": ["configmaps"], "resourceNames": ["cmp-tag-properties"], "verbs": ["get"]}],
      "read access on: one Role, one rule, get on configmaps named cmp-tag-properties, nothing else")
check(len(rb) == 1 and rb[0]["subjects"] == [{"apiGroup": "rbac.authorization.k8s.io", "kind": "Group", "name": "system:authenticated"}] and rb[0]["metadata"]["namespace"] == ro[0]["metadata"]["namespace"],
      "...bound to system:authenticated in the same namespace; no ClusterRole, no ClusterRoleBinding")
check(all(d["kind"] not in ("ClusterRole", "ClusterRoleBinding") for d in docs(r)), "no cluster-scoped role is rendered")
r = render(t, GOOD, "githubDefinitions=false", "readForSignedIn=true")
check(all(d["kind"] not in ("Role", "RoleBinding") for d in docs(r)), "CONTROL: read access without publishToChildren renders no grant (nothing to read)")

# nothing else writes the object
users = [f for f in os.listdir(os.path.join(CHART, "templates")) if "cmp-tag-properties" in (t_ := open(os.path.join(CHART, "templates", f)).read()) and "kind: ConfigMap" in t_]
check(users == ["definitions.yaml"], f"only templates/definitions.yaml writes cmp-tag-properties: {users}")

# the check can fail: a third entry planted in the template
t2 = copy()
p = os.path.join(t2, "templates", "definitions.yaml")
s = open(p).read()
assert s.count("  keys: {{ join") == 1
open(p, "w").write(s.replace("  keys: {{ join", "  planted: \"x\"\n  keys: {{ join"))
r = render(t2, GOOD, *OFF)
check(r.returncode == 0 and not only_keys_and_names(r), "CONTROL: a planted third entry makes the checker fail")

print(f"\n{'FAILED' if fails else 'ok'}: {len(fails)} failure(s)")
sys.exit(1 if fails else 0)
