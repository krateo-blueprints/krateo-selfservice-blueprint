#!/usr/bin/env python3
"""The kinds no team is ever given stand in files/never-offered.yaml, which the template reads. The form's rule and the unit tests must name the same ones.
--self-test: a list with one kind less, and an empty one, are reported."""
import json, pathlib, re, sys

root = pathlib.Path(__file__).resolve().parent.parent


def differences(listed, schema, tested):
    if not listed: return ["files/never-offered.yaml names no kind"]
    return ["%s: %s" % (where, ", ".join(sorted(listed ^ other))) for where, other in (("the form's rule", schema), ("the unit tests", tested)) if listed != other]


listed = set(re.findall(r"^- ([a-z][-a-z0-9]*)$", (root / "files/never-offered.yaml").read_text(), re.M))
rule = json.loads((root / "values.schema.json").read_text())["properties"]["services"]["items"]["x-kubernetes-validations"][0]["rule"]
found = re.fullmatch(r"!\(self in \[(.*)\]\)", rule)
if not found: sys.exit("FAIL refused kinds: the form's rule has another shape")
schema = set(re.findall(r"'([^']+)'", found.group(1)))
tested = set(re.findall(r"^  - it: refuses ([a-z]+)$", (root / "tests/never_offered_test.yaml").read_text(), re.M))
# tenant-onboarding refuses the same kinds in a tenant's Role, except the one kind tenants order on the parent. Read as text: no YAML module needed.
ALLOWED_THERE = {"selfservicekrateoes"}
onboarding = re.search(r"^  refusedCompositionResources:\n((?:    - \S+\n)+)", (root.parent / "tenant-onboarding/values.yaml").read_text(), re.M)
if not onboarding: sys.exit("FAIL refused kinds: tenant-onboarding's list was not read")
onboarding = set(re.findall(r"^    - (\S+)$", onboarding.group(1), re.M))


chart = set(re.findall(r"^- ([a-z][-a-z0-9]*)$", (root.parent / "chart/files/never-offered.yaml").read_text(), re.M))  # the platform key child-tenancy-compositions


def onboarding_differs(listed, there): return sorted((listed - ALLOWED_THERE) ^ there)


if "--self-test" in sys.argv:
    if not (onboarding_differs(listed - {"nova"}, onboarding) and onboarding_differs(listed, onboarding - {"nova"}) and onboarding_differs(listed, onboarding | ALLOWED_THERE)):
        sys.exit("FAIL refused kinds: a planted difference of tenant-onboarding was not seen")
    if not (listed ^ (chart - {"nova"})): sys.exit("FAIL refused kinds: a planted difference of chart/files/never-offered.yaml was not seen")
    less = listed - {"tenants"}
    if not (differences(less, schema, tested) and differences(listed, less, tested) and differences(listed, schema, less) and differences(set(), schema, tested)):
        sys.exit("FAIL refused kinds: a planted difference was not seen")
wrong = differences(listed, schema, tested)
if wrong: sys.exit("FAIL refused kinds, not the same as in files/never-offered.yaml: " + "; ".join(wrong))
if onboarding_differs(listed, onboarding): sys.exit("FAIL refused kinds, tenant-onboarding refusedCompositionResources differs: " + ", ".join(onboarding_differs(listed, onboarding)))
if listed != chart: sys.exit("FAIL refused kinds, chart/files/never-offered.yaml differs: " + ", ".join(sorted(listed ^ chart)))
print("refused kinds: the same %d in the list, the form's rule and the unit tests, and in chart/; tenant-onboarding refuses them too, except selfservicekrateoes" % len(listed))
