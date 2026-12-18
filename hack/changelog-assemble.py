#!/usr/bin/env python3
"""Assemble the changelog fragments in changelog.d/ into CHANGELOG.md.

  changelog-assemble.sh X.Y.Z            move every fragment under a new "## X.Y.Z" heading, delete the fragments
  changelog-assemble.sh --check          validate every fragment, change nothing
  changelog-assemble.sh --verify-release X.Y.Z
                                         pass only if CHANGELOG.md has "## X.Y.Z" and no fragment is left
Options: --dir DIR (default changelog.d)  --changelog FILE (default CHANGELOG.md)

Format of a fragment (also in changelog.d/README.md): a file `<slug>.md`, slug = [a-z0-9][a-z0-9-]*; an optional first
line naming a category (`### Added`, `### Changed`, `### Fixed`, `### Removed`, `### Security`, `### Breaking`, or the bare
word `BREAKING`); then bullets. Each non-blank body line starts with `- `, or is indented (a continuation of the bullet above).

The output is deterministic: fragments are read in byte order of their file name, uncategorised bullets come first, then
the categories in the fixed order above. Nothing is written until every fragment has been read and validated, and the
fragments are deleted only after CHANGELOG.md has been replaced, so a malformed fragment leaves the tree untouched.
"""
import os
import re
import sys

CATEGORIES = ["Breaking", "Added", "Changed", "Fixed", "Removed", "Security"]
HEADER = re.compile(r"^(?:### (Breaking|Added|Changed|Fixed|Removed|Security)|(BREAKING))\s*$", re.I)
SLUG = re.compile(r"^[a-z0-9][a-z0-9-]*\.md$")
VERSION = re.compile(r"^\d+\.\d+\.\d+$")
UNRELEASED = "## Unreleased"
CARRIED = "### Carried over from Unreleased"


def die(msg):
    print("changelog: " + msg, file=sys.stderr)
    sys.exit(1)


def parse_fragment(name, text):
    if not SLUG.match(name):
        die("%s: file name must be <slug>.md with slug [a-z0-9][a-z0-9-]*" % name)
    if "\r" in text or "\0" in text:
        die("%s: carriage return or NUL in fragment" % name)
    lines = text.split("\n")
    category = None
    if lines and HEADER.match(lines[0]):
        m = HEADER.match(lines[0])
        category = (m.group(1) or "Breaking").capitalize()
        lines = lines[1:]
    body = "\n".join(lines).strip("\n")
    if not body.strip():
        die("%s: no bullet in fragment" % name)
    blines = body.split("\n")
    if not blines[0].startswith("- "):
        die("%s: the first line after the optional category must start with '- '" % name)
    for i, ln in enumerate(blines, 1):
        if not ln.strip():
            continue
        if ln.startswith("- ") or ln[0] in " \t":
            if ln.startswith("- ") and not ln[2:].strip():
                die("%s: empty bullet at body line %d" % (name, i))
            continue
        die("%s: body line %d is neither a '- ' bullet nor an indented continuation (a second category line or a heading?)" % (name, i))
    return category, "\n".join(l.rstrip() for l in blines)


def read_fragments(d):
    if not os.path.isdir(d):
        return []
    out = []
    for name in sorted(os.listdir(d), key=lambda n: n.encode()):
        if name == "README.md" or name.startswith("."):
            continue
        path = os.path.join(d, name)
        if not os.path.isfile(path):
            die("%s: not a regular file" % path)
        try:
            with open(path, encoding="utf-8", newline="") as f:
                text = f.read()
        except UnicodeDecodeError:
            die("%s: not valid UTF-8" % name)
        cat, body = parse_fragment(name, text)
        out.append((name, cat, body))
    return out


def split_changelog(text):
    lines = text.split("\n")
    idx = [i for i, l in enumerate(lines) if l.rstrip() == UNRELEASED]
    if len(idx) != 1:
        die("CHANGELOG.md must contain exactly one '%s' heading (found %d)" % (UNRELEASED, len(idx)))
    start = idx[0]
    end = len(lines)
    for j in range(start + 1, len(lines)):
        if lines[j].startswith("## "):
            end = j
            break
    return lines[:start], "\n".join(lines[start + 1:end]).strip("\n"), lines[end:]


def assemble(version, frags, legacy):
    parts = ["## " + version, ""]
    plain = [b for _, c, b in frags if c is None]
    if plain:
        parts += ["\n".join(plain), ""]
    for cat in CATEGORIES:
        bodies = [b for _, c, b in frags if c == cat]
        if bodies:
            parts += ["### " + cat, "", "\n".join(bodies), ""]
    if legacy.strip():
        parts += [CARRIED, "", legacy, ""]
    return "\n".join(parts)


def main(argv):
    d, cl, mode, version = "changelog.d", "CHANGELOG.md", None, None
    args = list(argv)
    while args:
        a = args.pop(0)
        if a in ("--dir", "--changelog"):
            if not args:
                die("%s needs a value" % a)
            v = args.pop(0)
            d, cl = (v, cl) if a == "--dir" else (d, v)
        elif a == "--check":
            mode = "check"
        elif a == "--verify-release":
            mode = "verify"
        elif a.startswith("-"):
            die("unknown option " + a)
        elif version is None:
            version = a
        else:
            die("unexpected argument " + a)
    if mode is None:
        mode = "assemble"
    if mode == "check":
        if version:
            die("--check takes no version")
        n = len(read_fragments(d))
        print("changelog: %d fragment(s) valid" % n)
        return
    if not version or not VERSION.match(version):
        die("a version X.Y.Z (no v prefix) is required")
    try:
        with open(cl, encoding="utf-8", newline="") as f:
            text = f.read()
    except OSError as e:
        die("cannot read %s: %s" % (cl, e))
    head, legacy, rest = split_changelog(text)
    heading = "## " + version
    present = any(l.rstrip() == heading for l in text.split("\n"))
    frags = read_fragments(d)
    if mode == "verify":
        if not present:
            die("%s has no '%s' heading: assemble the changelog before tagging (hack/changelog-assemble.sh %s)" % (cl, heading, version))
        if frags:
            die("%d fragment(s) still in %s: assemble the changelog before tagging" % (len(frags), d))
        print("changelog: %s is assembled for %s" % (cl, version))
        return
    if present:
        die("%s already has a '%s' heading" % (cl, heading))
    if not frags and not legacy.strip():
        print("changelog: no fragments and an empty Unreleased section; nothing to do")
        return
    section = assemble(version, frags, legacy)
    new = "\n".join(head + [UNRELEASED, "", section] + rest)
    if not new.endswith("\n"):
        new += "\n"
    tmp = cl + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        f.write(new)
    os.replace(tmp, cl)
    for name, _, _ in frags:
        os.remove(os.path.join(d, name))
    print("changelog: %d fragment(s) assembled under %s" % (len(frags), heading))


if __name__ == "__main__":
    main(sys.argv[1:])
