#!/usr/bin/env python3
"""The translation keys of capability titles that these charts use by default exist in the portal's catalogue, with the same English text.

hack/fixtures/frontend-title-keys.json is a copy of the English texts of the portal's app.capabilities.titles.* keys. Both ways:
  - every key a chart here sets by default must be in the list, and the English title beside it must equal the list's text (FAIL otherwise:
    a key the portal does not know silently shows the English title for everyone);
  - the keys in the list that none of these charts uses are printed by name (INFO; other charts use them).
Requires python3 + PyYAML. Run from the repository root.
"""
import json
import re
import sys

import yaml

cat = json.load(open("hack/fixtures/frontend-title-keys.json", encoding="utf-8"))["en"]
used = {}
ann = yaml.safe_load(open("announcements/values.yaml"))["tenantCapability"]["titleKey"]
m = re.search(r"krateo\.io/title: (.+)", open("announcements/templates/rbac.yaml").read())
used[ann] = m.group(1).strip().strip('"')
ta = yaml.safe_load(open("tenant-access/values.yaml"))["capability"]
used[ta["titleKey"]] = ta["title"]
fails = 0
for k, t in sorted(used.items()):
    ok = k in cat
    print(("PASS  " if ok else "FAIL  ") + f"{k} is in the portal's catalogue")
    fails += not ok
    if ok:
        same = cat[k] == t
        print(("PASS  " if same else "FAIL  ") + f"...and its English text is {cat[k]!r}" + ("" if same else f" (the chart says {t!r})"))
        fails += not same
print("INFO  keys in the catalogue that these charts do not use: " + ", ".join(sorted(k.replace("app.capabilities.titles.", "") for k in cat if k not in used)))
sys.exit(1 if fails else 0)
