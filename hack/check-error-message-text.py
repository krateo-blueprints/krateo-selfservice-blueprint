#!/usr/bin/env python3
"""The text of an error message (`fail`, `required`) is fixed text plus the chart's name and version and the release's
own name and namespace, and nothing else: it names the field and what is allowed.

An argument of the message may be:
  - a string or number literal,
  - .Release.Name, .Release.Namespace, .Chart.Name, .Chart.Version (also with a leading $),
  - a variable that the same named template only ever assigns a literal, or one of those four, to (`$min := "0.3.800"`),
  - (join "sep" $list) of a list that the template only builds from literals (`$k := list`, `$k = append $k "x"`).
Anything else is refused: a field (.Values...), a variable read from a field, a lookup result, a function result, an
include, a joined list.

  check-error-message-text.py [--self-test] [DIR ...]      DIR defaults to the chart directories named in CHARTS below.
No helm and no cluster.
"""
import os
import re
import sys

CHARTS = ["chart", "child-platform-status"]

ALLOWED_ARG = re.compile(r"^\$?\.(Release\.(Name|Namespace)|Chart\.(Name|Version))$")
LITERAL = re.compile(r'^("(?:[^"\\]|\\.)*"|`[^`]*`|-?\d+)$')
ACTION = re.compile(r"\{\{-?(.*?)-?\}\}", re.S)
CALL = re.compile(r"(?<![\w.$])(fail|required)(?![\w.])")


def strip_comments(text):
    # the lines stay, so a reported line number is the file's own
    return re.sub(r"\{\{-?\s*/\*.*?\*/\s*-?\}\}", lambda m: "\n" * m.group(0).count("\n"), text, flags=re.S)


def mask_strings(s):
    """The same text with the inside of every string literal blanked, so a word in a message is not read as a call."""
    return re.sub(r'"(?:[^"\\]|\\.)*"|`[^`]*`', lambda m: m.group(0)[0] + "_" * (len(m.group(0)) - 2) + m.group(0)[-1], s)


def split_top(s):
    """Split an argument list at top-level spaces, keeping strings and parentheses whole."""
    out, cur, depth, i = [], "", 0, 0
    while i < len(s):
        c = s[i]
        if c in "\"`":
            j = i + 1
            while j < len(s) and s[j] != c:
                j += 2 if (c == '"' and s[j] == "\\") else 1
            cur += s[i:j + 1]
            i = j + 1
            continue
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
        if c.isspace() and depth == 0:
            if cur:
                out.append(cur)
            cur = ""
        else:
            cur += c
        i += 1
    if cur:
        out.append(cur)
    return out


def literal_vars(text):
    """Variables that the text only ever assigns a literal, or the release's or chart's own name, namespace or version,
    and the variables that only collect such literals in a list (`$k := list`, `$k = append $k "x"`).
    Returns (single values, collected lists)."""
    lit, other, lists, list_other, appends, binders = set(), set(), set(), set(), [], []
    # `range $k := list "a" "b"`: $k is one of the literals
    for m in re.finditer(r"range\s+(\$\w+)\s*:=\s*list((?:\s+(?:\"(?:[^\"\\]|\\.)*\"|`[^`]*`))+)\s*-?\}\}", text):
        lit.add(m.group(1))
        binders.append(m.group(1))
    for m in re.finditer(r"(\$\w+)\s*(:?=)\s*([^}]*?)\s*-?\}\}", text, re.S):
        name, _, value = m.groups()
        v = value.strip()
        if name in binders and v.startswith("list") and v != "list":
            continue
        if v == "list":
            lists.add(name)
        elif re.match(r"^append\s+%s\s+" % re.escape(name), v):
            appends.append((name, v.split(None, 2)[2].strip() if len(v.split(None, 2)) > 2 else ""))
        else:
            (lit if (LITERAL.match(v) or ALLOWED_ARG.match(v)) else other).add(name)
    singles = lit - other
    for name, arg in appends:
        (lists if (LITERAL.match(arg) or ALLOWED_ARG.match(arg) or arg in singles) else list_other).add(name)
    # a range variable that is also assigned something else in the scope is not a literal
    return lit - other, lists - list_other - lit - other


def balanced(s, i):
    """The text of the parenthesised group starting at s[i] == '(', or None."""
    depth, j = 0, i
    while j < len(s):
        c = s[j]
        if c in "\"`":
            k = j + 1
            while k < len(s) and s[k] != c:
                k += 2 if (c == '"' and s[k] == "\\") else 1
            j = k
        elif c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return s[i:j + 1]
        j += 1
    return None


def call_sites(texts):
    """name -> for every `include "name" (list a b c)` the list of its arguments (None where the call is not of that form)."""
    sites = {}
    for body in texts:
        for m in re.finditer(r'(?:include|template)\s+"([^"]+)"\s*', body):
            rest = body[m.end():]
            args = None
            if rest.startswith("("):
                grp = balanced(rest, 0)
                parts = split_top(grp[1:-1].strip()) if grp else []
                if parts and parts[0] == "list":
                    args = parts[1:]
            sites.setdefault(m.group(1), []).append(args)
    return sites


def fixed_params(scope, sites):
    """Variables of a named template taken as `$v := index . N` where every call of the template passes a literal at N."""
    m = re.match(r'\s*\{\{-?\s*define\s+"([^"]+)"', scope)
    if not m or m.group(1) not in sites:
        return set()
    calls = sites[m.group(1)]
    out = set()
    for v, n in re.findall(r"(\$\w+)\s*:=\s*index\s+\.\s+(\d+)\s*-?\}\}", scope):
        n = int(n)
        if calls and all(a is not None and len(a) > n and (LITERAL.match(a[n]) or ALLOWED_ARG.match(a[n])) for a in calls):
            out.add(v)
    return out


def scopes(body):
    """A named template (define) is a scope of its own: $ns in one is not $ns in another."""
    parts = re.split(r"(?=\{\{-?\s*define\b)", body)
    pos = 0
    for part in parts:
        yield pos, part
        pos += len(part)


def check_operand(op, lits, lists=frozenset()):
    """Return a reason the operand may carry a value, or None."""
    op = op.strip()
    if LITERAL.match(op):
        return None
    if ALLOWED_ARG.match(op) or (op in lits):
        return None
    if op.startswith("(") and op.endswith(")"):
        j = split_top(op[1:-1].strip())
        if len(j) == 3 and j[0] == "join" and LITERAL.match(j[1]) and j[2] in lists:
            return None
    if op.startswith("(") and op.endswith(")"):
        inner = split_top(op[1:-1].strip())
        if inner and inner[0] == "printf":
            if len(inner) < 2 or not LITERAL.match(inner[1]):
                return "the format of printf is not a literal"
            for a in inner[2:]:
                r = check_operand(a, lits, lists)
                if r:
                    return r
            return None
        return "a call other than printf: " + op[:60]
    return "an expression that may carry a value: " + op[:60]


def check_text(text, name, sites=None):
    problems = []
    body = strip_comments(text)
    sites = call_sites([body]) if sites is None else sites
    for base, scope in scopes(body):
        lits, lists = literal_vars(scope)
        lits = lits | (fixed_params(scope, sites) - {v for v, _ in re.findall(r"(\$\w+)\s*(:?=)", re.sub(r"\$\w+\s*:=\s*index\s+\.\s+\d+", "", scope))})
        for m in ACTION.finditer(scope):
            act = m.group(1)
            line = body[:base + m.start()].count("\n") + 1
            # the action may hold the call inside an if/else expression or after a pipe: take every call in it
            for c in CALL.finditer(mask_strings(act)):
                toks = split_top(act[c.end():].strip())
                if not toks:
                    continue
                # `required "message" value`: the message is the first operand; `fail X`: X is the first operand
                r = check_operand(toks[0], lits, lists)
                if r:
                    problems.append("%s:%d: %s: %s" % (name, line, c.group(1), r))
    return problems


def check_dirs(dirs):
    files = []
    for d in dirs:
        for root, _, names in os.walk(os.path.join(d, "templates")):
            for f in sorted(names):
                if f.endswith((".yaml", ".tpl", ".yml")):
                    p = os.path.join(root, f)
                    with open(p, encoding="utf-8") as fh:
                        files.append((p, fh.read()))
    sites = call_sites([strip_comments(t) for _, t in files])
    problems = []
    for p, t in files:
        problems += check_text(t, p, sites)
    return problems


def self_test():
    good = [
        '{{- fail "childAdmin.password must not be set" -}}',
        '{{- fail (printf "the namespace %s must carry the key os-interface" .Release.Namespace) -}}',
        '{{- $min := "0.3.800" }}{{- fail (printf "installer version must be >= %s" $min) -}}',
        '{{ required "childKrateo.x is required" .Values.x }}',
        '{{- $ns := .Release.Namespace }}{{- fail (printf "namespace %s" $ns) -}}',
        '{{- fail (printf "%s %s of release %s" $.Chart.Name .Chart.Version .Release.Name) -}}',
    ]
    good.append('{{- define "x" }}{{- $k := index . 0 }}{{- fail (printf "key %s is bad" $k) -}}{{- end }}{{- include "x" (list "some-key") }}{{- include "x" (list "other-key") }}')
    good.append('{{- $k := list }}{{- range $x := list "a" "b" }}{{- if $.Values.on }}{{- $k = append $k $x }}{{- end }}{{- end }}{{- fail (printf "keys: %s" (join ", " $k)) -}}')
    bad = {
        "a parameter that one caller fills from a field": '{{- define "x" }}{{- $k := index . 0 }}{{- fail (printf "key %s is bad" $k) -}}{{- end }}{{- include "x" (list "some-key") }}{{- include "x" (list .Values.k) }}',
        "a parameter of a template that is called with something else than a list": '{{- define "x" }}{{- $k := index . 0 }}{{- fail (printf "key %s is bad" $k) -}}{{- end }}{{- include "x" . }}',
        "a list collecting a field": '{{- $k := list }}{{- $k = append $k .Values.name }}{{- fail (printf "keys: %s" (join ", " $k)) -}}',
        "a list collecting a range over a field": '{{- $k := list }}{{- range $x := .Values.names }}{{- $k = append $k $x }}{{- end }}{{- fail (printf "keys: %s" (join ", " $k)) -}}',
        "a field": '{{- fail (printf "size %q" .Values.size) -}}',
        "a variable read from a field": '{{- $v := .Values.x }}{{- fail (printf "bad %q" $v) -}}',
        "a variable read from the cluster": '{{- $o := lookup "v1" "Secret" "a" "b" }}{{- fail (printf "bad %s" $o) -}}',
        "required, printf of a name from a field": '{{ required (printf "%s.workers is required" $pool) .Values.x }}',
        "a joined list": '{{- fail (printf "missing %s" (join " and " $m)) -}}',
        "a message that is a variable": '{{- fail $msg -}}',
        "a variable of another template scope": '{{- define "a" }}{{- $ns := .Release.Namespace }}{{- end }}{{- define "b" }}{{- $ns := .Values.x }}{{- fail (printf "%s" $ns) -}}{{- end }}',
        "a variable assigned a literal and also a field": '{{- $a := "x" }}{{- $a = .Values.y }}{{- fail (printf "%s" $a) -}}',
        "a format that is not a literal": '{{- fail (printf $fmt .Release.Name) -}}',
        "a multi-line call": '{{- fail (printf "a %q\n b"\n  .Values.z) -}}',
    }
    for t in good:
        p = check_text(t, "good")
        if p:
            print("FAIL  a clean message was refused: %s -> %s" % (t, p))
            return 1
    print("ok   control: the clean messages pass")
    for name, t in bad.items():
        if not check_text(t, "bad"):
            print("FAIL  not refused: " + name)
            return 1
        print("ok   refused: " + name)
    print("error message check: refuses every planted case")
    return 0


def main(argv):
    if argv[:1] == ["--self-test"]:
        return self_test()
    dirs = argv or CHARTS
    if not argv:
        # a chart this check does not read yet is named, so that nobody believes everything is covered
        here = [d for d in sorted(os.listdir(".")) if os.path.isdir(os.path.join(d, "templates")) and d not in CHARTS]
        if here:
            print("not covered yet: " + ", ".join(here))
    problems = check_dirs(dirs)
    for p in problems:
        print(p)
    if problems:
        print("\n%d error message(s) may carry a value. Name the field and what is allowed, not what was entered." % len(problems))
        return 1
    print("ok   no error message carries a value (%s)" % ", ".join(dirs))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
