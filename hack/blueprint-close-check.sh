#!/usr/bin/env bash
# Is "a removed blueprint takes no new application" in force in THIS cluster? Read-only (kubectl get only); changes nothing.
#
#   hack/blueprint-close-check.sh [-n CONTROLLER_NAMESPACE] [-d CORE_PROVIDER_DEPLOYMENT] [-r RECORD_NAMESPACE] [-p MANIFEST]
#
# -p MANIFEST  also proves that it REFUSES: one server-side dry-run creation (nothing is stored) of the object in MANIFEST, an application of a
#              blueprint that is closed (removed). It must be refused with rule 72's sentence. A policy that exists and accepts it is exit 1
#              ("DOES NOT REFUSE"). The MANIFEST names
#              an existing kind of the group composition.krateo.io whose blueprint is removed; the script changes nothing else.
#
# Exit 0  the policy and its binding exist, they match CREATE of composition.krateo.io only and deny, the refusal text is rule 72's, the binding reads the
#         record namespace (or a closed namespace), and the account the policy exempts as core-provider is the one the core-provider Deployment really runs as.
# Exit 1  something is missing or differs (each is printed).
# Exit 2  the cluster could not be read (no kubectl, no access): nothing is claimed.
set -uo pipefail
ns=krateo-system; dep=""; rns=""; probe=""
while getopts "n:d:r:p:" o; do case "$o" in n) ns="$OPTARG";; d) dep="$OPTARG";; r) rns="$OPTARG";; p) probe="$OPTARG";; *) exit 2;; esac; done
command -v kubectl >/dev/null || { echo "could not read: no kubectl"; exit 2; }
command -v python3 >/dev/null || { echo "could not read: no python3"; exit 2; }
get() { kubectl get "$@" -o json 2>/dev/null; }
kubectl version --request-timeout=10s >/dev/null 2>&1 || { echo "could not read: the cluster does not answer"; exit 2; }
pol="$(get validatingadmissionpolicy.admissionregistration.k8s.io krateo-blueprint-close)" || { echo "MISSING: ValidatingAdmissionPolicy krateo-blueprint-close"; exit 1; }
bnd="$(get validatingadmissionpolicybinding.admissionregistration.k8s.io krateo-blueprint-close)" || { echo "MISSING: ValidatingAdmissionPolicyBinding krateo-blueprint-close"; exit 1; }
sa=""
if [ -n "$dep" ]; then
  sa="$(kubectl -n "$ns" get deploy "$dep" -o jsonpath='{.spec.template.spec.serviceAccountName}' 2>/dev/null)" || { echo "could not read: deployment $dep in $ns"; exit 2; }
  [ -n "$sa" ] || sa=default
fi
POL="$pol" BND="$bnd" NS="$ns" SA="$sa" RNS="$rns" python3 -I - <<'PY'
import json, os, sys
p = json.loads(os.environ["POL"]); b = json.loads(os.environ["BND"])
bad = []
s = p["spec"]
if s.get("failurePolicy") != "Fail": bad.append("failurePolicy is not Fail")
rules = s.get("matchConstraints", {}).get("resourceRules", [])
want = [{"apiGroups": ["composition.krateo.io"], "apiVersions": ["*"], "operations": ["CREATE"], "resources": ["*"]}]
got = [{k: r.get(k) for k in ("apiGroups", "apiVersions", "operations", "resources")} for r in rules]
if got != want: bad.append("the policy does not match exactly CREATE of composition.krateo.io: %s" % json.dumps(got))
if s.get("matchConstraints", {}).get("namespaceSelector") or s.get("matchConstraints", {}).get("objectSelector"): bad.append("the policy narrows its match with a selector")
if s.get("paramKind") != {"apiVersion": "v1", "kind": "ConfigMap"}: bad.append("paramKind is not ConfigMap v1")
v = s.get("validations", [])
if len(v) != 1 or not v[0].get("message", "").endswith("[rule 72]"): bad.append("the refusal is not rule 72's")
mc = " ".join(m.get("expression", "") for m in s.get("matchConditions", []))
if "^system:serviceaccount:" not in mc or "$" not in mc: bad.append("the exemption pattern is not anchored")
sp = b["spec"]
if sp.get("validationActions") != ["Deny"]: bad.append("the binding does not Deny (enforce is false: it only audits)")
pr = sp.get("paramRef", {})
if pr.get("parameterNotFoundAction") != "Allow": bad.append("parameterNotFoundAction is not Allow")
if pr.get("selector") != {}: bad.append("the binding does not read every ConfigMap of its namespace")
if os.environ["RNS"] and pr.get("namespace") != os.environ["RNS"]: bad.append("the binding reads namespace %s, not %s" % (pr.get("namespace"), os.environ["RNS"]))
if os.environ["SA"]:
    exact = "system:serviceaccount:%s:%s" % (os.environ["NS"], os.environ["SA"])
    if '"%s"' % exact not in mc: bad.append("the account core-provider runs as (%s) is not exempt: its own writes would be refused" % exact)
for m in bad: print("DIFFERS:", m)
if bad: sys.exit(1)
print("blueprint-close is in force: CREATE of composition.krateo.io is refused for a closed blueprint (rule 72); binding reads namespace %s" % pr.get("namespace"))
PY
rc=$?
[ "$rc" = 0 ] || exit "$rc"
if [ -n "$probe" ]; then
  [ -r "$probe" ] || { echo "could not read: the manifest $probe"; exit 2; }
  out="$(kubectl create --dry-run=server -f "$probe" 2>&1)"; prc=$?
  sentence="This blueprint isn't offered any more. Existing applications keep running. [rule 72]"
  if [ "$prc" != 0 ] && [[ "$out" == *"$sentence"* ]]; then echo "it refuses: a dry-run creation of the closed blueprint's application was refused with rule 72's sentence"
  elif [ "$prc" = 0 ]; then echo "DOES NOT REFUSE: the policy exists, and a dry-run creation of the closed blueprint's application was accepted (check that enforce is true and the blueprint is closed; after an uninstall and a new install, restart the API server and run this again)"; exit 1
  else echo "NOT PROVEN: the dry-run creation failed for another reason: $(head -c 300 <<<"$out")"; exit 1; fi
else echo "not proven that it refuses: only the objects were read; pass -p MANIFEST (an application of a removed blueprint) for one dry-run creation"
fi
