#!/usr/bin/env python3
"""kyverno-cases.py <directory>: runs the cases of a kyverno-test.yaml through `kyverno apply` and compares every generated object.

`kyverno test` can't run them: in 1.19.2 it knows a custom kind (the Vcluster compositions) only together with clusterResources, and in that mode it
ignores the Context and drops all annotations of what is generated. `kyverno apply` takes both. Each case runs by itself, with only its
own trigger: everything it generates must be exactly the file generatedResource; a case without that file must generate nothing.
The directory holds kyverno-test.yaml, policy.yaml, the files it names, and the definitions as *-crd.yaml.
A case may carry "person", the name to print. Prints one line per case, RED <person>: ... for a case that is not as expected. Exit 1 when one is red or nothing was compared.
"""
import glob, os, subprocess, sys, tempfile
import yaml


def docs(path):
    return [d for d in yaml.safe_load_all(open(path)) if d]


def tidy(o):
    m = o["metadata"]
    labels = {k: v for k, v in (m.pop("labels", None) or {}).items() if k.split("/", 1)[0] != "generate.kyverno.io" and k != "app.kubernetes.io/managed-by"}
    if labels:
        m["labels"] = labels
    if not m.get("annotations", True):
        del m["annotations"]
    return o


def key(o):
    return "%s/%s" % (o["kind"], o["metadata"]["name"])


def main():
    where = sys.argv[1]
    at = lambda f: os.path.join(where, f)
    test = docs(at("kyverno-test.yaml"))[0]
    triggers = {d["metadata"]["name"]: d for f in test["resources"] for d in docs(at(f))}
    red = count = 0
    with tempfile.TemporaryDirectory() as tmp:
        crds, one, out = tmp + "/crds.yaml", tmp + "/trigger.yaml", tmp + "/out.yaml"
        # One file: each further --crd-paths would replace the kinds of the one before.
        with open(crds, "w") as f:
            yaml.safe_dump_all([d for c in sorted(glob.glob(at("*-crd.yaml"))) for d in docs(c)], f)
        cmd = ["kyverno", "apply"] + [at(p) for p in test["policies"]]
        cmd += ["--resource", one, "--context-file", at(test["context"]), "--crd-paths", crds, "--values-file", at(test["variables"]), "-o", out]
        for case in test["results"]:
            for name in case["resources"]:
                count += 1
                who = case.get("person", name)
                with open(one, "w") as f:
                    yaml.safe_dump(triggers[name], f)
                if os.path.exists(out):
                    os.remove(out)
                r = subprocess.run(cmd, capture_output=True, text=True)
                # The summary line must be there: without it nothing says that the policy was evaluated at all.
                if r.returncode or "fail: 0, warn: 0, error: 0," not in r.stdout:
                    print((r.stdout + r.stderr)[-3000:])
                    print("RED %s: the policy did not run without an error" % who)
                    red += 1
                    continue
                got = {key(o): tidy(o) for o in docs(out)} if os.path.exists(out) else {}
                want = {key(o): tidy(o) for o in docs(at(case["generatedResource"]))} if case.get("generatedResource") else {}
                wrong = sorted(k for k in set(got) | set(want) if got.get(k) != want.get(k))
                if wrong:
                    red += 1
                    print("RED %s: %d objects, %d expected, different: %s" % (who, len(got), len(want), ", ".join(wrong)))
                    print("    got  %s\n    want %s" % (got.get(wrong[0]), want.get(wrong[0])))
                else:
                    print("ok  %s: %d objects" % (who, len(got)))
    print("%d cases, %d red" % (count, red))
    return 1 if red or not count else 0


if __name__ == "__main__":
    sys.exit(main())
