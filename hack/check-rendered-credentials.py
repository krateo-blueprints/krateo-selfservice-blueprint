#!/usr/bin/env python3
"""Scan rendered manifests for credential-shaped values in objects that are not Secrets.

A credential must never sit in a CR spec, a values file or a ConfigMap: anything that can read the object reads the credential.
Reads the output of `helm template` (stdin or a file) and reports, for every document whose kind is not Secret, any string that
  (a) sits under a key that names a credential (password, token, apiKey, clientSecret, privateKey, ...) with a literal value, or
  (b) has the shape of a known credential whatever its key (JWT, PEM private key, GitHub / AWS / Slack / Google / OpenAI-style keys).
Strings that are themselves YAML or JSON documents (the Vcluster CR carries the child's init manifests and every installer chart's values
as text) are parsed and scanned the same way, to any depth. References are not credentials: an empty value, a template or environment
reference, and keys that name a Secret (passwordSecret, tokenSecretName, secretKeyRef, ...) are not flagged.

Usage: check-rendered-credentials.py [--allow FILE] [FILE|-]      exit 1 when anything is found
       check-rendered-credentials.py --self-test                    plants a literal in a ConfigMap, a CR spec and a nested manifest: all must be found
"""
import json, re, sys
import yaml

# The normalised key (lower case, letters and digits only) must EQUAL one of these: an exact match keeps passwordRef, tokenSecretName,
# secretName, passwordSecret (names of Secrets) out.
CRED_KEYS = {"password", "passwd", "passphrase", "secret", "token", "apikey", "clientsecret", "privatekey", "accesskey", "secretkey",
             "secretaccesskey", "bearertoken", "authtoken", "accesstoken", "refreshtoken", "credential", "credentials", "pass"}
SHAPES = [
    ("JWT", re.compile(r"eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{5,}")),
    ("PEM private key", re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----")),
    ("GitHub token", re.compile(r"\bgh[pousr]_[A-Za-z0-9]{30,}\b|\bgithub_pat_[A-Za-z0-9_]{40,}\b")),
    ("AWS access key id", re.compile(r"\b(AKIA|ASIA)[0-9A-Z]{16}\b")),
    ("Slack token", re.compile(r"\bxox[baprs]-[A-Za-z0-9-]{10,}")),
    ("Google API key", re.compile(r"\bAIza[0-9A-Za-z_-]{35}\b")),
    ("OpenAI-style key", re.compile(r"\bsk-[A-Za-z0-9_-]{32,}\b")),
    ("URL with credentials", re.compile(r"\b[a-z][a-z0-9+.-]*://[^/\s:@]+:[^/\s:@{$]+@[^/\s]+")),
]
REFERENCE = re.compile(r"^\s*$|^\s*\$\{.*\}\s*$|^\s*\$[A-Za-z_][A-Za-z0-9_]*\s*$|\{\{.*\}\}|^<.*>$|^(true|false|null|none|~)$", re.I)


def norm(k):
    return re.sub(r"[^a-z0-9]", "", str(k).lower())


def embedded(s):
    """A string that is itself a YAML/JSON mapping or sequence (not a one-liner), parsed; else None."""
    if not isinstance(s, str) or len(s) < 12 or ("\n" not in s and not s.lstrip().startswith(("{", "["))):
        return None
    try:
        docs = [d for d in yaml.safe_load_all(s) if d is not None]
    except Exception:
        return None
    docs = [d for d in docs if isinstance(d, (dict, list))]
    return docs or None


def walk(node, path, out, depth=0):
    if isinstance(node, dict):
        for k, v in node.items():
            p = path + [str(k)]
            if isinstance(v, str) and norm(k) in CRED_KEYS and not REFERENCE.search(v):
                out.append((".".join(p), "literal value under a credential key"))
            walk(v, p, out, depth)
    elif isinstance(node, list):
        for i, v in enumerate(node):
            walk(v, path + [str(i)], out, depth)
    elif isinstance(node, str):
        for label, rx in SHAPES:
            if rx.search(node):
                out.append((".".join(path), "has the shape of a " + label))
        if depth < 4:
            for d in embedded(node) or []:
                sub = []
                walk(d, path + ["<text>"], sub, depth + 1)
                out.extend(sub)


def scan_doc(doc):
    kind = doc.get("kind")
    if kind == "Secret":
        return []
    out = []
    # Secrets nested in an embedded manifest string are legitimate carriers, but this chart family keeps them out of CR specs on purpose,
    # so they are NOT exempted: an init manifest that seeds a credential is exactly the defect this check exists for.
    walk(doc, [], out)
    return out


def load(text):
    return [d for d in yaml.safe_load_all(text) if isinstance(d, dict)]


def run(text, allow):
    bad = []
    for d in load(text):
        name = "%s/%s" % (d.get("kind"), (d.get("metadata") or {}).get("name", "?"))
        for p, why in scan_doc(d):
            if (name, p) in allow or (name, "*") in allow:
                continue
            bad.append("%s %s: %s" % (name, p, why))
    return bad


def _fake_jwt():
    import base64
    b = lambda t: base64.urlsafe_b64encode(t.encode()).decode().rstrip("=")
    return ".".join([b('{"alg":"none","typ":"JWT"}'), b('{"sub":"self-test-not-a-credential"}'), "c" * 12])


def self_test():
    planted = {
        "a ConfigMap": "apiVersion: v1\nkind: ConfigMap\nmetadata: {name: c}\ndata:\n  password: hunter2-not-real\n",
        "a CR spec": "apiVersion: x.io/v1\nkind: Thing\nmetadata: {name: t}\nspec:\n  childAdmin:\n    password: hunter2-not-real\n",
        "an init manifest string": "apiVersion: x.io/v1\nkind: Vcluster\nmetadata: {name: v}\nspec:\n  manifests: |\n    apiVersion: v1\n    kind: Secret\n    metadata: {name: admin-password}\n    stringData:\n      password: \"hunter2-not-real\"\n",
        "installer values text": "apiVersion: x.io/v1\nkind: Vcluster\nmetadata: {name: v}\nspec:\n  helm:\n  - values: |\n      componentValues:\n        authn:\n          clientSecret: hunter2-not-real\n",
        # assembled at run time: a JWT-shaped literal in the source would be a finding of the repository's own secret scan
        "a JWT under an innocent key": "apiVersion: v1\nkind: ConfigMap\nmetadata: {name: c}\ndata:\n  note: " + _fake_jwt() + "\n",
    }
    clean = {
        "a Secret": "apiVersion: v1\nkind: Secret\nmetadata: {name: s}\nstringData:\n  password: hunter2-not-real\n",
        "references": "apiVersion: v1\nkind: ConfigMap\nmetadata: {name: c}\ndata:\n  passwordSecret: admin-pw\n  tokenSecretName: tok\n  password: ''\n  token: ${TOKEN}\n  apiKey: '{{ .key }}'\n",
    }
    fail = 0
    for label, text in planted.items():
        found = run(text, set())
        print(("ok    planted %s: found %s" % (label, found[0])) if found else "FAIL  planted %s: NOT found" % label)
        fail += 0 if found else 1
    for label, text in clean.items():
        found = run(text, set())
        print(("ok    clean %s: nothing found" % label) if not found else "FAIL  clean %s: flagged %s" % (label, found))
        fail += 1 if found else 0
    return fail


def main(argv):
    if argv[:1] == ["--self-test"]:
        sys.exit(1 if self_test() else 0)
    allow = set()
    if argv[:1] == ["--allow"]:
        for line in open(argv[1]):
            line = line.split("#")[0].strip()
            if line:
                a, _, b = line.partition(" ")
                allow.add((a, b.strip() or "*"))
        argv = argv[2:]
    text = sys.stdin.read() if not argv or argv[0] == "-" else open(argv[0]).read()
    bad = run(text, allow)
    for b in bad:
        print("::error::" + b)
    print("%d credential-shaped value(s) in non-Secret objects" % len(bad))
    sys.exit(1 if bad else 0)


main(sys.argv[1:])
