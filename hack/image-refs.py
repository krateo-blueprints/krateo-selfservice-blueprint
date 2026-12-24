#!/usr/bin/env python3
"""Container image references, two ways.

  image-refs.py rendered FILE   the refs a render emits: the value of an `image`, `keystoneImage` or `imageName` key (YAML, or JSON inside an
                                embedded values string), in any shape the chart writes it
  image-refs.py possible        every ref the chart can emit: the image-valued keys of child-platform-profile/values.yaml, and
                                every registry-shaped literal in chart/templates

A ref is registry/path:tag, registry/path:tag@sha256:... or registry/path@sha256:...; a chart reference (oci://...) is not an image. The private voice UI chart
(childKrateo.voiceUi) is one: the chart names it by reference and version, so it adds no ref here.
"""
import re, sys, pathlib, yaml

REF = r"[A-Za-z0-9][A-Za-z0-9.\-]*(?::[0-9]+)?/[A-Za-z0-9._\-/]+(?::[A-Za-z0-9._\-]+(?:@sha256:[0-9a-f]{64})?|@sha256:[0-9a-f]{64})"
KEY = re.compile(r"""["']?(?:image|keystoneImage|imageName)["']?\s*:\s*["']?(%s)["']?""" % REF)


def rendered(path):
    return sorted(set(KEY.findall(open(path).read())))


def possible():
    refs = set()
    def walk(n, key=""):
        if isinstance(n, dict):
            for k, v in n.items():
                walk(v, k)
        elif isinstance(n, list):
            for v in n:
                walk(v, key)
        elif isinstance(n, str) and key in ("image", "keystoneImage") and re.fullmatch(REF, n):
            refs.add(n)
    walk(yaml.safe_load(open("child-platform-profile/values.yaml")))
    for f in pathlib.Path("chart/templates").glob("*"):
        for m in re.finditer(r'"((?:docker\.io|ghcr\.io|quay\.io|registry\.k8s\.io|gcr\.io)/%s)"' % REF[REF.index("[A-Za-z0-9._"):], f.read_text()):
            refs.add(m.group(1))
    # the preview image of the platform key postgres-image (chart/files/postgres-image.preview): the render with no cluster emits it
    refs.add(pathlib.Path("chart/files/postgres-image.preview").read_text().strip())
    return sorted(refs)


if __name__ == "__main__":
    out = rendered(sys.argv[2]) if sys.argv[1] == "rendered" else possible()
    print("\n".join(out))
