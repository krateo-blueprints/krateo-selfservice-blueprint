#!/usr/bin/env bash
# The onboarding rule started by a Person object (values trigger: person), with the kyverno CLI on PATH (CI pins v1.19.2).
# tests/kyverno-person/people.tsv has one line per case. The CLI can't assert "nothing generated", so this counts the objects in its output:
# five for everybody who must have them, one (the namespace) for a retired username, none for anybody else. Planted faults follow: each broken copy of the policy must turn it red.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template tenant-onboarding "$work/chart" --set trigger=person --set person.namespace=people --show-only templates/policy.yaml > "$work/policy.yaml"
kv="$(kyverno version)"; echo "${kv%%$'\n'*}"
build(){ # <directory> <policy file>
  mkdir -p "$1/generated"; cp "$2" "$1/policy.yaml"; cp "$here/tests/vclusters-crd.yaml" "$1/"
  python3 - "$here/tests" "$1" <<'PY'
import hashlib, json, sys
tests, out = sys.argv[1:3]
WHEN = "2026-12-31T10:00:00Z"
ISS, ONE, TWO = "https://id.example.test/realms/one", "0b0d7a52-3f1e-4c1c-9c55-6f7a8b9c0d1e", "11111111-2222-4333-8444-555555555555"
base = open(tests + "/kyverno/generated/example-user.yaml").read()
people, context, results = [], [], []
def label(user): return user if "." not in user else "john-doe--30f69670bba2" if user == "john.doe" else user.replace(".", "-") + "--" + hashlib.sha256(user.encode()).hexdigest()[:12]
def ns(user, kind):
    notes = {"krateo.io/tenant-username": "somebody-else" if kind == "other" else user}
    if kind in ("marked", "closed", "deleting", "conflicted"):
        notes.update({"krateo.io/tenant-account-issuer": ISS, "krateo.io/tenant-account-id": ONE})
    m = {"name": "tenant-" + label(user), "labels": {"krateo.io/tenant": "true", "krateo.io/tenant-user": user}, "annotations": notes}
    if kind == "conflicted": notes["krateo.io/tenant-account-conflict"] = "true"
    if kind == "retired": notes["krateo.io/tenant-retired"] = WHEN
    if kind == "closed": m["labels"]["identity.krateo.io/access"] = "none"
    if kind == "deleting": m.update(deletionTimestamp="2026-01-01T00:00:00Z", finalizers=["example.test/hold"])
    return {"apiVersion": "v1", "kind": "Namespace", "metadata": m}
for line in open(tests + "/kyverno-person/people.tsv"):
    if line.startswith("#") or not line.strip(): continue
    user, state, principal, strategy, account, until, ended, group, area, expected = line.rstrip("\n").split("\t")
    st = {"state": state, "principal": principal, "issuedGroups": [group]}
    if state == "Retired": st = {"state": "Blocked", "retiredAt": WHEN}
    if strategy != "-": st["strategy"] = strategy
    if account != "-": st["account"] = {"issuer": ISS, "id": {"one": ONE, "two": TWO, "quote": 'a"b'}[account]}
    if until != "-": st["credentialUntil"] = {"future": "2099-01-01T00:00:00Z", "past": "2026-01-01T00:00:00Z"}[until]
    if ended != "-": st["signInEnded"] = ended == "true"
    name = "person-" + hashlib.sha256(user.encode()).hexdigest()[:16]
    people.append({"apiVersion": "person.authn.krateo.io/v1alpha1", "kind": "Person", "metadata": {"name": name, "namespace": "people",
                   "labels": {"authn.krateo.io/username-label": label(user)}}, "spec": {"username": user}, "status": st})
    if area != "none": context.append(ns(user, area))
    r = {"isGeneratingPolicy": True, "kind": "Person", "policy": "krateo-tenant-onboarding", "resources": [name], "result": "pass"}
    if expected == "none":
        # a condition that does not match is a skip; a matching person for whom nothing is written is a pass without objects
        if state == "Retired": pass
        elif state != "Active" or principal != "human" or group != "tenants": r["result"] = "skip"
    else:
        lines = base.replace("tenant-example-user", "tenant-" + label(user)).replace("example-user", user).split("\n")
        at = next(i for i, l in enumerate(lines) if l.strip().startswith("krateo.io/tenant-username:"))
        add = [] if expected == "plain" else ["    krateo.io/tenant-account-issuer: " + ISS, "    krateo.io/tenant-account-id: " + ONE]
        if expected == "conflict": add.append("    krateo.io/tenant-account-conflict: 'true'")
        if expected == "retired":
            add = ["    krateo.io/tenant-retired: '%s'" % WHEN]
            lines = lines[:lines.index("---")] if "---" in lines else lines
        lines[at + 1:at + 1] = add
        open("%s/generated/%s.yaml" % (out, user), "w").write("\n".join(lines))
        r["generatedResource"] = "generated/%s.yaml" % user
    results.append(r)
vc = {"apiVersion": "apiextensions.k8s.io/v1", "kind": "CustomResourceDefinition", "metadata": {"name": "vclusters.composition.krateo.io"},
      "spec": {"group": "composition.krateo.io", "names": {"kind": "Vcluster", "plural": "vclusters", "singular": "vcluster", "listKind": "VclusterList"},
               "scope": "Namespaced", "versions": [{"name": "v0-2-0", "served": True, "storage": True, "schema": {"openAPIV3Schema": {"type": "object"}}}]}}
ledger = {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "trial-ledger", "namespace": "krateo-system"}, "data": {"xledger": "2026-01-01T00:00:00Z"}}
crd = {"apiVersion": "apiextensions.k8s.io/v1", "kind": "CustomResourceDefinition", "metadata": {"name": "people.person.authn.krateo.io"},
       "spec": {"group": "person.authn.krateo.io", "names": {"kind": "Person", "plural": "people", "singular": "person", "listKind": "PersonList"}, "scope": "Namespaced",
                "versions": [{"name": "v1alpha1", "served": True, "storage": True, "schema": {"openAPIV3Schema": {"type": "object", "x-kubernetes-preserve-unknown-fields": True}}}]}}
def write(f, docs): open(out + "/" + f, "w").write("\n---\n".join(json.dumps(d) for d in docs) + "\n")
open(out + "/labels", "w").write("".join("%s\t%s\n" % (p["spec"]["username"], p["metadata"]["labels"]["authn.krateo.io/username-label"]) for p in people))
write("resources.yaml", people); write("people-crd.yaml", [crd])
write("context.yaml", [{"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Context", "metadata": {"name": "context"}, "spec": {"resources": [vc, ledger] + context}}])
write("values.yaml", [{"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Values", "metadata": {"name": "values"},
                       "namespaceSelector": [{"name": "people", "labels": {"kubernetes.io/metadata.name": "people"}}]}])
write("kyverno-test.yaml", [{"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Test", "metadata": {"name": "person"}, "policies": ["policy.yaml"], "resources": ["resources.yaml"],
                             "context": "context.yaml", "crds": ["vclusters-crd.yaml", "people-crd.yaml"], "variables": "values.yaml", "results": results}])
PY
}
judge(){ # <directory>: 0 = every case as the table says
  local rc=0 user rest expected n want area
  kyverno test "$1" --detailed-results > "$1/out" 2>&1 || rc=1
  while IFS=$'\t' read -r user rest; do
    case "$user" in ''|\#*) continue;; esac
    expected="${rest##*$'\t'}"
    area="$(awk -F'\t' -v u="$user" '$1 == u {print $2}' "$1/labels")"; [ -n "$area" ] || { echo "RED $user: no label"; rc=1; continue; }
    n="$(grep -cE "/tenant-$area( |\$)|/tenant-$area/tenant-(composition-role|composition-rolebinding|default-requests|quota)( |\$)" "$1/out" || true)"
    case "$expected" in none) want=0;; retired) want=1;; *) want=5;; esac
    [ "$n" = "$want" ] || { echo "RED $user: $n objects, $want expected"; rc=1; }
  done < "$here/tests/kyverno-person/people.tsv"
  return $rc
}
build "$work/real" "$work/policy.yaml"
judge "$work/real" || { tail -120 "$work/real/out"; echo "FAIL: the Person rule"; exit 1; }
echo "ok: every case of people.tsv"
planted(){ # <name> <text that stands exactly once> <its replacement> <a user whose line must turn red>
  python3 - "$work/policy.yaml" "$work/planted-$1.yaml" "$2" "$3" <<'PY' || { echo "FAIL: the planted fault '$1' does not apply exactly once"; exit 1; }
import sys
s = open(sys.argv[1]).read()
if s.count(sys.argv[3]) != 1: sys.exit(1)
open(sys.argv[2], "w").write(s.replace(sys.argv[3], sys.argv[4]))
PY
  build "$work/$1" "$work/planted-$1.yaml"
  if judge "$work/$1" > "$work/$1.red" 2>&1; then echo "FAIL: nothing turned red with the planted fault '$1'"; exit 1; fi
  grep -q "^RED $4:" "$work/$1.red" || { cat "$work/$1.red"; echo "FAIL: '$1' turned something else red, not $4"; exit 1; }
  echo "ok: red with the planted fault '$1' ($4)"
}
planted expired-counts 'timestamp(object.status.credentialUntil) <= time.now() ? "credential-expired" :' '' xexpired
planted ended-counts 'object.status.signInEnded != false ? "sign-in-ended" :' '' xended
planted unknown-counts '!object.?status.signInEnded.hasValue() ? "sign-in-unknown" :' '!object.?status.signInEnded.hasValue() ? "" :' xendedunknown
planted any-account '&& size(variables.stamp) != 2 ? "account-not-confirmed"' '&& false ? "account-not-confirmed"' xunconfirmed
planted blocked-counts '== "Active"' '!= "Reserved"' xblocked
planted machine-counts '.orValue("") == "human"' '.orValue("") != ""' xmachine
planted retired-area-is-free ' && variables.retiredMark == "")' ')' xsamenamelater
planted retired-not-seen 'object.?status.retiredAt.orValue("") != ""' 'false' goneowner
