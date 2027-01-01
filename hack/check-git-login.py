#!/usr/bin/env python3
"""Names the customers who have the platform's Git login today and would lose it with selfservice-krateo 0.2.177 or later and today's platform keys.

From that version on the login is only handed to the customers named in the platform key git-provider-token-tenants. Run it before the step.

  check-git-login.py --keys KEYS.json --logins LOGINS.json
      KEYS.json    kubectl get configmap selfservice-platform -n krateo-system -o json (or the same object with the keys as they will be)
      LOGINS.json  kubectl get externalsecrets.external-secrets.io -A -o json; read for names and the store's name only. No Secret is read or needed
  check-git-login.py --self-test

A customer with their own Git connection keeps it and is never red. A customer who removed a connection and is named must also stand in
git-provider-token-after-disconnect; that is not visible in these two files. Exit 1 on any RED line, 2 when something could not be read.
"""
import argparse, json, pathlib, sys

STORE, NAMED, SUFFIX = "git-provider-token-store", "git-provider-token-tenants", "-git-provider"


class Unreadable(Exception):
    pass


def judge(config, logins):
    """[(kind, text)] for the ConfigMap's keys and the list of ExternalSecrets."""
    if (config.get("metadata") or {}).get("name") != "selfservice-platform":
        raise Unreadable("the first file is not the ConfigMap selfservice-platform")
    if not logins.get("items"):
        raise Unreadable("the list of ExternalSecrets is empty: that is not read as 'nobody has the login'")
    data = config.get("data") or {}
    store = (data.get(STORE) or "").strip()
    named = {x.strip() for x in (data.get(NAMED) or "").split(",") if x.strip()}
    out, seen = [], set()
    for e in sorted(logins["items"], key=lambda e: (e["metadata"]["namespace"], e["metadata"]["name"])):
        ns, name = e["metadata"]["namespace"], e["metadata"]["name"]
        if not (ns.startswith("tenant-") and name.endswith(SUFFIX)):
            continue
        who = "%s.%s" % (ns[len("tenant-"):], name[:-len(SUFFIX)]); seen.add(who)
        source = ((e.get("spec") or {}).get("secretStoreRef") or {}).get("name") or ""
        if source == "git-connection-" + ns:
            out.append(("KEEPS", "%s: own Git connection" % who))
        elif not store:
            out.append(("RED", "%s has the platform's Git login and would lose it: the key %s is not set" % (who, STORE)))
        elif who in named:
            out.append(("KEEPS", "%s: named in %s" % (who, NAMED)))
        else:
            out.append(("RED", "%s has the platform's Git login and would lose it: not named in %s. Write the name on the Installer object first, then make the step" % (who, NAMED)))
    for who in sorted(named - seen):
        out.append(("NOTE", "%s is named in %s and has no Git login today: new, or the name is misspelled" % (who, NAMED)))
    return out


def self_test():
    def keys(**kw):
        return {"metadata": {"name": "selfservice-platform"}, "data": {STORE: "git-token-store", **{k.replace("_", "-"): v for k, v in kw.items()}}}
    def login(ns, name, store="git-token-store"):
        return {"metadata": {"namespace": ns, "name": name}, "spec": {"secretStoreRef": {"name": store}}}
    two = {"items": [login("tenant-a", "one-git-provider"), login("tenant-b", "two-git-provider"), login("tenant-b", "two-llm-client-next", ""), login("other", "x-git-provider")]}
    own = {"items": [login("tenant-a", "one-git-provider", "git-connection-tenant-a")]}
    someone_elses = {"items": [login("tenant-a", "one-git-provider", "git-connection-tenant-b")]}
    def reds(*a):
        return [t for k, t in judge(*a) if k == "RED"]
    cases = [
        ("both are named", reds(keys(git_provider_token_tenants="a.one, b.two"), two), []),
        ("one is not named", reds(keys(git_provider_token_tenants="a.one"), two), ["b.two has"]),
        ("the key is absent", reds(keys(), two), ["a.one has", "b.two has"]),
        ("the key is empty", reds(keys(git_provider_token_tenants=""), two), ["a.one has", "b.two has"]),
        ("the right owner with another instance", reds(keys(git_provider_token_tenants="a.two,b.two"), two), ["a.one has"]),
        ("the store is not set", reds({"metadata": {"name": "selfservice-platform"}, "data": {NAMED: "a.one,b.two"}}, two), ["a.one has", "b.two has"]),
        ("an own connection, not named", reds(keys(), own), []),
        ("the connection of somebody else is no own connection", reds(keys(), someone_elses), ["a.one has"]),
        ("a misspelled name is pointed out", [t for k, t in judge(keys(git_provider_token_tenants="a.one,b.tow,b.two"), two) if k == "NOTE"], ["b.tow is named"]),
    ]
    bad = 0
    for name, got, want in cases:
        ok = len(got) == len(want) and all(g.startswith(w) for g, w in zip(got, want))
        bad += not ok; print("%s  self-test: %s: %s" % ("PASS" if ok else "FAIL", name, "; ".join(got) or "nothing"))
    for name, a in (("an empty list is not an answer", (keys(), {"items": []})), ("another ConfigMap is refused", ({"metadata": {"name": "x"}}, two))):
        try:
            judge(*a); bad += 1; print("FAIL  self-test: %s" % name)
        except Unreadable as e:
            print("PASS  self-test: %s: %s" % (name, e))
    return 1 if bad else 0


def main():
    a = argparse.ArgumentParser(); a.add_argument("--keys"); a.add_argument("--logins"); a.add_argument("--self-test", action="store_true"); a = a.parse_args()
    if a.self_test:
        return self_test()
    try:
        if not (a.keys and a.logins):
            raise Unreadable("--keys and --logins are both needed")
        found = judge(*(json.loads(pathlib.Path(f).read_text()) for f in (a.keys, a.logins)))
    except (Unreadable, KeyError, TypeError, OSError, ValueError) as e:
        print("NOT READ  %s: %s" % (type(e).__name__, e)); return 2
    for kind, text in found:
        print("%s  %s" % (kind, text))
    reds = sum(k == "RED" for k, _ in found)
    print("%d red" % reds)
    return 1 if reds else 0


if __name__ == "__main__":
    sys.exit(main())
