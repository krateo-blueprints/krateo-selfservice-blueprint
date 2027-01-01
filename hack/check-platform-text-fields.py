#!/usr/bin/env python3
"""Every text field of the listed platform charts holds one line, and stays one text where the chart writes it.

For each string of a chart's values.schema.json (its enum fields aside):
  schema    its pattern refuses a line break, a control character and the unusual line breaks (no helm needed);
  refused   helm refuses a value with a line break, by the schema;
  written   with the schema taken away, a value that looks like more YAML adds no key and no object: the template quotes the field.
            Left out for a field whose pattern admits no character with a meaning in YAML (names): the pattern alone is enough.
The render of the defaults is not judged here: the unit tests do that.

Usage: check-platform-text-fields.py [--self-test] [CHART...]    (repository root; needs helm and PyYAML, CHART_VERSION stamped or not)
--self-test: each of the three checks finds its own planted fault.
"""
import copy, json, pathlib, re, shutil, subprocess, sys, tempfile
import yaml

CHARTS = ["child-platform-status", "tenant-access", "tenant-onboarding", "tenant-admission", "clean-up-check", "contract-fixture-metered",
          "tenant-placement", "user-layouts", "trial-reaper"]
# switches that make a chart write every field, and objects a field needs around it
VALUES = {
    "tenant-onboarding": {"acceptedRequest": {"enabled": True}, "tenantMark": {"guard": {"enabled": True}}, "tenantNetworkIsolation": {"enabled": True}},
    "tenant-admission": {"gitConnections": {"enabled": True}, "reservedHostNames": {"enabled": True}},
    "clean-up-check": {"enabled": True, "alerts": {"enabled": True}, "networkPolicy": {"enabled": True, "apiServerCidrs": ["10.0.0.1/32"]}},
}
VALUE_FILES = {"trial-reaper": "ci/render-values.yaml", "clean-up-check": "ci/render-values.yaml"}
BREAKS = ["a\nb", "a\n", "a\rb", "a\x00b", "a\x1fb", "a\x7fb", "a\x85b", "a\x9fb", "a\u2028b", "a\u2029b", "a\ufeffb"]
MEANING = "\"'\\ \t#:{}[],&*!|>%@`?=/~"
PLANT = 'x: y"\n      planted: "yes\n    planted: yes\n  planted: yes\nplanted: yes\n---\nplanted: yes\n#'


def strings(node, path=()):
    """(path, schema) of every string; [] is an item, {} a value of a map with free keys."""
    if node.get("type") == "string" and "enum" not in node:
        yield path, node
    for k, v in node.get("properties", {}).items():
        yield from strings(v, path + (k,))
    if isinstance(node.get("items"), dict):
        yield from strings(node["items"], path + ("[]",))
    if isinstance(node.get("additionalProperties"), dict):
        yield from strings(node["additionalProperties"], path + ("{}",))


def matches(pattern, text):
    return re.search(re.sub(r"\$(?=\)|$)", r"\\Z", pattern), text) is not None


def only_names(pattern):
    return pattern is not None and not any(matches(pattern, t) for c in MEANING + "\n" for t in (c, "a" + c, "a" + c + "a", "a: a", "system:a" + c + "a", "https://a" + c + "a"))


def merge(a, b):
    for k, v in b.items():
        a[k] = merge(a[k], v) if isinstance(v, dict) and isinstance(a.get(k), dict) else copy.deepcopy(v)
    return a


def put(values, path, text, node):
    """The values with the text at the path; a list or map of the default keeps its shape and its first element is replaced."""
    if not path:
        return text
    head, rest = path[0], path[1:]
    if head == "[]":
        old = values if isinstance(values, list) and values else [None]
        return [put(old[0], rest, text, node["items"])] + old[1:]
    if head == "{}":
        old = dict(values) if isinstance(values, dict) else {}
        key = next(iter(old), "cpu")
        old[key] = put(old.get(key), rest, text, node["additionalProperties"])
        return old
    old = dict(values) if isinstance(values, dict) else {}
    old[head] = put(old.get(head), rest, text, node["properties"][head])
    if rest and node.get("properties"):
        for req in node["properties"][head].get("items", {}).get("required", []) if isinstance(old[head], list) else []:
            old[head][0].setdefault(req, ["get"])
    return old


def helm(chart, values):
    with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
        json.dump(values, f); f.flush()
        return subprocess.run(["helm", "template", "ci", str(chart), "-n", "krateo-system", "--kube-version", "1.36.0", "-f", f.name], capture_output=True, text=True)


def shape(text):
    """The kinds and every key path of the rendered objects, without their values."""
    out = []
    def walk(n, p):
        if isinstance(n, dict):
            for k, v in n.items():
                out.append(p + "." + str(k)); walk(v, p + "." + str(k))
        elif isinstance(n, list):
            for i, v in enumerate(n):
                walk(v, "%s[%d]" % (p, i))
    for i, d in enumerate(x for x in yaml.safe_load_all(text) if x):
        walk(d, str(d.get("kind")) if isinstance(d, dict) else "?"); out.append("object %d" % i)
    return out


def check(chart, edit=None, only=None):
    """[(check, field, text)] of the faults of one chart. edit changes the copy first (self-test)."""
    bad, seen = [], 0
    with tempfile.TemporaryDirectory() as d:
        c = pathlib.Path(d) / "chart"; shutil.copytree(chart, c)
        f = c / "Chart.yaml"; f.write_text(f.read_text().replace("CHART_VERSION", "0.0.0-ci"))
        if edit:
            edit(c)
        schema = json.loads((c / "values.schema.json").read_text())
        values = yaml.safe_load((c / "values.yaml").read_text()) or {}
        if chart in VALUE_FILES:
            merge(values, yaml.safe_load((c / VALUE_FILES[chart]).read_text()) or {})
        merge(values, VALUES.get(chart, {}))
        r = helm(c, values)
        if r.returncode:
            return [("render", chart, "the values of this check do not render: " + r.stderr[-300:])], 0
        open_ = pathlib.Path(d) / "open"; shutil.copytree(c, open_); (open_ / "values.schema.json").unlink()
        for path, node in strings(schema):
            name = ".".join(path)
            if only and name != only:
                continue
            seen += 1
            pattern = node.get("pattern")
            passed = [t for t in BREAKS if pattern is None or matches(pattern, t) or matches(pattern, "system:" + t) or matches(pattern, "https://" + t) or matches(pattern, t + "=b") or matches(pattern, t + ":1")]
            if passed:
                bad.append(("schema", name, "the pattern accepts %r" % passed[0]))
            r = helm(c, put(values, path, "a\nb", schema))
            if r.returncode == 0 or "values don't meet the specifications" not in r.stderr or not re.search(r"does not match pattern|pattern", r.stderr):
                bad.append(("refused", name, "a line break is not refused by the schema"))
            if only_names(pattern):
                continue
            plain, planted = (helm(open_, put(values, path, t, schema)) for t in ("system:x=y", "system:x=" + PLANT))
            if planted.returncode:
                if "YAML parse error" in planted.stderr or "error converting YAML" in planted.stderr:
                    bad.append(("written", name, "a text of several lines breaks the rendered YAML: the template does not quote it"))
                continue    # the chart refuses it with a text of its own
            try:
                before, after = shape(plain.stdout), shape(planted.stdout)
            except yaml.YAMLError:
                bad.append(("written", name, "the rendered text is no YAML any more: the template does not quote it")); continue
            if plain.returncode or len(before) != len(after) or any(k.split(".")[-1] == "planted" for k in after):
                bad.append(("written", name, "a text of several lines adds keys or objects: the template does not quote it"))
    if not seen:
        bad.append(("schema", only or chart, "no text field found"))
    return bad, seen


def self_test():
    ok = True
    def schema(c):
        p = c / "values.schema.json"; s = json.loads(p.read_text()); del s["properties"]["readerGroups"]["items"]["pattern"]; p.write_text(json.dumps(s))
    def quote(c):
        p = c / "templates/rbac.page-readers.yaml"; t = p.read_text(); n = t.replace("name: {{ $g | quote }}", "name: {{ $g }}"); assert n != t; p.write_text(n)
    for label, edit, want in (("a field without its pattern", schema, {"schema", "refused"}), ("a field written without quotes", quote, {"written"}), ("the chart as it is", None, set())):
        found, _ = check("child-platform-status", edit, "readerGroups.[]")
        kinds = {k for k, _, _ in found}
        good = kinds == want; ok &= good
        print("%s  self-test: %s: %s" % ("PASS" if good else "FAIL", label, ", ".join(sorted(kinds)) or "nothing found"))
    return 0 if ok else 1


if __name__ == "__main__":
    args = sys.argv[1:]
    if "--self-test" in args:
        sys.exit(self_test())
    red = 0
    for chart in args or CHARTS:
        bad, seen = check(chart)
        for kind, name, text in bad:
            print("FAIL  %s: %s [%s]: %s" % (chart, name, kind, text))
        red += len(bad)
        if not bad:
            print("PASS  %s: %d text fields" % (chart, seen))
    sys.exit(1 if red else 0)
