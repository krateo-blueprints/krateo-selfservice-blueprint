#!/usr/bin/env python3
"""files/seal-chain.sql and files/seal-rowhash.sql are copies of krateo-audit-worm's own logic. This fetches the pinned commit named in
files/VENDORED and fails if a copy differs from its source: the chain SQL block (verify-chain.sql of the scripts ConfigMap) and the row-hash
expression (the helper krateo-audit-worm.rowHash). Needs network (raw.githubusercontent.com), python3 and nothing else.

usage: check-seal-chain-vendored.py [CHART_DIR]      (default: the directory above this file)
"""
import hashlib, os, re, sys, urllib.request

root = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
vend = open(os.path.join(root, "files", "VENDORED")).read()
repo = re.search(r"^source_repo: (\S+)", vend, re.M).group(1)
commit = re.search(r"^source_commit: ([0-9a-f]{40})", vend, re.M).group(1)
want_chain = re.search(r"sha256_of_source_block: ([0-9a-f]{64})", vend).group(1)
want_row = re.search(r"sha256_of_source_expression: ([0-9a-f]{64})", vend).group(1)


def fetch(path):
    url = f"https://raw.githubusercontent.com/{repo}/{commit}/{path}"
    with urllib.request.urlopen(url, timeout=60) as r:
        return r.read().decode()


bad = []
cm = fetch("charts/krateo-audit-worm/templates/configmap-scripts.yaml")
a = cm.index("  verify-chain.sql: |\n") + len("  verify-chain.sql: |\n")
b = cm.index("  lib.sh: |")
block = "\n".join(l[4:] if l.startswith("    ") else l for l in cm[a:b].split("\n")).rstrip("\n") + "\n"
if hashlib.sha256(block.encode()).hexdigest() != want_chain:
    bad.append("the source's verify-chain.sql block no longer has the checksum in files/VENDORED")
mine = open(os.path.join(root, "files", "seal-chain.sql")).read()
mine_body = "\n".join(l for l in mine.split("\n") if not l.startswith("-- ")).strip("\n")
src_body = block.replace("{{ .Values.sealTable }}", "__SEAL__").replace("{{ .Values.wormTable }}", "__WORM__").strip("\n")
if mine_body != src_body:
    bad.append("files/seal-chain.sql differs from the source block (apart from its leading comment and the table placeholders)")
h = fetch("charts/krateo-audit-worm/templates/_helpers.tpl")
m = re.search(r'define "krateo-audit-worm.rowHash" -}}\n(.*?)\n\{\{- end', h, re.S)
expr = m.group(1).strip() if m else ""
if hashlib.sha256(expr.encode()).hexdigest() != want_row:
    bad.append("the source's rowHash expression no longer has the checksum in files/VENDORED")
if expr not in open(os.path.join(root, "files", "seal-rowhash.sql")).read():
    bad.append("files/seal-rowhash.sql does not hold the source's rowHash expression")
if bad:
    print("\n".join("FAIL " + x for x in bad)); sys.exit(1)
print(f"OK: files/seal-chain.sql and files/seal-rowhash.sql equal {repo}@{commit[:8]}")
