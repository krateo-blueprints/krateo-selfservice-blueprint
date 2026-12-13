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
#   3. applies it and sends the CRs of hack/crdgen-cases.py: tenant-shaped CRs are admitted, every platform-owned key
#      (all `!has(self.X)` rules, found in the schema) is refused with its own message;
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
# Env: KIND_NODE_IMAGE (default kindest/node:v1.36.4), CORE_PROVIDER_DIR (an existing checkout at the pinned tag).
# Needs kind, kubectl, go (the version in core-provider's go.mod), git, python3 with PyYAML. Prints no credentials.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HACK="$ROOT/hack"
CHART="$ROOT/chart"
VERSION="$(grep -v '^[[:space:]]*#' "$HACK/crdgen/core-provider.version" | head -1 | tr -d '[:space:]')"
NODE_IMAGE="${KIND_NODE_IMAGE:-kindest/node:v1.36.4}"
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

log "pin: core-provider $VERSION"
if [ "${CRDGEN_SKIP_PIN_CHECK:-}" = 1 ]; then
  echo "skipped (CRDGEN_SKIP_PIN_CHECK=1)"
elif installer="$(curl -fsS --retry 3 https://raw.githubusercontent.com/krateo-platformops/installer/main/chart/Chart.yaml)"; then
  deployed="$(python3 -I -c '
import sys, yaml
d = yaml.safe_load(sys.stdin)
print(next((x["version"] for x in d.get("dependencies", []) if x["name"] == "core-provider"), ""))' <<<"$installer")"
  [ -n "$deployed" ] || die "the installer chart declares no core-provider dependency; the pin guard needs updating"
  [ "$deployed" = "$VERSION" ] || die "hack/crdgen/core-provider.version is $VERSION but the installer chart pins core-provider $deployed: set the file to $deployed (the generator must be the one the platform runs)"
  echo "matches the installer chart's core-provider dependency"
else
  die "cannot read the installer chart to check the pin (set CRDGEN_SKIP_PIN_CHECK=1 to skip)"
fi

log "building core-provider's generator at $VERSION"
CP="${CORE_PROVIDER_DIR:-$WORK/core-provider}"
if [ -z "${CORE_PROVIDER_DIR:-}" ]; then
  git clone -q --depth 1 --branch "$VERSION" https://github.com/krateo-platformops/core-provider.git "$CP"
fi
[ "$(git -C "$CP" describe --tags --exact-match 2>/dev/null)" = "$VERSION" ] || die "$CP is not at tag $VERSION"
MOD="$CP/go/core-provider"
mkdir -p "$MOD/hack/blueprintcrd"
cp "$HACK/crdgen/main.go" "$MOD/hack/blueprintcrd/main.go"
(cd "$MOD" && go build -o "$WORK/crdgen" ./hack/blueprintcrd)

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
  python3 -I "$HACK/crdgen-cases.py" "$schema" "$crd" "$dir" "$ROOT"/examples/tenant-krateo/*.yaml
  crdname="$(python3 -I -c 'import sys,yaml;print(yaml.safe_load(open(sys.argv[1]))["metadata"]["name"])' "$crd")"
  kubectl delete crd "$crdname" --ignore-not-found --wait=true >/dev/null
  kubectl apply -f "$crd" >/dev/null
  kubectl wait --for=condition=Established "crd/$crdname" --timeout=60s >/dev/null
  while IFS=$'\t' read -r kind file label message; do
    if out="$(kubectl create --dry-run=server -f "$dir/$file" 2>&1)"; then
      if [ "$kind" = accept ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL  $label: ADMITTED, expected refusal"; fi
    elif [ "$kind" = refuse ]; then
      if grep -qF -- "$message" <<<"$out"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL  $label: refused, but not with the rule's message"; echo "      $out"; fi
    else
      fail=$((fail + 1)); echo "FAIL  $label: refused, expected admission"; echo "      $out"
    fi
  done <"$dir/cases.tsv"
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

log "planted control 1: a schema default under a forbidden property (must fail the static check and the API server)"
# The generator takes defaults from values.yaml (a schema default with no values.yaml key is dropped), so the plant sets
# both, as a real change to the chart would.
python3 -I - "$SCHEMA" "$CHART/values.yaml" "$WORK/planted-default.json" "$WORK/planted-values.yaml" <<'P'
import json, re, sys, yaml
s = json.load(open(sys.argv[1]))
v = yaml.safe_load(open(sys.argv[2])) or {}
def forbidden(n, path):
    for r in n.get("x-kubernetes-validations", []) or []:
        m = re.match(r"^\s*!has\(self\.(\w+)\)\s*$", r.get("rule", ""))
        if m and path and n["properties"][m.group(1)].get("properties"):
            return path + [m.group(1)]
    for k, c in (n.get("properties") or {}).items():
        r = forbidden(c, path + [k])
        if r:
            return r
p = forbidden(s, [])
node = s
for k in p:
    node = node["properties"][k]
name, leaf = next((k, c) for k, c in node["properties"].items() if c.get("type") != "object")
val = True if leaf.get("type") == "boolean" else (leaf.get("enum") or ["probe"])[0]
leaf["default"] = val
d = v
for k in p:
    d = d.setdefault(k, {})
d[name] = val
print("planted a default under " + ".".join(p) + "." + name, file=sys.stderr)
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
grep -E '^(FAIL|admission)' "$WORK/pd-admit.out" | head -5 | sed 's/^/  /'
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

echo
echo "crdgen-live: OK (generator core-provider $VERSION)"
