#!/usr/bin/env python3
"""The order's chart writes and reads YAML only through the checked helpers (chart/templates/_checked-yaml.tpl).

toYaml returns an empty text and fromYaml a map with the key Error when they fail, and a template goes on with either. Flagged in
chart/templates, outside that file and outside comments: any toYaml, and a fromYaml that is not fed through
selfservice-krateo.parsed or tested with hasKey $var "Error". Usage: check-checked-yaml.py [--self-test] [TEMPLATES-DIR]   (exit 1 on any finding)
"""
import pathlib, re, sys, tempfile

COMMENT = re.compile(r"\{\{-?\s*/\*.*?\*/\s*-?\}\}", re.S)
ACTION = re.compile(r"\{\{.*?\}\}", re.S)
TO = re.compile(r"(?<![\w.$\"])toYaml(Pretty)?\b")
FROM = re.compile(r"(?<![\w.$\"])fromYaml\b")
CHECKED = re.compile(r'include "selfservice-krateo\.parsed"[^|{}]*(\|\s*)?fromYaml\b|fromYaml \(include "selfservice-krateo\.parsed"|\.Files\.Get[^|{}]*\|\s*fromYaml\b')


def findings(root):
    out = []
    for f in sorted(pathlib.Path(root).rglob("*")):
        if not f.is_file() or f.name == "_checked-yaml.tpl":
            continue
        text = COMMENT.sub(lambda m: "\n" * m.group(0).count("\n"), f.read_text())
        for a in ACTION.finditer(text):
            action, line = a.group(0), text.count("\n", 0, a.start()) + 1
            if TO.search(action):
                out.append(f'{f}:{line}: plain toYaml; use include "selfservice-krateo.yaml"')
            own = re.match(r"\{\{-?\s*(\$\w+)\s*:?=", action)   # read and then tested for the key Error by the caller itself
            tested = own and re.search(r'hasKey %s "Error"' % re.escape(own.group(1)), text[a.end():])
            if len(FROM.findall(action)) > len(CHECKED.findall(action)) and not tested:
                out.append(f'{f}:{line}: fromYaml without include "selfservice-krateo.parsed" in front of it')
    return out


def self_test():
    planted = {"to.yaml": "a:\n{{ toYaml .Values.x | indent 2 }}\n", "pipe.yaml": "{{- $v := .Values.x | toYaml -}}\n",
               "from.yaml": '{{- $v := include "a" . | fromYaml -}}\n'}
    clean = {"ok.yaml": '{{/* toYaml is named in a comment */}}\n{{ include "selfservice-krateo.yaml" .Values.x }}\n'
             '{{- $v := include "a" . | include "selfservice-krateo.parsed" | fromYaml -}}\n'
             '{{- $w := . | fromYaml -}}{{- if hasKey $w "Error" -}}{{- fail "x" -}}{{- end -}}\n'}
    bad = 0
    for name, body in list(planted.items()) + list(clean.items()):
        with tempfile.TemporaryDirectory() as d:
            pathlib.Path(d, name).write_text(body)
            found = bool(findings(d))
        ok = found == (name in planted)
        bad += not ok
        print(("ok  " if ok else "FAIL"), name, "flagged" if found else "passed")
    return 1 if bad else 0


if __name__ == "__main__":
    if "--self-test" in sys.argv:
        sys.exit(self_test())
    found = findings(sys.argv[1] if len(sys.argv) > 1 else "chart/templates")
    print("\n".join(found) if found else "no plain toYaml or unchecked fromYaml")
    sys.exit(1 if found else 0)
