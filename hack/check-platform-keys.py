#!/usr/bin/env python3
"""The keys docs/configuration.md documents for krateo-system/selfservice-platform are exactly the keys
chart/files/platform-keys.yaml declares, which are the only keys the chart can read (its platformKey
helper refuses any other). Reads the first column of the table rows in the sections that name that ConfigMap; a ConfigMap key is a
backticked lowercase-and-hyphen name with no dot. Exit 1 on any difference, naming it. The control:
it must find the declared keys at all, or it fails as VOID rather than reporting agreement."""
import re, sys

# The file's own simple shape, read without a YAML library (none is guaranteed on the runner):
# under `keys:` one `  <name>: {...}` per key; under `patterns:` one `  - prefix: <prefix>` each.
declared, section = set(), None
for line in open("chart/files/platform-keys.yaml"):
    if re.match(r"^(keys|patterns):", line):
        section = line.split(":")[0]
    elif section == "keys" and (m := re.match(r"^  ([a-z][a-z0-9-]*):", line)):
        declared.add(m.group(1))
    elif section == "patterns" and (m := re.match(r"^  - prefix: ([a-z][a-z0-9-]*)", line)):
        declared.add(m.group(1) + "<plan>")
documented = set()
platform = False  # inside a section whose prose names the ConfigMap; a heading starts a new section
for line in open("docs/configuration.md"):
    if line.startswith("#"):
        platform = False
    if "selfservice-platform" in line:
        platform = True
    if not platform or not line.startswith("| `"):
        continue
    first = line.split("|")[1]
    documented |= {t for t in re.findall(r"`([^`]+)`", first) if re.fullmatch(r"[a-z][a-z0-9-]*(<plan>)?", t)}
if len(documented & declared) < len(declared) // 2:
    sys.exit(f"VOID: found only {len(documented & declared)} of {len(declared)} declared keys in docs/configuration.md; is the table read right?")
missing, extra = sorted(declared - documented), sorted(documented - declared)
for k in missing:
    print(f"declared in chart/files/platform-keys.yaml, not documented in docs/configuration.md: {k}")
for k in extra:
    print(f"documented in docs/configuration.md, not declared in chart/files/platform-keys.yaml: {k}")
if missing or extra:
    sys.exit(1)
print(f"platform keys: {len(declared)} declared, all documented, none extra")
