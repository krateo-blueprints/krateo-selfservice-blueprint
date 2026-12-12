#!/usr/bin/env bash
# Prove, against a real kube-apiserver, that the platform-owned fields (top level: vcluster,
# nameOverride, global; and under childKrateo) are REFUSED at admission by the x-kubernetes-validations (CEL) rules in chart/values.schema.json.
#
# helm-unittest cannot test this: CEL runs in the apiserver. core-provider's CRD generator is not
# available offline either, so this script wraps chart/values.schema.json the way core-provider
# does (the values schema becomes `spec`; `additionalProperties: true` becomes
# x-kubernetes-preserve-unknown-fields, `additionalProperties: false` is dropped so unknown fields
# are pruned, x-kubernetes-validations are copied as-is) into a throwaway CRD
# (selfservicekrateoprobes.example.test), then for every class-A rule:
#   - a CR setting that field is refused by `kubectl create --dry-run=server`, with the rule's
#     message (spec.vcluster twice: a control-plane image and host manifests);
# and that
#   - a CR setting only tenant-choosable fields is accepted;
#   - a CR also setting the per-deployment (class B) fields, tenantIsolation included, is
#     accepted (the template, not admission, ignores those on a platform);
#   - an unknown key at the top level and under childKrateo is pruned (the schema is closed).
# With --crd <file>, the cases run against that CRD instead of the probe: pass the CRD core-provider
# itself generates from this schema (its internal/tools/crd/generation.GenerateCRD), so the proof
# covers the real schema-to-CRD conversion, not this script's imitation of it. Without --crd, it
# proves the rules only; check the live CRD carries them with
#   kubectl get crd selfservicekrateoes.composition.krateo.io -o yaml | grep -A2 x-kubernetes-validations
#
# Usage: hack/cel-refusal-proof.sh --kubeconfig <path-to-a-kind-cluster-kubeconfig> [--crd <crd.yaml>]
# Writes only the probe CRD (deleted on exit) to a cluster whose current context is kind-*.
# Every CR is a server-side dry run: nothing else is persisted. Prints no credentials.
set -euo pipefail

KUBECONFIG_PATH=""
CRD_FILE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --kubeconfig) KUBECONFIG_PATH="${2:-}"; shift 2 ;;
    --kubeconfig=*) KUBECONFIG_PATH="${1#--kubeconfig=}"; shift ;;
    --crd) CRD_FILE="${2:-}"; shift 2 ;;
    --crd=*) CRD_FILE="${1#--crd=}"; shift ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$KUBECONFIG_PATH" ] || { echo "--kubeconfig <path> is required" >&2; exit 2; }
[ -f "$KUBECONFIG_PATH" ] || { echo "kubeconfig not found: $KUBECONFIG_PATH" >&2; exit 2; }
[ -z "$CRD_FILE" ] || [ -f "$CRD_FILE" ] || { echo "CRD file not found: $CRD_FILE" >&2; exit 2; }

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCHEMA="$ROOT/chart/values.schema.json"
K=(kubectl --kubeconfig "$KUBECONFIG_PATH")

# Safety: refuse to write anywhere but a kind cluster. Checked before ANY write.
CTX="$("${K[@]}" config current-context)"
case "$CTX" in
  kind-*) echo "context: $CTX" ;;
  *) echo "refusing: current context '$CTX' is not a kind cluster (kind-*)" >&2; exit 2 ;;
esac

WORK="$(mktemp -d)"
CRD_NAME="selfservicekrateoprobes.example.test"
cleanup() {
  "${K[@]}" delete crd "$CRD_NAME" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

# Generate the CRD and the CR cases from the schema. Class-A cases are derived from the schema's
# own rules (rule `!has(self.<f>)` on the object at <path>), so a rule added or removed there is
# picked up here; every rule must have a sample value below or generation fails.
python3 -I - "$SCHEMA" "$WORK" <<'PY'
import json, os, sys

schema_path, work = sys.argv[1], sys.argv[2]
schema = json.load(open(schema_path))

def conv(node):
    if isinstance(node, list):
        return [conv(x) for x in node]
    if not isinstance(node, dict):
        return node
    out = {}
    for k, v in node.items():
        if k == "$schema":
            continue
        if k == "additionalProperties":
            if v is True:
                out["x-kubernetes-preserve-unknown-fields"] = True
            elif v is False:
                pass
            else:
                out[k] = conv(v)
        elif k == "properties":
            out[k] = {name: conv(sub) for name, sub in v.items()}
        elif k in ("items", "not"):
            out[k] = conv(v)
        else:
            out[k] = v
    return out

spec = conv(schema)
for k in ("title",):
    spec.pop(k, None)
crd = {
    "apiVersion": "apiextensions.k8s.io/v1",
    "kind": "CustomResourceDefinition",
    "metadata": {"name": "selfservicekrateoprobes.example.test"},
    "spec": {
        "group": "example.test",
        "scope": "Namespaced",
        "names": {"kind": "SelfserviceKrateoProbe", "plural": "selfservicekrateoprobes",
                  "singular": "selfservicekrateoprobe", "listKind": "SelfserviceKrateoProbeList"},
        "versions": [{
            "name": "v1alpha1", "served": True, "storage": True,
            "schema": {"openAPIV3Schema": {
                "type": "object",
                "properties": {
                    "apiVersion": {"type": "string"},
                    "kind": {"type": "string"},
                    "metadata": {"type": "object"},
                    "spec": spec,
                },
            }},
        }],
    },
}
json.dump(crd, open(os.path.join(work, "crd.json"), "w"), indent=1)

# Sample values per platform-owned field (a list = one refusal case each): values a tenant would
# plausibly try. Deliberately no oci:// or registry/image:tag literals (preflight-refs resolves
# those against registries).
SAMPLES = {
    "vcluster": [
        {"controlPlane": {"statefulSet": {"image": {"repository": "x"}}}},
        {"experimental": {"deploy": {"host": {"manifests": "x"}}}},
    ],
    "nameOverride": "tenant-name",
    "global": {"compositionName": "other-composition"},
    "childKrateo.releaseName": "krateo",
    "childKrateo.namespace": "kube-system",
    "childKrateo.installer": {"version": "0.3.501"},
    "childKrateo.openstack": {"version": "9.9.9"},
    "childKrateo.authBasic": {"repo": "https://charts.invalid"},
    "childKrateo.operators": {"cnpg": {"repo": "https://charts.invalid"}},
    "childKrateo.exposure": {"type": "NodePort"},
    "childKrateo.nodes": {"mode": "real"},
    "childKrateo.telemetryGateway": {"enabled": True},
    "childKrateo.blueprintRollout": {"enabled": True},
    "childKrateo.snowplow": {"requests": {"cpu": "1"}},
    "childKrateo.coreProvider": {"cdcPool": {"pages": {"workers": 1}}},
    "childKrateo.serviceDesk.platform": {"baseUrl": "https://zendesk.invalid"},
    "childKrateo.ssoFederation.chart": {"version": "9.9.9"},
    "childKrateo.ssoFederation.identityChart": {"repo": "https://charts.invalid"},
    "childKrateo.ssoFederation.keystoneImage": "tenant-keystone:1",
    "childKrateo.agents.registryPull.repo": "https://charts.invalid",
    "childKrateo.agents.registryPull.username": "tenant",
    "childKrateo.agents.kagentSettle.image": "tenant-settle:1",
}

rules = []
def walk(node, path):
    for r in node.get("x-kubernetes-validations", []):
        rule = r["rule"]
        if not (rule.startswith("!has(self.") and rule.endswith(")")):
            sys.exit("unexpected rule shape at %s: %s" % (path, rule))
        field = rule[len("!has(self."):-1]
        rules.append(((path + "." + field) if path else field, r["message"]))
    for name, sub in node.get("properties", {}).items():
        walk(sub, (path + "." + name) if path else name)
walk(schema, "")

missing = [f for f, _ in rules if f not in SAMPLES]
stale = [f for f in SAMPLES if f not in dict(rules)]
if missing or stale:
    sys.exit("sample table out of sync with the schema rules: missing=%s stale=%s" % (missing, stale))

BASE = {"instanceName": "probe", "childAdmin": {"username": "probe", "password": "probe-pass"}}

def cr(name, spec):
    return {"apiVersion": "example.test/v1alpha1", "kind": "SelfserviceKrateoProbe",
            "metadata": {"name": name, "namespace": "default"}, "spec": spec}

def setpath(d, dotted, value):
    keys = dotted.split(".")
    for k in keys[:-1]:
        d = d.setdefault(k, {})
    d[keys[-1]] = value

cases = []
i = 0
for field, message in rules:
    samples = SAMPLES[field] if isinstance(SAMPLES[field], list) else [SAMPLES[field]]
    for sample in samples:
        spec = json.loads(json.dumps(BASE))
        setpath(spec, field, sample)
        fn = "refuse-%02d.json" % i
        json.dump(cr("refuse-%02d" % i, spec), open(os.path.join(work, fn), "w"))
        cases.append({"kind": "refuse", "file": fn, "field": "%s=%s" % (field, json.dumps(sample)), "message": message})
        i += 1

tenant = json.loads(json.dumps(BASE))
tenant["openstackScope"] = "full"
tenant["childAdmin"]["displayName"] = "Probe"
tenant["childKrateo"] = {
    "features": {"portal": True, "coreAgents": False, "specialistAgents": True},
    "vertexAI": {"enabled": False},
    "agents": {"enabled": True, "kagentSettle": {"enabled": False}},
    "ssoFederation": {"enabled": True, "demoUser": "probe"},
    "serviceDesk": {"enabled": True, "oauthClientId": "probe-client", "tokenRotation": True,
                    "requesterGroups": ["probe"]},
}
json.dump(cr("accept-tenant", tenant), open(os.path.join(work, "accept-tenant.json"), "w"))
cases.append({"kind": "accept", "file": "accept-tenant.json", "field": "tenant-choosable fields only"})

classb = json.loads(json.dumps(tenant))
classb["childKrateo"]["ingress"] = {"domain": "probe.invalid", "gatewayClassName": "probe-class",
                                    "clusterIssuer": "probe-issuer"}
classb["childKrateo"]["agents"].update({
    "llmGatewayUrl": "https://llm.probe.invalid/v1", "clientKey": "probe-key",
    "keySecretName": "probe-key-secret", "parentBrokerNamespace": "probe-ns", "plan": "trial",
    "registryPull": {"secretName": "probe-pull", "secretNamespace": "probe-ns", "secretKey": "token"},
})
classb["tenantIsolation"] = {"enabled": True, "allowedNamespaces": ["krateo-system"],
                             "podCIDRs": ["10.0.0.0/14"], "parentGateway": {"namespace": "krateo-system", "name": "krateo-gateway"}}
json.dump(cr("accept-classb", classb), open(os.path.join(work, "accept-classb.json"), "w"))
cases.append({"kind": "accept", "file": "accept-classb.json", "field": "tenant-choosable + per-deployment fields"})

unknown = json.loads(json.dumps(BASE))
unknown["childKrateo"] = {"probeUnknownKey": "x"}
unknown["probeUnknownKey"] = "x"
json.dump(cr("prune-unknown", unknown), open(os.path.join(work, "prune-unknown.json"), "w"))
cases.append({"kind": "prune", "file": "prune-unknown.json", "field": "probeUnknownKey (top level and under childKrateo)"})

with open(os.path.join(work, "cases.tsv"), "w") as f:
    for c in cases:
        f.write("\t".join([c["kind"], c["file"], c["field"], c.get("message", "")]) + "\n")
print("generated %d refusal cases from the %d class-A rules in the schema" % (i, len(rules)))
PY

if [ -n "$CRD_FILE" ]; then
  # Point every case at the supplied CRD (its group, first served version and kind).
  CRD_NAME="$(python3 -I - "$CRD_FILE" "$WORK" <<'PY'
import glob, json, os, sys, yaml
crd = yaml.safe_load(open(sys.argv[1]))
v = next(x for x in crd["spec"]["versions"] if x.get("served", True))
api, kind = "%s/%s" % (crd["spec"]["group"], v["name"]), crd["spec"]["names"]["kind"]
for f in glob.glob(os.path.join(sys.argv[2], "*.json")):
    if os.path.basename(f) == "crd.json":
        continue
    d = json.load(open(f)); d["apiVersion"], d["kind"] = api, kind; json.dump(d, open(f, "w"))
json.dump(crd, open(os.path.join(sys.argv[2], "crd.json"), "w"))
print(crd["metadata"]["name"])
PY
)"
  echo "using the supplied CRD $CRD_NAME ($CRD_FILE)"
fi
echo "applying CRD $CRD_NAME"
"${K[@]}" apply -f "$WORK/crd.json" >/dev/null
"${K[@]}" wait --for=condition=Established "crd/$CRD_NAME" --timeout=60s >/dev/null

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS  $1"; }
bad() {
  FAIL=$((FAIL + 1))
  echo "FAIL  $1"
  if [ -n "${2:-}" ]; then printf '      %s\n' "$2"; fi
}

while IFS=$'\t' read -r kind file field message; do
  out=""
  case "$kind" in
    refuse)
      if out="$("${K[@]}" create --dry-run=server -f "$WORK/$file" 2>&1)"; then
        bad "$field: ACCEPTED, expected refusal" "$out"
      elif grep -qF -- "$message" <<<"$out"; then
        ok "$field refused: $message"
      else
        bad "$field refused, but not with the rule's message" "$out"
      fi
      ;;
    accept)
      if out="$("${K[@]}" create --dry-run=server -f "$WORK/$file" 2>&1)"; then
        ok "accepted: $field"
      else
        bad "refused: $field" "$out"
      fi
      ;;
    prune)
      # --validate=ignore: the way a controller (not kubectl's strict field validation) creates it.
      if out="$("${K[@]}" create --dry-run=server --validate=ignore -o json -f "$WORK/$file" 2>&1)"; then
        if grep -qF -- "probeUnknownKey" <<<"$out"; then
          bad "$field kept (the schema is not closed)" ""
        else
          ok "$field pruned (the schema is closed)"
        fi
      else
        bad "$field: create failed" "$out"
      fi
      ;;
  esac
done < "$WORK/cases.tsv"

echo "passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
