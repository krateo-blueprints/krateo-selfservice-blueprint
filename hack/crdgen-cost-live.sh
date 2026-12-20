#!/usr/bin/env bash
# The CRD core-provider generates from EVERY chart's values.schema.json, offered to a real kube-apiserver, so the API server's own CEL
# cost estimator runs on it.
#
# Why. core-provider compiles a chart's values.schema.json into a CRD, and its generator turns an `if/then`, a `oneOf`, ... into CEL rules
# (x-kubernetes-validations). The API server refuses a CRD whose rules it estimates too costly ("estimated rule cost exceeds budget by factor
# of 1.9x ... try adding maxItems, maxProperties, and maxLength"): the cost of a rule grows with the size of every array, map and string in
# its path, and an unbounded one is costed at the worst case. JSON Schema, helm render and unit tests cannot see that; only the API server
# can. hack/crdgen-live.sh covers chart/ (selfservice-krateo) with CRs; this script covers every chart, for admission of the CRD itself.
#
# What it does, on a disposable kind cluster that it creates and deletes itself:
#   1. builds core-provider's generator at the pinned tag (hack/crdgen/core-provider.version; same file, same main.go as crdgen-live.sh);
#   2. for every chart directory with a Chart.yaml and a values.schema.json (not the test fixtures, see SKIP) generates the CRD exactly
#      as core-provider does and runs `kubectl apply --server-side --dry-run=server` on it: the create is validated, CEL costs included;
#   3. planted control, which must FAIL: backup-copy's generated CRD with `jobs.maxItems` removed, so its CEL rules are unbounded.
# Prints each chart, how many CEL rules the generated CRD carries, and the verdict. Exits non-zero on any chart refused.
#
# Env: KIND_NODE_IMAGE (default: Kubernetes 1.37, pinned by digest; the workflow runs 1.36 and 1.37), CORE_PROVIDER_DIR (a checkout at the
# pinned tag), CRDGEN_BIN (an already built generator), CHARTS (space separated chart dirs, default all), CRDGEN_NO_CONTROL=1 (skip the plant).
# Needs kind, kubectl, go (the version in core-provider's go.mod), git, python3 with PyYAML. Prints no credentials.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HACK="$ROOT/hack"
VERSION="$(grep -v '^[[:space:]]*#' "$HACK/crdgen/core-provider.version" | head -1 | tr -d '[:space:]')"
NODE_IMAGE="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
WORK="$(mktemp -d)"
CLUSTER="crdcost-$$"
export KUBECONFIG="$WORK/kubeconfig"
cleanup() { kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT
log() { printf '\n== %s\n' "$*"; }
die() { echo "FAIL  $*" >&2; exit 1; }
[ -n "$VERSION" ] || die "hack/crdgen/core-provider.version names no version"

if [ -n "${CRDGEN_BIN:-}" ]; then
  GEN="$CRDGEN_BIN"
else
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
  GEN="$WORK/crdgen"
fi

# SKIP: charts that exist to be refused or to exercise the blueprint contract; they are not blueprints core-provider serves.
skip() { case "$1" in fixture-*|contract-fixture-*) return 0;; esac; return 1; }

# gen NAME CHARTDIR [SCHEMA]: copy the chart (its schema replaced by SCHEMA if given), run the generator -> $WORK/NAME/crd.yaml.
gen() {
  local name="$1" src="$2" schema="${3:-}" d="$WORK/$1/chart"
  mkdir -p "$WORK/$name"
  cp -R "$src" "$d"
  [ -z "$schema" ] || cp "$schema" "$d/values.schema.json"
  sed 's/CHART_VERSION/0.0.0/' "$src/Chart.yaml" >"$d/Chart.yaml"
  "$GEN" "$d" "$WORK/$name/crd.yaml" "$WORK/$name/warnings.txt"
}
# offer NAME: server-side dry-run create of the generated CRD; the API server validates it, CEL cost estimation included.
offer() { kubectl apply --server-side --dry-run=server --force-conflicts -f "$WORK/$1/crd.yaml" 2>&1; }
rules() { python3 -I -c '
import sys, yaml
d = yaml.safe_load(open(sys.argv[1])); n = 0
def walk(x):
    global n
    if isinstance(x, dict):
        n += len(x.get("x-kubernetes-validations") or [])
        for v in x.values(): walk(v)
    elif isinstance(x, list):
        for v in x: walk(v)
walk(d); print(n)' "$WORK/$1/crd.yaml"; }

log "kind cluster ($NODE_IMAGE)"
kind create cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG" --image "$NODE_IMAGE" --wait 180s >/dev/null
kubectl version 2>/dev/null | grep -i 'server' || true

log "every chart's generated CRD, offered to the API server"
if [ -n "${CHARTS:-}" ]; then list="$CHARTS"; else list="$(cd "$ROOT" && for d in */; do d="${d%/}"; [ -f "$d/Chart.yaml" ] && [ -f "$d/values.schema.json" ] && echo "$d"; done)"; fi
fail=0 n=0
for c in $list; do
  skip "$c" && { echo "skip  $c (test fixture)"; continue; }
  n=$((n + 1))
  if ! out="$(gen "$c" "$ROOT/$c" 2>&1)"; then echo "FAIL  $c: the generator refused the chart: $out"; fail=$((fail + 1)); continue; fi
  if out="$(offer "$c")"; then echo "ok    $c ($(rules "$c") CEL rules)"; else echo "FAIL  $c ($(rules "$c") CEL rules): the API server refused the generated CRD"; echo "$out" | sed 's/^/      /'; fail=$((fail + 1)); fi
done
echo "charts: $n offered, $fail refused"
[ "$n" -gt 0 ] || die "no chart was offered; the gate would be vacuous"

if [ "${CRDGEN_NO_CONTROL:-}" != 1 ]; then
  log "planted control: backup-copy's generated CRD with jobs.maxItems removed (the API server must refuse it for CEL cost)"
  # Edited in the generated CRD, not the schema: the generator validates what it generates with the apiextensions code vendored at the
  # pinned core-provider and would refuse the plant itself; the control must reach the REAL API server's estimator.
  python3 -I - "$WORK/backup-copy/crd.yaml" "$WORK/planted/crd.yaml" <<'P'
import os, sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
n = 0
for v in d["spec"]["versions"]:
    jobs = v["schema"]["openAPIV3Schema"]["properties"]["spec"]["properties"]["jobs"]
    if "maxItems" in jobs:
        del jobs["maxItems"]; n += 1
if not n:
    sys.exit("backup-copy's generated CRD carries no jobs.maxItems: the control would prove nothing")
os.makedirs(os.path.dirname(sys.argv[2]), exist_ok=True)
yaml.safe_dump(d, open(sys.argv[2], "w"))
P
  if out="$(offer planted)"; then die "planted control was ADMITTED: the gate cannot see an unbounded CEL rule"; fi
  grep -q "estimated rule cost exceeds budget" <<<"$out" || { echo "$out"; die "planted control was refused, but not for CEL cost"; }
  echo "planted control refused by the API server $(kubectl version -o json | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["serverVersion"]["gitVersion"])'): $(grep -o 'estimated rule cost exceeds budget by factor of [0-9.]*x' <<<"$out" | head -1)"
fi

[ "$fail" -eq 0 ] || die "$fail chart(s) generate a CRD the API server refuses"
echo "PASS  every chart's generated CRD is admitted"
