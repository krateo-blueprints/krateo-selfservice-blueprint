#!/usr/bin/env python3
"""Text that must not stand in a render, looked for in the WHOLE render; and no assertion that can't see it.

helm-unittest's ...Raw assertions read NOTES.txt only. On a YAML template they see nothing, so notMatchRegexRaw always passes. And
notMatchRegex wants a path to one string. So this takes the named test of a suite, drops its assertions, lets helm-unittest write
everything the test renders (matchSnapshot, in a temporary copy) and searches that text. For every pattern a fault is planted in the
copy's templates, and the same search must find it.

Usage: hack/check-forbidden-text.py            from the repository root; needs helm, the unittest plugin, PyYAML
       hack/check-forbidden-text.py --lint     only: no ...Raw assertion on a YAML template (with a planted control)
"""
import base64, glob, os, re, shutil, subprocess, sys, tempfile
import yaml

SECRET = "PLANTED-SECRET-VALUE"
SECRET_RE = SECRET + "|" + re.escape(base64.b64encode(SECRET.encode()).decode().rstrip("=")[:-1])
CONSOLE = ("chart/templates/_console-state.tpl", "{{-       $written = $lv -}}", '{{-       $written = dig "spec" "secret" "" $c -}}')
PAGE = "child-platform-status/templates/rbac.page-readers.yaml"
RIGHTS = "gate-writer/templates/check-rbac.yaml"
ALERTS = "gate-writer/templates/check-alerts.yaml"
WRITING = r"""(?m)^\s*-\s*["']?(create|update|patch|delete|deletecollection|watch|\*)["']?\s*$"""
# chart, suite, test, templates looked at (None: every template of the chart), a line the render must hold, [(forbidden, plant)]
CASES = [
    ("chart", "console_state_planted_secret_test.yaml", "a client that holds a secret in its spec, the value is nowhere in the render",
     None, "kind: Vcluster", [(SECRET_RE, CONSOLE)]),
    ("chart", "console_state_record_secret_test.yaml",
     "a client that holds a secret in its spec, the value is nowhere in the object, which has exactly the four keys",
     None, "krateo.io/purpose: console-state", [(SECRET_RE, CONSOLE)]),
    ("child-platform-status", "page_test.yaml", "grants nothing on Secrets or on the child's compositions",
     ["templates/rbac.page-readers.yaml"], "kind: RoleBinding", [
         ("secrets", (PAGE, "  - restactions\n", "  - restactions\n  - secrets\n")),
         ("ClusterRole", (PAGE, "  kind: Role\n", "  kind: ClusterRole\n")),
         (r"composition\.krateo\.io", (PAGE, "  - templates.krateo.io\n", "  - templates.krateo.io\n  - composition.krateo.io\n"))]),
    ("gate-writer", "check_test.yaml",
     "no right on Secrets, on the Vcluster or SelfserviceKrateo kinds, on any writing verb or on a wildcard, anywhere",
     ["templates/check-rbac.yaml"], "kind: ClusterRole", [
         (WRITING, (RIGHTS, "verbs: [get, list]", "verbs: [get, list, create]")),
         (WRITING, (RIGHTS, "verbs: [get, list]", "verbs: ['*']")),
         ("secrets|vclusters|customresourcedefinitions|selfservicekrateos", (RIGHTS, "resources: [configmaps]", "resources: [configmaps, secrets]"))]),
    ("gate-writer", "check_test.yaml", "no Alert carries a Handlebars bracket",
     ["templates/check-alerts.yaml"], "kind: Alert", [
         (r"\{\{", (ALERTS, 'description: {{ $d.desc | quote }}', 'description: {{ printf "{{%s" $d.desc | quote }}'))]),
]
RAW = re.compile(r"^(not)?(matchRegex|equal|matchSnapshot|MatchRegex|Equal|MatchSnapshot)Raw$")


def as_list(x):
    return x if isinstance(x, list) else [x] if x else []


def blind(suite):
    """The names of the tests with a ...Raw assertion that is not on .txt templates only."""
    found = []
    for test in suite.get("tests") or []:
        for a in test.get("asserts") or []:
            if any(RAW.match(k) for k in a):
                on = as_list(a.get("template")) or as_list(test.get("template")) or as_list(test.get("templates")) or as_list(suite.get("templates"))
                if not on or not all(str(t).endswith(".txt") for t in on):
                    found.append(test.get("it"))
    return found


def lint():
    red, seen = 0, 0
    for f in sorted(glob.glob("**/tests/**/*_test.yaml", recursive=True)):
        for suite in yaml.safe_load_all(open(f)):
            if isinstance(suite, dict):
                seen += 1
                for name in blind(suite):
                    red = 1
                    print(f"FAIL  {f}: \"{name}\" uses a ...Raw assertion on a YAML template: it sees nothing there. Use hack/check-forbidden-text.py")
    bad = {"templates": ["templates/a.yaml"], "tests": [{"it": "x", "asserts": [{"notMatchRegexRaw": {"pattern": "a"}}]}]}
    good = {"templates": ["templates/NOTES.txt"], "tests": bad["tests"]}
    if blind(bad) != ["x"] or blind(good) or not seen:
        print("FAIL  control: the search for ...Raw assertions does not work"); red = 1
    if not red:
        print(f"PASS  no ...Raw assertion on a YAML template in {seen} suites (the planted one is found)")
    return red


def render(chart, suite, test, templates, plant=None):
    """(text of everything the test renders, output of helm-unittest)"""
    tmp = tempfile.mkdtemp()
    try:
        for c in {chart, "child-platform-profile"}:
            shutil.copytree(c, os.path.join(tmp, c))
            p = os.path.join(tmp, c, "Chart.yaml")
            text = open(p).read().replace("CHART_VERSION", "0.0.0-ci")
            open(p, "w").write(text)
        if plant:
            p, old, new = os.path.join(tmp, plant[0]), plant[1], plant[2]
            text = open(p).read()
            if old not in text:
                raise SystemExit(f"FAIL  the place for the planted fault is gone: {plant[0]}: {old!r}")
            open(p, "w").write(text.replace(old, new, 1))
        doc = yaml.safe_load(open(os.path.join(chart, "tests", suite)))
        one = [t for t in doc["tests"] if t["it"] == test]
        if len(one) != 1:
            raise SystemExit(f"FAIL  {chart}/tests/{suite} has no single test \"{test}\"")
        for k in ("template", "templates", "documentSelector", "documentIndex"):
            one[0].pop(k, None)
        doc.pop("templates", None)
        if templates:
            doc["templates"] = templates
        one[0]["asserts"] = [{"matchSnapshot": {}}]
        doc["tests"] = one
        tests = os.path.join(tmp, chart, "tests")
        shutil.rmtree(tests); os.mkdir(tests)
        yaml.safe_dump(doc, open(os.path.join(tests, "whole_test.yaml"), "w"), sort_keys=False, width=100000)
        if chart == "chart":
            cr = subprocess.run(["helm", "template", "child-platform-profile", os.path.join(tmp, "child-platform-profile"), "-s", "templates/profile.yaml"],
                                capture_output=True, text=True, check=True).stdout
            open(os.path.join(tmp, "cr.yaml"), "w").write(cr)
            subprocess.run([sys.executable, "-I", "hack/unittest-chart-profile.py", os.path.join(tmp, "cr.yaml"), tests], check=True, capture_output=True)
        r = subprocess.run(["helm", "unittest", os.path.join(tmp, chart)], capture_output=True, text=True)
        snap = os.path.join(tests, "__snapshot__", "whole_test.yaml.snap")
        if r.returncode or not os.path.exists(snap):
            return "", r.stdout + r.stderr
        return "\n".join(str(v) for t in yaml.safe_load(open(snap)).values() for v in t.values()), r.stdout
    finally:
        shutil.rmtree(tmp)


def main():
    red = lint()
    if "--lint" in sys.argv:
        return red
    for chart, suite, test, templates, holds, forbidden in CASES:
        text, out = render(chart, suite, test, templates)
        if holds not in text:
            print(f"FAIL  {chart}/{suite}: nothing to search, \"{holds}\" is not in the render\n{out[-3000:]}"); red = 1
            continue
        kinds = len(re.findall(r"(?m)^kind: ", text))
        for n, (pattern, plant) in enumerate(forbidden, 1):
            hits = [l for l in text.splitlines() if re.search(pattern, l)]
            # neither the lines nor the pattern are printed, only the pattern's number in CASES: a line could hold what must not be shown
            print(f"{'FAIL' if hits else 'PASS'}  {chart}/{suite}: pattern {n} of {len(forbidden)} is in {len(hits)} lines of {kinds} rendered objects"); red |= bool(hits)
            bad, out = render(chart, suite, test, templates, plant)
            ok = holds in bad and re.search(pattern, bad)
            print(f"{'PASS' if ok else 'FAIL'}  {chart}/{suite}: planted in {os.path.basename(plant[0])}, {'found' if ok else 'NOT found' + chr(10) + out[-2000:]}"); red |= not ok
    return red


if __name__ == "__main__":
    sys.exit(main())
