#!/usr/bin/env python3
"""The platform's spec does not depend on the storage class key once the platform exists.

chart/tests/storage_class_existing_{same,changed,removed}_test.yaml render the same existing platform (its control store was created
with class enc-a) with the key equal to that class, changed to another, and removed. Each takes a snapshot of the whole Vcluster spec.
This check compares the three snapshots byte for byte: a key that changed anything on an existing platform would make the API refuse
the control store's volume claim template (immutable) and fail the upgrade.

The check refuses to pass on nothing: each snapshot must hold exactly one entry, and it must carry the class (a planted
control: an entry that lacks `storageClass: enc-a` means the fixture did not render the existing platform).
Usage: check-storage-class-stable.py [repo-root]   (run after the unit tests, which write the snapshots)
"""
import pathlib, sys
import yaml

root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".")
names = ["same", "changed", "removed"]
bodies = {}
for n in names:
    f = root / "chart" / "tests" / "__snapshot__" / f"storage_class_existing_{n}_test.yaml.snap"
    if not f.exists():
        sys.exit(f"missing snapshot {f}")
    doc = yaml.safe_load(f.read_text()) or {}
    # helm-unittest writes `? <test title>` / `: {1: <rendered text>}`
    entries = [v for v in doc.values() if isinstance(v, dict) and len(v) == 1] if isinstance(doc, dict) else []
    if len(doc) != 1 or len(entries) != 1:
        sys.exit(f"{f}: expected one snapshot entry, found {len(doc)}")
    entries = [str(next(iter(entries[0].values())))]
    bodies[n] = entries[0]
if "storageClass: enc-a" not in bodies["same"]:
    sys.exit("the control snapshot does not carry storageClass: enc-a: the existing platform was not rendered")
bad = [n for n in names[1:] if bodies[n] != bodies["same"]]
if bad:
    sys.exit("the spec differs from the unchanged one when the key is " + " / ".join(bad) + ": the key changed an existing platform")
print("storage class: the spec of an existing platform is identical with the key unchanged, changed and removed")
