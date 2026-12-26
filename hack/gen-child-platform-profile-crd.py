#!/usr/bin/env python3
"""Generate child-platform-profile-crd/templates/crd.yaml from child-platform-profile/values.schema.json.

The profile's values ARE its spec, so the CRD's spec schema is the values schema with what a CRD cannot carry removed:
`$schema`, the injected `global`, `propertyNames` (a CEL rule on the map carries the key check) and `additionalProperties: false` (a structural schema cannot say it; an unknown key is
pruned by the API server, and `helm` refuses it earlier, against the closed values schema). Everything else (types,
patterns, bounds, enums, defaults, CEL) is kept, so the cluster refuses what the chart refuses.

Usage: gen-child-platform-profile-crd.py            rewrite the CRD template
       gen-child-platform-profile-crd.py --check    exit 1 when the template is not what the schema generates
Run from the repository root.
"""
import json, pathlib, sys

repo = pathlib.Path(__file__).resolve().parent.parent
schema = json.loads((repo / "child-platform-profile" / "values.schema.json").read_text())


def convert(node):
    if isinstance(node, dict):
        out = {}
        for k, v in node.items():
            if k == "$schema":
                continue
            if k == "additionalProperties" and v is False:
                continue
            # `propertyNames` is JSON Schema, not part of a CRD's structural schema (the API server does not know the field). A map
            # keyed by a validated name carries it in the values schema for helm and the same rule as a CEL `self.all(k, ...)` on the
            # map (x-kubernetes-validations), which this keeps.
            if k == "propertyNames":
                continue
            # A free-form node (vcluster) says it twice, additionalProperties true and preserve-unknown-fields; the API server's strict
            # field validation then still names its keys unknown. preserve-unknown-fields alone is the CRD's way to say it.
            if k == "additionalProperties" and v is True and node.get("x-kubernetes-preserve-unknown-fields"):
                continue
            out[k] = convert(v)
        return out
    if isinstance(node, list):
        return [convert(v) for v in node]
    return node


spec = convert(schema)
spec["properties"].pop("global", None)
spec.pop("title", None)

crd = {
    "apiVersion": "apiextensions.k8s.io/v1",
    "kind": "CustomResourceDefinition",
    "metadata": {"name": "childplatformprofiles.selfservice.krateo.io",
                 "annotations": {"helm.sh/resource-policy": "keep"}},
    "spec": {
        "group": "selfservice.krateo.io",
        "scope": "Cluster",
        "names": {"kind": "ChildPlatformProfile", "listKind": "ChildPlatformProfileList",
                  "plural": "childplatformprofiles", "singular": "childplatformprofile"},
        "versions": [{
            "name": "v1alpha1", "served": True, "storage": True,
            "schema": {"openAPIV3Schema": {
                "type": "object",
                "description": "The platform-wide settings of every child Krateo. The one in use is named `default`.",
                "properties": {
                    "apiVersion": {"type": "string"}, "kind": {"type": "string"}, "metadata": {"type": "object"},
                    "spec": spec,
                },
            }},
        }],
    },
}
header = ("# GENERATED from values.schema.json by hack/gen-child-platform-profile-crd.py (checked in CI: --check).\n"
          "# Do not edit by hand: change values.schema.json and regenerate.\n")
text = header + json.dumps(crd, indent=2, ensure_ascii=False) + "\n"
# Helm would evaluate a `{{` inside a description.
assert "{{" not in text, "the schema carries a template delimiter"
target = repo / "child-platform-profile-crd" / "templates" / "crd.yaml"
if "--check" in sys.argv:
    if not target.is_file() or target.read_text() != text:
        print(f"::error::{target} is not what values.schema.json generates; run hack/gen-child-platform-profile-crd.py")
        sys.exit(1)
    print("crd.yaml matches values.schema.json")
else:
    target.write_text(text)
