#!/usr/bin/env bash
# The CRD core-provider generates from chart/values.schema.json, applied to a real kube-apiserver and fed CRs.
#
# Why. core-provider compiles values.schema.json into the composition CRD (defaults, CEL rules, junctor handling), and a
# schema can be valid JSON Schema, render and unit-test green, and still generate a CRD that refuses every CR (a
# `default` on a property a `!has(self.X)` rule forbids: defaulting runs before CEL). Only the generated CRD shows it.
#
# What it does, on a disposable kind cluster that it creates and deletes itself:
#   1. builds core-provider's own generator at the pinned tag (below) and writes the CRD for the WORKING-TREE chart;
#   2. compares that CRD with the schema (hack/check-generated-crd.py): no property, CEL rule, junctor or bound
#      dropped, no default under a forbidden property, no enforcement-losing generator warning;
#   3. applies it and sends the CRs of hack/crdgen-cases.py: tenant-shaped CRs are admitted, including a blank portal form
#      (every array [] and object {}) and a stale form that still carries a key of the ChildPlatformProfile (admitted, and
#      the key PRUNED: the composition CRD carries tenant inputs only); a key forbidden by a `!has(self.X)` rule, if one is
#      ever added, is refused with its own message;
#   4. planted controls, each of which must FAIL: a schema default under a forbidden property (the static check and
#      the API server both), and a typed junctor branch and an if/then/else (the static check).
#
# THE GENERATOR. The CRD is made by the code core-provider's CompositionDefinition reconcile runs
# (internal/controllers/compositiondefinitions/schemadefaults.go, generatedFromChart): chart.SpecSchema, then
# internal/tools/crd/generation.GenerateCRDWithWarnings (number|string normalisation + plumbing crdgen
# GenerateWithDiagnostics, the in-process transpiler that replaced the controller-gen path), then ApplyValuesDefaults
# (schema defaults replaced by values.yaml, none added). Those packages are internal/, so no other module can import
# them: hack/crdgen/main.go is copied into a checkout of core-provider at the pinned tag and built there.
#
# THE PIN. hack/crdgen/core-provider.version is the core-provider release whose generator runs. It must be the version
# the platform runs: this script compares it with the core-provider dependency of the installer chart (chart/Chart.yaml
# on the installer's main branch) and fails when they differ. To bump: set the new version in that file, run this
# script, and read any new finding as a change in the generator. CRDGEN_SKIP_PIN_CHECK=1 skips the comparison (offline).
#
# Env: KIND_NODE_IMAGE (default mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5, pinned by digest), CORE_PROVIDER_DIR (an existing checkout at the pinned tag).
# Needs kind, kubectl, go (the version in core-provider's go.mod), git, python3 with PyYAML. Prints no credentials.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HACK="$ROOT/hack"
CHART="$ROOT/chart"
VERSION="$(grep -v '^[[:space:]]*#' "$HACK/crdgen/core-provider.version" | head -1 | tr -d '[:space:]')"
NODE_IMAGE="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
WORK="$(mktemp -d)"
CLUSTER="crdgen-$$"
export KUBECONFIG="$WORK/kubeconfig"
cleanup() {
  kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
}
trap cleanup EXIT
log() { printf '\n== %s\n' "$*"; }
die() { echo "FAIL  $*" >&2; exit 1; }

[ -n "$VERSION" ] || die "hack/crdgen/core-provider.version names no version"

. "$HACK/crdgen-lib.sh"
crdgen_pin_check
crdgen_build

# gen NAME SCHEMA [VALUES]: copy the chart, put SCHEMA in as its values.schema.json (and VALUES as values.yaml), run the
# generator. Writes $WORK/NAME/crd.yaml and $WORK/NAME/warnings.txt.
gen() {
  local name="$1" schema="$2" values="${3:-}" d="$WORK/$1/chart"
  mkdir -p "$WORK/$name"
  cp -R "$CHART" "$d"
  cp "$schema" "$d/values.schema.json"
  if [ -n "$values" ]; then cp "$values" "$d/values.yaml"; fi
  sed 's/^version: CHART_VERSION$/version: 0.0.0/' "$CHART/Chart.yaml" >"$d/Chart.yaml"
  "$WORK/crdgen" "$d" "$WORK/$name/crd.yaml" "$WORK/$name/warnings.txt"
}

# static NAME SCHEMA: the CRD against the schema.
static() { python3 -I "$HACK/check-generated-crd.py" "$2" "$WORK/$1/crd.yaml" "$WORK/$1/warnings.txt"; }

# admit NAME SCHEMA: apply the CRD and send every case. Prints FAIL lines; returns non-zero on any FAIL.
admit() {
  local name="$1" schema="$2" crd="$WORK/$1/crd.yaml" dir="$WORK/$1/cases" pass=0 fail=0 kind file label message out crdname
  PROFILE_SCHEMA="$ROOT/child-platform-profile/values.schema.json" python3 -I "$HACK/crdgen-cases.py" "$schema" "$crd" "$dir" "$ROOT"/examples/tenant-krateo/*.yaml
  crdname="$(python3 -I -c 'import sys,yaml;print(yaml.safe_load(open(sys.argv[1]))["metadata"]["name"])' "$crd")"
  kubectl delete crd "$crdname" --ignore-not-found --wait=true >/dev/null
  kubectl apply -f "$crd" >/dev/null
  kubectl wait --for=condition=Established "crd/$crdname" --timeout=60s >/dev/null
  while IFS=$'\t' read -r kind file label message; do
    if [ "$kind" = pruned ]; then
      # A key the CRD does not carry: admitted (no strict field validation, as the portal's writes) and pruned from the stored object.
      if out="$(kubectl create --dry-run=server --validate=false -o json -f "$dir/$file" 2>&1)"; then
        if python3 -I -c '
import json, sys
o = json.load(sys.stdin).get("spec", {})
for k in sys.argv[1].split("."):
    if not isinstance(o, dict) or k not in o:
        sys.exit(0)
    o = o[k]
sys.exit(1)' "$message" <<<"$out"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL  $label: admitted, but spec.$message was NOT pruned"; fi
      else
        fail=$((fail + 1)); echo "FAIL  $label: refused, expected admission with the key pruned"; echo "      $out"
      fi
      continue
    fi
    if out="$(kubectl create --dry-run=server -f "$dir/$file" 2>&1)"; then
      if [ "$kind" = accept ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL  $label: ADMITTED, expected refusal"; fi
    elif [ "$kind" = refuse ]; then
      if [ -n "$message" ] && grep -qF -- "$message" <<<"$out"; then
        pass=$((pass + 1))
        case "$label" in "platform-owned "*) echo "${label#platform-owned }" >>"$dir/refused-forbidden.txt";; esac
        echo "REFUSED key=\"${label#platform-owned }\" case=\"$label\" msg=\"$(grep -F -m1 -- "$message" <<<"$out" | tr -s ' ' | cut -c1-300)\""
      else fail=$((fail + 1)); echo "FAIL  $label: refused, but not with the rule's message"; echo "      $out"; fi
    else
      fail=$((fail + 1)); echo "FAIL  $label: refused, expected admission"; echo "      $out"
    fi
  done <"$dir/cases.tsv"
  # Every `!has(self.X)` rule in the schema must have been refused by its own message: a rule the generator dropped fails here, loudly.
  local fkey fmsg nforb=0
  while IFS=$'\t' read -r fkey fmsg; do
    nforb=$((nforb + 1))
    if ! grep -qxF -- "$fkey" "$dir/refused-forbidden.txt" 2>/dev/null; then fail=$((fail + 1)); echo "FAIL  forbidden key $fkey: no refusal case was refused with the rule's own message ($fmsg)"; fi
  done <"$dir/forbidden.tsv"
  echo "forbidden keys: $nforb rule(s) in the schema, each needs a refusal with its own message"
  echo "admission: passed $pass, failed $fail"
  [ "$fail" -eq 0 ]
}

log "kind cluster ($NODE_IMAGE)"
kind create cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG" --image "$NODE_IMAGE" --wait 180s >/dev/null

SCHEMA="$CHART/values.schema.json"

log "the chart as it is: generate, compare with the schema, apply, admit"
gen real "$SCHEMA"
cat "$WORK/real/warnings.txt"
static real "$SCHEMA" || die "the generated CRD does not carry the schema"
admit real "$SCHEMA" || die "the API server's verdicts on the generated CRD are wrong"

log "datastore: new instances are etcd-only, and instances created before that keep working (update ratcheting)"
# A create is refused unless it says etcd (admit real, above, sends: no datastore, datastore sqlite, datastore etcd). What it cannot send is an
# instance that already exists: the API server now refuses to create one on sqlite, or with no datastore. So the CRD is applied once WITHOUT
# the create rule (what the previous chart's CRD allowed), the old instances are created, and the real CRD is applied over them, as a chart
# upgrade does. Then every update that follows must be judged by the real rules: a legacy sqlite instance and one that predates the field are
# updated and accepted; etcd cannot become sqlite, sqlite cannot become etcd, a datastore cannot be added to or removed from an instance.
crdname="$(python3 -I -c 'import sys,yaml;print(yaml.safe_load(open(sys.argv[1]))["metadata"]["name"])' "$WORK/real/crd.yaml")"
python3 -I - "$WORK/real/crd.yaml" "$WORK/real/crd-legacy.yaml" <<'P'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
n = 0
for v in d["spec"]["versions"]:
    spec = v["schema"]["openAPIV3Schema"]["properties"]["spec"]
    keep = [r for r in spec.get("x-kubernetes-validations", []) if not r["rule"].startswith("oldSelf.hasValue() ||")]
    n += len(spec.get("x-kubernetes-validations", [])) - len(keep)
    spec["x-kubernetes-validations"] = keep
if n != 1:
    sys.exit(f"expected to strip exactly one create rule, stripped {n}")
yaml.safe_dump(d, open(sys.argv[2], "w"))
P
# The CRD carries no default for datastore: a default would hand a store to every instance that predates the field (and name etcd for one that runs sqlite).
python3 -I - "$WORK/real/crd.yaml" <<'P'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
for v in d["spec"]["versions"]:
    ds = v["schema"]["openAPIV3Schema"]["properties"]["spec"]["properties"]["datastore"]
    if "default" in ds:
        sys.exit("FAIL  the CRD defaults datastore to " + repr(ds["default"]))
    if "enum" in ds:
        sys.exit("FAIL  the CRD still enumerates datastore: " + repr(ds["enum"]))
print("the CRD has no default and no enum on datastore")
P
ds_cr() { # name, datastore ("" = none): a CR as the legacy CRD allowed
  python3 -I - "$WORK/real/cases/case-000.json" "$1" "$2" <<'P'
import json, sys
d = json.load(open(sys.argv[1]))
d["metadata"]["name"] = sys.argv[2]
d["spec"].pop("datastore", None)
if sys.argv[3]:
    d["spec"]["datastore"] = sys.argv[3]
print(json.dumps(d))
P
}
kubectl apply -f "$WORK/real/crd-legacy.yaml" >/dev/null
kubectl wait --for=condition=Established "crd/$crdname" --timeout=60s >/dev/null
ds_cr legacy-sqlite sqlite | kubectl apply -f - >/dev/null || die "cannot create the legacy sqlite instance"
ds_cr legacy-bare "" | kubectl apply -f - >/dev/null || die "cannot create the legacy instance with no datastore"
ds_cr fresh-etcd etcd | kubectl apply -f - >/dev/null || die "cannot create the etcd instance"
kubectl apply -f "$WORK/real/crd.yaml" >/dev/null
kubectl wait --for=condition=Established "crd/$crdname" --timeout=60s >/dev/null
SCOPE='{"spec":{"openstackScope":"full"}}'
ds_ok() { # label, name, patch
  kubectl patch "$crdname" "$2" --type=merge -p "$3" >/dev/null 2>"$WORK/ds.err" || { cat "$WORK/ds.err"; die "datastore: $1 was REFUSED, expected accepted"; }
  echo "accepted: $1"
}
ds_no() { # label, name, patch, message
  if kubectl patch "$crdname" "$2" --type=merge -p "$3" >/dev/null 2>"$WORK/ds.err"; then die "datastore: $1 was ADMITTED, expected refused"; fi
  grep -qF -- "$4" "$WORK/ds.err" || { cat "$WORK/ds.err"; die "datastore: $1 was refused, but not with the rule's message"; }
  echo "refused: $1"
}
CHANGED="datastore can't be changed after creation"
ds_ok "update of an existing sqlite instance (openstackScope)" "legacy-sqlite" "$SCOPE"
ds_ok "update of an instance that predates the field" "legacy-bare" "$SCOPE"
ds_ok "update of an etcd instance" "fresh-etcd" "$SCOPE"
ds_no "etcd -> sqlite" "fresh-etcd" '{"spec":{"datastore":"sqlite"}}' "$CHANGED"
ds_no "sqlite -> etcd" "legacy-sqlite" '{"spec":{"datastore":"etcd"}}' "$CHANGED"
ds_no "no datastore -> etcd" "legacy-bare" '{"spec":{"datastore":"etcd"}}' "$CHANGED"
ds_no "datastore removed from an etcd instance" "fresh-etcd" '{"spec":{"datastore":null}}' "$CHANGED"
# The create rule, against the real CRD, by a real create (not only the dry run of the cases): sqlite and none are refused, etcd is created.
if ds_cr new-sqlite sqlite | kubectl apply -f - >/dev/null 2>"$WORK/ds.err"; then die "datastore: a NEW sqlite instance was created"; fi
grep -qF "a new instance runs on etcd" "$WORK/ds.err" || { cat "$WORK/ds.err"; die "datastore: new sqlite refused, but not with the rule's message"; }
echo "refused: create with sqlite"
if ds_cr new-bare "" | kubectl apply -f - >/dev/null 2>"$WORK/ds.err"; then die "datastore: a NEW instance with no datastore was created"; fi
grep -qF "a new instance runs on etcd" "$WORK/ds.err" || { cat "$WORK/ds.err"; die "datastore: new bare refused, but not with the rule's message"; }
echo "refused: create with no datastore"
ds_cr new-etcd etcd | kubectl apply -f - >/dev/null || die "datastore: a new etcd instance was refused"
echo "accepted: create with etcd"
kubectl delete "$crdname" --all >/dev/null
echo "datastore: sqlite create refused, etcd create accepted, existing sqlite and pre-field instances updated, store changes refused"

# childKrateo.openstackSso.enabled is set at creation: the tenant's OpenStack object is applied once and never patched, so the sign-in
# mode can't change on an existing instance, in either direction. An absent key counts as false (an instance that predates the feature).
log "openstackSso.enabled: a transition rule on the served CRD"
os_cr() { # name, mode: absent | false | true
  python3 -I - "$WORK/real/cases/case-000.json" "$1" "$2" <<'P'
import json, sys
d = json.load(open(sys.argv[1]))
d["metadata"]["name"] = sys.argv[2]
d["spec"]["datastore"] = "etcd"
ck = d["spec"].setdefault("childKrateo", {})
ck.pop("openstackSso", None)
if sys.argv[3] != "absent":
    ck["openstackSso"] = {"enabled": sys.argv[3] == "true"}
print(json.dumps(d))
P
}
OSMSG="childKrateo.openstackSso.enabled can't be changed after creation"
for m in absent false true; do
  os_cr "os-$m" "$m" | kubectl apply -f - >/dev/null || die "openstackSso: a new instance with the key $m was refused"
  echo "accepted: create with the key $m"
done
os_ok() { # label, name, patch
  kubectl patch "$crdname" "$2" --type=merge -p "$3" >/dev/null 2>"$WORK/os.err" || { cat "$WORK/os.err"; die "openstackSso: $1 was REFUSED, expected accepted"; }
  echo "accepted: $1"
}
os_no() { # label, name, patch
  if kubectl patch "$crdname" "$2" --type=merge -p "$3" >/dev/null 2>"$WORK/os.err"; then die "openstackSso: $1 was ADMITTED, expected refused"; fi
  grep -qF -- "$OSMSG" "$WORK/os.err" || { cat "$WORK/os.err"; die "openstackSso: $1 was refused, but not with the rule's message"; }
  echo "refused: $1"
}
# An ordinary upgrade of an existing tenant: an update that does not touch the key.
os_ok "update of an instance with the key on" "os-true" "$SCOPE"
os_ok "update of an instance with the key off" "os-false" "$SCOPE"
os_ok "update of an instance that predates the key" "os-absent" "$SCOPE"
# Same value written again, and an absent key written as the false it counts as.
os_ok "on written again" "os-true" '{"spec":{"childKrateo":{"openstackSso":{"enabled":true}}}}'
os_ok "off written again" "os-false" '{"spec":{"childKrateo":{"openstackSso":{"enabled":false}}}}'
os_ok "absent key written as false" "os-absent" '{"spec":{"childKrateo":{"openstackSso":{"enabled":false}}}}'
os_ok "false removed (absent counts false)" "os-false" '{"spec":{"childKrateo":{"openstackSso":null}}}'
os_no "on -> off" "os-true" '{"spec":{"childKrateo":{"openstackSso":{"enabled":false}}}}'
os_no "on -> key removed" "os-true" '{"spec":{"childKrateo":{"openstackSso":null}}}'
os_no "off -> on" "os-false" '{"spec":{"childKrateo":{"openstackSso":{"enabled":true}}}}'
os_cr os-predates absent | kubectl apply -f - >/dev/null || die "openstackSso: an instance without the key was refused"
os_no "absent -> on (an instance that predates the key)" "os-predates" '{"spec":{"childKrateo":{"openstackSso":{"enabled":true}}}}'
# After the refusals the instance still exists and can be deleted.
for m in absent false true predates; do
  kubectl delete "$crdname" "os-$m" --wait=false >/dev/null || die "openstackSso: the instance os-$m could not be deleted"
done
echo "accepted: deletion of the instances"
# The project: while sign-in is on, the effective project (the key, else the instance name) is the same before and after.
PMSG="childKrateo.openstackSso.project can't be changed after creation"
os_pr() { # name, enabled (true|false), project ("" = absent)
  python3 -I - "$WORK/real/cases/case-000.json" "$1" "$2" "$3" <<'P'
import json, sys
d = json.load(open(sys.argv[1]))
d["metadata"]["name"] = sys.argv[2]
d["spec"]["datastore"] = "etcd"
d["spec"]["instanceName"] = "inst"
o = {"enabled": sys.argv[3] == "true"}
if sys.argv[4]:
    o["project"] = sys.argv[4]
d["spec"].setdefault("childKrateo", {})["openstackSso"] = o
print(json.dumps(d))
P
}
pr_no() { # label, name, patch
  if kubectl patch "$crdname" "$2" --type=merge -p "$3" >/dev/null 2>"$WORK/os.err"; then die "openstackSso.project: $1 was ADMITTED, expected refused"; fi
  grep -qF -- "$PMSG" "$WORK/os.err" || { cat "$WORK/os.err"; die "openstackSso.project: $1 was refused, but not with the rule's message"; }
  echo "refused: $1"
}
os_pr pr-set true proj-a | kubectl apply -f - >/dev/null || die "openstackSso.project: create with a project was refused"
os_pr pr-bare true "" | kubectl apply -f - >/dev/null || die "openstackSso.project: create with no project was refused"
os_pr pr-off false proj-a | kubectl apply -f - >/dev/null || die "openstackSso.project: create off with a project was refused"
pr_no "project changed while on" "pr-set" '{"spec":{"childKrateo":{"openstackSso":{"project":"proj-b"}}}}'
pr_no "project removed while on (the instance name is another name)" "pr-set" '{"spec":{"childKrateo":{"openstackSso":{"project":null}}}}'
pr_no "no project -> another name while on" "pr-bare" '{"spec":{"childKrateo":{"openstackSso":{"project":"proj-b"}}}}'
os_ok "absent project -> the instance name, while on" "pr-bare" '{"spec":{"childKrateo":{"openstackSso":{"project":"inst"}}}}'
os_ok "the instance name -> absent, while on" "pr-bare" '{"spec":{"childKrateo":{"openstackSso":{"project":null}}}}'
os_ok "same project written again, while on" "pr-set" '{"spec":{"childKrateo":{"openstackSso":{"project":"proj-a"}}}}'
os_ok "project changed while off (nothing uses it)" "pr-off" '{"spec":{"childKrateo":{"openstackSso":{"project":"proj-b"}}}}'
os_ok "an update that does not touch the project" "pr-set" "$SCOPE"
for m in pr-set pr-bare pr-off; do kubectl delete "$crdname" "$m" --wait=false >/dev/null || die "openstackSso.project: $m could not be deleted"; done
echo "openstackSso.enabled and project: creates accepted, unchanged and absent-as-false updates accepted, both switches refused with the rule's message, deletion possible"

log "planted control 1: a schema default under a forbidden property (must fail the static check and the API server)"
# The generator takes defaults from values.yaml (a schema default with no values.yaml key is dropped), so the plant sets
# both, as a real change to the chart would.
python3 -I - "$SCHEMA" "$CHART/values.yaml" "$WORK/planted-default.json" "$WORK/planted-values.yaml" <<'P'
import json, sys, yaml
s = json.load(open(sys.argv[1]))
v = yaml.safe_load(open(sys.argv[2])) or {}
# No `!has(self.X)` rule is left in the shipped schema (the platform-owned keys moved to the ChildPlatformProfile), so the plant adds
# one, on childKrateo.vertexAI, and a default under it: the API server applies the default first, so the rule then refuses every CR.
ck = s["properties"]["childKrateo"]
ck["x-kubernetes-validations"] = (ck.get("x-kubernetes-validations") or []) + [
    {"rule": "!has(self.vertexAI)", "message": "planted: childKrateo.vertexAI is forbidden"}]
ck["properties"]["vertexAI"]["properties"]["enabled"]["default"] = False
v.setdefault("childKrateo", {}).setdefault("vertexAI", {})["enabled"] = False
print("planted a default under childKrateo.vertexAI, forbidden by a planted rule", file=sys.stderr)
json.dump(s, open(sys.argv[3], "w"))
yaml.safe_dump(v, open(sys.argv[4], "w"))
P
gen planted-default "$WORK/planted-default.json" "$WORK/planted-values.yaml"
if static planted-default "$WORK/planted-default.json" >"$WORK/pd.out" 2>&1; then
  cat "$WORK/pd.out"; die "planted control 1 was NOT caught by the static check"
fi
sed 's/^/  /' "$WORK/pd.out"
if admit planted-default "$WORK/planted-default.json" >"$WORK/pd-admit.out" 2>&1; then
  cat "$WORK/pd-admit.out"; die "planted control 1 was NOT caught by the API server"
fi
grep -E '^(FAIL|admission)' "$WORK/pd-admit.out" | awk 'NR<=5' | sed 's/^/  /'
echo "planted control 1 failed as it should"

log "planted control 2: a typed junctor branch (must fail the static check)"
python3 -I - "$SCHEMA" "$WORK/planted-junctor.json" <<'P'
import json, sys
s = json.load(open(sys.argv[1]))
def first_array(n):
    for k, c in (n.get("properties") or {}).items():
        if c.get("type") == "array":
            return n, k
        r = first_array(c)
        if r:
            return r
parent, key = first_array(s)
parent["properties"][key]["anyOf"] = [{"type": "array"}, {"type": "null"}]
print("planted a typed anyOf on " + key, file=sys.stderr)
json.dump(s, open(sys.argv[2], "w"))
P
gen planted-junctor "$WORK/planted-junctor.json"
if static planted-junctor "$WORK/planted-junctor.json" >"$WORK/pj.out" 2>&1; then
  cat "$WORK/pj.out"; die "planted control 2 was NOT caught"
fi
sed 's/^/  /' "$WORK/pj.out"
echo "planted control 2 failed as it should"

log "planted control 3: an if/then/else the generator cannot express (must fail the static check)"
python3 -I - "$SCHEMA" "$WORK/planted-ifthen.json" <<'P'
import json, sys
s = json.load(open(sys.argv[1]))
# An `if` over a nested object's property: not expressible as a CEL rule, so the generator drops the if/then/else.
def pick(n):
    for k, c in (n.get("properties") or {}).items():
        for k2, c2 in (c.get("properties") or {}).items():
            if c2.get("type") != "object":
                return n, k, k2
    for c in (n.get("properties") or {}).values():
        r = pick(c)
        if r:
            return r
node, k, first = pick(s)
node["if"] = {"properties": {k: {"properties": {first: {"const": True}}}}}
node["then"] = {"required": [k]}
print("planted an if/then over " + k + "." + first, file=sys.stderr)
json.dump(s, open(sys.argv[2], "w"))
P
gen planted-ifthen "$WORK/planted-ifthen.json"
if static planted-ifthen "$WORK/planted-ifthen.json" >"$WORK/pi.out" 2>&1; then
  cat "$WORK/pi.out"; die "planted control 3 was NOT caught"
fi
sed 's/^/  /' "$WORK/pi.out"
echo "planted control 3 failed as it should"

log "planted control 4: a CRD that lost a \`!has(self.X)\` rule the schema declares (must fail the admission cases and the forbidden-key assertion)"
# The schema keeps every rule; the CRD is generated from a copy with them removed, as if the generator had dropped them. Without the rule
# the platform-owned key is admitted, so the refusal case fails and the coverage assertion names the key.
python3 -I - "$SCHEMA" "$WORK/planted-dropped.json" <<'P'
import json, re, sys
s = json.load(open(sys.argv[1]))
n = 0
def strip(node):
    global n
    v = node.get("x-kubernetes-validations")
    if v:
        keep = [r for r in v if not re.match(r"^!has\(self\.[A-Za-z0-9_]+\)$", r.get("rule", ""))]
        n += len(v) - len(keep)
        node["x-kubernetes-validations"] = keep
    for c in (node.get("properties") or {}).values():
        if isinstance(c, dict):
            strip(c)
strip(s)
assert n > 0, "no `!has(self.X)` rule in the schema to drop: the control would be vacuous"
print(f"dropped {n} `!has` rule(s) from the CRD's schema copy", file=sys.stderr)
json.dump(s, open(sys.argv[2], "w"))
P
gen planted-dropped "$WORK/planted-dropped.json"
if admit planted-dropped "$SCHEMA" >"$WORK/pdrop.out" 2>&1; then
  cat "$WORK/pdrop.out"; die "planted control 4 was NOT caught by the admission cases"
fi
while IFS=$'\t' read -r fkey _; do
  grep -qF "FAIL  forbidden key $fkey: no refusal case was refused with the rule's own message" "$WORK/pdrop.out" \
    || { cat "$WORK/pdrop.out"; die "planted control 4 failed, but the forbidden-key assertion did not name $fkey"; }
done <"$WORK/planted-dropped/cases/forbidden.tsv"
grep -E '^FAIL  (forbidden key|platform-owned)' "$WORK/pdrop.out" | cut -c1-260 | sed 's/^/  /'
echo "planted control 4 failed as it should"

log "the ChildPlatformProfile CRD (child-platform-profile-crd) then the default CR (child-platform-profile): applied, the default CR admitted whole, invalid ones refused, and the blueprint's lookup reads it"
PROFILE_DIR="$WORK/profile-chart"
cp -R "$ROOT/child-platform-profile" "$PROFILE_DIR"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' "$PROFILE_DIR/Chart.yaml" && rm -f "$PROFILE_DIR/Chart.yaml.bak"
PROFILE_CRD_DIR="$WORK/profile-crd-chart"
cp -R "$ROOT/child-platform-profile-crd" "$PROFILE_CRD_DIR"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' "$PROFILE_CRD_DIR/Chart.yaml" && rm -f "$PROFILE_CRD_DIR/Chart.yaml.bak"
# The platform installs two charts, the CRD chart first: one chart carrying both is refused by chart-inspector (422 UnservedKind).
helm template p "$PROFILE_CRD_DIR" >"$WORK/profile-crd.yaml"
helm template p "$PROFILE_DIR" >"$WORK/profile-cr.yaml"
# The profile chart renders no CustomResourceDefinition at all (it cannot regress to carrying its own CRD), and the CRD chart renders only one.
[ "$(grep -Ec '^[[:space:]]*"?kind"?:[[:space:]]*"?CustomResourceDefinition' "$WORK/profile-cr.yaml" || true)" = 0 ] || die "child-platform-profile renders a CustomResourceDefinition"
[ "$(grep -Ec '^[[:space:]]*"?kind"?:[[:space:]]*"?CustomResourceDefinition' "$WORK/profile-crd.yaml")" = 1 ] || die "child-platform-profile-crd does not render exactly one CustomResourceDefinition"
# The CRD is not served before its chart is installed: the CR is refused until then.
kubectl get crd childplatformprofiles.selfservice.krateo.io >/dev/null 2>&1 && die "the ChildPlatformProfile CRD is already served before child-platform-profile-crd is installed"
if kubectl apply -f "$WORK/profile-cr.yaml" >/dev/null 2>"$WORK/profile-nocrd.err"; then die "the profile CR was admitted with no CRD"; fi
echo "profile CR before the CRD chart: refused ($(head -c 120 "$WORK/profile-nocrd.err" | tr '\n' ' '))"
kubectl apply -f "$WORK/profile-crd.yaml" >/dev/null
kubectl wait --for=condition=Established crd/childplatformprofiles.selfservice.krateo.io --timeout=60s >/dev/null
# The default CR is admitted and comes back with every key it was sent: the CRD prunes unknown keys silently, so a CRD that is
# missing part of the schema would lose settings without a word. Compare what the API server stored with the chart's values.
kubectl apply -f "$WORK/profile-cr.yaml" >/dev/null || die "the default ChildPlatformProfile was refused by its own CRD"
kubectl get childplatformprofile default -o json >"$WORK/profile-stored.json"
python3 -I - "$PROFILE_DIR/values.yaml" "$WORK/profile-stored.json" <<'P'
import json, sys, yaml
want = yaml.safe_load(open(sys.argv[1])); want.pop("global", None)
got = json.load(open(sys.argv[2]))["spec"]
def lost(w, g, path):
    if isinstance(w, dict):
        for k, v in w.items():
            if not isinstance(g, dict) or k not in g:
                yield path + [k]
            else:
                yield from lost(v, g[k], path + [k])
    elif isinstance(w, list) and isinstance(g, list):
        for i, v in enumerate(w):
            if i < len(g):
                yield from lost(v, g[i], path + [str(i)])
    elif w != g and not (isinstance(w, (int, float)) and isinstance(g, (int, float)) and w == g):
        yield path + [f"(sent {w!r}, stored {g!r})"]
miss = ["spec." + ".".join(p) for p in lost(want, got, [])]
if miss:
    print("FAIL  the API server stored less than the chart rendered:", *miss[:20], sep="\n  ")
    sys.exit(1)
print("the default profile is stored whole (%d top-level keys)" % len(want))
P
# Invalid profiles are refused by the CRD, each with the field it is about.
refuse_profile() { # label, python snippet editing the spec `s`, text the refusal must carry
  python3 -I - "$WORK/profile-cr.yaml" "$WORK/profile-bad.json" "$2" <<'P'
import json, sys, yaml
d = yaml.safe_load(open(sys.argv[1])); s = d["spec"]
exec(sys.argv[3])
json.dump(d, open(sys.argv[2], "w"))
P
  if out="$(kubectl apply --dry-run=server -f "$WORK/profile-bad.json" 2>&1)"; then die "profile with $1 was ADMITTED"; fi
  grep -qF -- "$3" <<<"$out" || die "profile with $1 was refused, but not about $3: $out"
  echo "refused: $1"
}
refuse_profile "childAccess.rotationDays 0" 's["childAccess"]["rotationDays"] = 0' "rotationDays"
refuse_profile "a log shipper version without v" 's["logShipper"]["compositionVersion"] = "0.1.43"' "compositionVersion"
refuse_profile "an unknown node mode" 's["childKrateo"]["nodes"]["mode"] = "Nonsense"' "mode"
refuse_profile "gated global mode Warn then Audit" 's["childKrateo"]["gatedActions"]["validationActions"] = ["Warn", "Audit"]' "validationActions"
refuse_profile "gated entry mode Warn then Audit" 's["childKrateo"]["gatedActions"]["actions"][0]["validationActions"] = ["Warn", "Audit"]' "validationActions"
refuse_profile "an unpinned settle image" 's["childKrateo"]["agents"]["kagentSettle"]["image"] = "docker.io/alpine/k8s:latest"' "latest"
# The CDC pool sizing is a map keyed by pool name. A CRD cannot carry propertyNames, so a CEL rule on the map carries the name check:
# a second well-named pool is admitted, a badly named one (upper case, underscore, 55 characters) is refused with the rule's message,
# and a pool without its memory limit is refused by `required`.
python3 -I - "$WORK/profile-cr.yaml" "$WORK/profile-pool-ok.json" <<'P'
import json, sys, yaml
d = yaml.safe_load(open(sys.argv[1])); pools = d["spec"]["childKrateo"]["coreProvider"]["cdcPool"]
pools["observability"] = {"workers": 4, "requests": {"memory": "256Mi"}, "limits": {"memory": "512Mi"}}
json.dump(d, open(sys.argv[2], "w"))
P
kubectl apply --dry-run=server -f "$WORK/profile-pool-ok.json" >/dev/null || die "a profile with a second, well-named CDC pool was refused"
echo "admitted: a second CDC pool named observability"
# `pages` is required: the parent installer always puts its page definitions in that pool, and without a sizing override it falls
# back to core-provider's default. The CRD carries it as `required: [pages]` on the map (propertyNames does not survive crdgen).
refuse_profile "a cdcPool with no pages pool" 'p = s["childKrateo"]["coreProvider"]["cdcPool"]; p["observability"] = {"workers": 4, "requests": {"memory": "256Mi"}, "limits": {"memory": "512Mi"}}; del p["pages"]' "pages"
refuse_profile "a CDC pool named Bad_Name" 'p = s["childKrateo"]["coreProvider"]["cdcPool"]; p["Bad_Name"] = dict(p["pages"])' "CDC pool name"
refuse_profile "a 55-character CDC pool name" 'p = s["childKrateo"]["coreProvider"]["cdcPool"]; p["a" * 55] = dict(p["pages"])' "CDC pool name"
refuse_profile "a CDC pool with no memory limit" 'p = s["childKrateo"]["coreProvider"]["cdcPool"]; p["observability"] = {"workers": 4, "requests": {"memory": "256Mi"}, "limits": {}}' "memory"

# The blueprint reads it: with the profile in the cluster, `helm template --dry-run=server` (lookups answered by the API server)
# renders the chart; with it deleted the same render fails with the profile message. Every other lookup is empty here, as on a
# cluster with no platform ConfigMaps. The API server only answers the lookup: nothing is created.
# Some helm versions also map the rendered kinds against the cluster, so the Vcluster kind (core-provider generates it from loft's
# chart on a real platform) is served by a permissive stand-in CRD here.
kubectl apply -f - >/dev/null <<'CRD'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: vclusters.composition.krateo.io}
spec:
  group: composition.krateo.io
  scope: Namespaced
  names: {kind: Vcluster, listKind: VclusterList, plural: vclusters, singular: vcluster}
  versions:
    - name: v0-37-9
      served: true
      storage: true
      schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}
CRD
kubectl wait --for=condition=Established crd/vclusters.composition.krateo.io --timeout=60s >/dev/null
CHART_COPY="$WORK/blueprint-chart"
cp -R "$CHART" "$CHART_COPY"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' "$CHART_COPY/Chart.yaml" && rm -f "$CHART_COPY/Chart.yaml.bak"
ARGS=(--set instanceName=acme --set childAdmin.username=a --set childAdmin.password=render-only)
if helm template acme "$CHART_COPY" "${ARGS[@]}" --dry-run=server -s templates/vcluster.yaml >"$WORK/live-render.yaml" 2>"$WORK/live-render.err"; then
  grep -q '^kind: Vcluster' "$WORK/live-render.yaml" || die "the live render produced no Vcluster"
  echo "live lookup: the blueprint renders from the stored profile"
else
  cat "$WORK/live-render.err"; die "the blueprint did not render against the cluster that holds the profile"
fi
kubectl delete childplatformprofile default >/dev/null
if helm template acme "$CHART_COPY" "${ARGS[@]}" --dry-run=server -s templates/vcluster.yaml >/dev/null 2>"$WORK/live-render-absent.err"; then
  die "the blueprint rendered with no ChildPlatformProfile in the cluster"
fi
grep -qF 'the ChildPlatformProfile named "default"' "$WORK/live-render-absent.err" || { cat "$WORK/live-render-absent.err"; die "no profile: the render failed, but not with the profile message"; }
echo "live lookup: with the profile deleted the render fails and names it"

log "the release image gate's cluster inputs (chart/ci): applied as the gate applies them, one platform reaches every image the chart can emit"
bash "$ROOT/hack/gen-chart-ci.sh" --check || die "chart/ci is not what the child-platform-profile chart generates"
for f in "$ROOT"/chart/ci/crds/*.yaml; do kubectl apply -f "$f" >/dev/null || die "cannot apply $f"; done
kubectl wait --for=condition=Established crd --all --timeout=120s >/dev/null || die "a chart/ci CRD is not Established"
kubectl apply -f "$ROOT/chart/ci/profile-objects.yaml" >/dev/null || die "cannot apply chart/ci/profile-objects.yaml"
gate_render() { # out [extra helm args]
  local out="$1"; shift
  helm template verify "$CHART_COPY" --dry-run=server -f "$ROOT/chart/ci/render-values.yaml" "$@" >"$out" 2>"$out.err" || { cat "$out.err"; die "the gate's render failed: $out"; }
}
gate_render "$WORK/ci-world.yaml"
python3 -I "$HACK/image-refs.py" rendered "$WORK/ci-world.yaml" >"$WORK/ci-world.refs"
python3 -I "$HACK/image-refs.py" possible >"$WORK/possible.refs"
echo "image refs the chart can emit:"; sed 's/^/  /' "$WORK/possible.refs"
echo "image refs the gate's render emits:"; sed 's/^/  /' "$WORK/ci-world.refs"
diff -u "$WORK/possible.refs" "$WORK/ci-world.refs" || die "the one platform in chart/ci does not reach every image the chart can emit"
# Where each ref comes from, and what each platform switch changes (the render-diff evidence for the union answer).
for ref in $(cat "$WORK/ci-world.refs"); do echo "  $(grep -cF -- "$ref" "$WORK/ci-world.yaml") occurrence(s) of $ref"; done
# World 2: the platform without etcd snapshots. The etcd snapshot Job's image leaves the render; that ref is still reached through the settle CronJob.
kubectl -n krateo-system patch configmap selfservice-platform --type=json -p '[{"op":"remove","path":"/data/etcd-snapshot-class"}]' >/dev/null
gate_render "$WORK/no-snap-world.yaml"
echo "without etcd-snapshot-class: $(grep -c 'kind: CronJob' "$WORK/ci-world.yaml") -> $(grep -c 'kind: CronJob' "$WORK/no-snap-world.yaml") CronJobs"
python3 -I "$HACK/image-refs.py" rendered "$WORK/no-snap-world.yaml" | diff -q - "$WORK/ci-world.refs" >/dev/null && echo "  the set of refs is unchanged (the settle CronJob carries the same ref)"
# World 3: no platform ConfigMap (a standalone install). Not every profile switch holds there: the telemetry gateway needs the platform key
# telemetry-gateway-dns-ip, so the same profile does NOT render without the ConfigMap. That is a coupling between the profile and the platform
# ConfigMap, not a second set of images.
kubectl -n krateo-system delete configmap selfservice-platform >/dev/null
# renderPreview: with no ConfigMap the platform keys os-interface and underlay-mtu (required while SSO federation is on) take the render-only stand-ins; the stored profile still wins.
SA=(--set renderPreview=true --set childKrateo.ingress.domain=ci.example.test --set childKrateo.ingress.clusterIssuer=ci-issuer --set childKrateo.agents.llmGatewayUrl=https://llm.ci.example.test/v1)
if helm template verify "$CHART_COPY" --dry-run=server -f "$ROOT/chart/ci/render-values.yaml" "${SA[@]}" >/dev/null 2>"$WORK/standalone-tg.err"; then
  die "the profile with the telemetry gateway on rendered without the platform ConfigMap"
fi
grep -q "telemetry-gateway-dns-ip" "$WORK/standalone-tg.err" || die "standalone with the telemetry gateway on failed, but not about telemetry-gateway-dns-ip"
echo "standalone, profile as in chart/ci: refused (telemetry gateway needs the platform ConfigMap key telemetry-gateway-dns-ip)"
kubectl patch childplatformprofile default --type=merge -p '{"spec":{"childKrateo":{"telemetryGateway":{"enabled":false}}}}' >/dev/null
gate_render "$WORK/standalone-world.yaml" "${SA[@]}"
echo "standalone with the telemetry gateway off, refs:"; python3 -I "$HACK/image-refs.py" rendered "$WORK/standalone-world.yaml" | sed 's/^/  /'
python3 -I "$HACK/image-refs.py" rendered "$WORK/standalone-world.yaml" | diff -q - "$WORK/ci-world.refs" >/dev/null || die "the standalone world reaches a different set of image refs"
echo "  the same set of refs as the platform world"

echo
echo "crdgen-live: OK (generator core-provider $VERSION)"
