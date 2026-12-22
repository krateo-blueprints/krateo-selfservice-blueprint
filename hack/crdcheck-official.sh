#!/usr/bin/env bash
# The official core-provider `crdcheck` over every chart of this repository (the installer makes a CompositionDefinition for each component it pins).
#
# Which charts. The installer makes a CompositionDefinition for EVERY component it pins, so core-provider generates a CRD from every chart here
# except the test fixtures. The list is taken the way hack/crdgen-cost-live.sh takes it, one source: every top-level directory with a Chart.yaml and
# a values.schema.json, minus fixture-* and contract-fixture-* (not blueprints core-provider serves). A directory with a Chart.yaml and NO
# values.schema.json is in neither the list nor the checks: it must be named in hack/crdgen/no-schema.txt with a reason, or the job fails, so a
# new chart is never forgotten. A chart that has a compositiondefinition.yaml of its own (chart/, selfservice-krateo) is checked with it
# (--definition). An empty list fails.
#
# How. Each chart is packaged with a real version (CHART_VERSION replaced, as the release does), then
#   docker run --rm -v WORK:/w:ro IMAGE crdcheck --chart /w/<chart>.tgz [--definition /w/<name>.definition.yaml] --output json
# Exit 0 = the CRD would be accepted, 1 = it would be refused, 2 = usage error (chart unreadable, no values.schema.json). Anything but 0 fails here:
# a missing or unreadable chart is never valid.
#
# Planted controls, which must FAIL, so the step cannot go blind:
#   1. backup-copy packaged with jobs.maxItems removed from its values.schema.json: its CEL rules are unbounded and the CRD is refused (exit 1);
#   2. a chart path that does not exist: exit 2, which must fail too.
# What this does not replace: hack/crdgen-live.sh (CR admission cases against a real kube-apiserver) and hack/crdgen-cost-live.sh (the same CRDs
# offered to the real API server of Kubernetes 1.36 and 1.37, whose estimators may differ from the one vendored in the image).
#
# Env: CRDCHECK_IMAGE (default: hack/crdgen/crdcheck.image), CRDCHECK_DOCKER (the docker command, default docker; the self-test stubs it).
# Needs docker, helm, python3. Prints no credentials.
set -euo pipefail
ROOT="${CRDCHECK_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
IMAGE="${CRDCHECK_IMAGE:-$(grep -v '^[[:space:]]*#' "$ROOT/hack/crdgen/crdcheck.image" | head -1 | tr -d '[:space:]')}"
DOCKER="${CRDCHECK_DOCKER:-docker}"
VERSION_STAMP="${CRDCHECK_CHART_VERSION:-0.0.0}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
die() { echo "FAIL  $*" >&2; exit 1; }
[ -n "$IMAGE" ] || die "no crdcheck image"

# check TGZ [DEFINITION]: runs crdcheck, prints its output, returns its exit code.
check() {
  local args=(crdcheck --chart "/w/$1" --output json)
  [ -z "${2:-}" ] || args+=(--definition "/w/$2")
  "$DOCKER" run --rm -v "$WORK:/w:ro" "$IMAGE" "${args[@]}"
}
# pack NAME DIR [SCHEMA]: package DIR with a real version (and SCHEMA as its values.schema.json when given) into $WORK/NAME.tgz.
pack() {
  local name="$1" src="$2" schema="${3:-}" d="$WORK/src-$1"
  rm -rf "$d"; mkdir -p "$d"; cp -R "$src" "$d/$name"
  [ -z "$schema" ] || cp "$schema" "$d/$name/values.schema.json"
  sed "s/CHART_VERSION/$VERSION_STAMP/g" "$src/Chart.yaml" > "$d/$name/Chart.yaml"
  helm package "$d/$name" --destination "$WORK" >/dev/null
  # helm names the file <chart name>-<version>.tgz; give it a stable name
  mv "$WORK/$(sed -n 's/^name:[[:space:]]*//p' "$d/$name/Chart.yaml" | head -1 | tr -d "\"'")-$VERSION_STAMP.tgz" "$WORK/$name.tgz"
}

list=()
for d in "$ROOT"/*/; do
  d="${d%/}"; n="$(basename "$d")"
  [ -f "$d/Chart.yaml" ] || continue
  case "$n" in fixture-*|contract-fixture-*) continue;; esac
  if [ -f "$d/values.schema.json" ]; then list+=("$n")
  elif grep -v '^[[:space:]]*#' "$ROOT/hack/crdgen/no-schema.txt" 2>/dev/null | awk '{print $1}' | grep -qx "$n"; then echo "skip  $n (named in hack/crdgen/no-schema.txt)"
  else die "$n has a Chart.yaml and no values.schema.json, and is not named in hack/crdgen/no-schema.txt: add it there with the reason, or give it a schema"
  fi
done
[ "${#list[@]}" -gt 0 ] || die "no chart to check: the check would be vacuous"
echo "image: $IMAGE"
echo "charts: ${list[*]}"

fail=0
for c in "${list[@]}"; do
  pack "$c" "$ROOT/$c"
  def=""
  if [ -f "$ROOT/$c/compositiondefinition.yaml" ]; then
    def="$c.definition.yaml"; sed "s/CHART_VERSION/$VERSION_STAMP/g" "$ROOT/$c/compositiondefinition.yaml" > "$WORK/$def"
  fi
  set +e; out="$(check "$c.tgz" "$def" 2>&1)"; rc=$?; set -e
  case "$rc" in
    0) echo "ok    $c";;
    1) echo "FAIL  $c: the CRD would be refused"; echo "$out" | sed 's/^/      /'; fail=$((fail + 1));;
    *) echo "FAIL  $c: crdcheck exited $rc (usage or input error), which is not valid"; echo "$out" | sed 's/^/      /'; fail=$((fail + 1));;
  esac
done

if [ "${CRDCHECK_NO_CONTROL:-}" != 1 ]; then
  echo "== planted control 1: backup-copy without jobs.maxItems (must exit 1)"
  python3 -I - "$ROOT/backup-copy/values.schema.json" "$WORK/planted-schema.json" <<'P'
import json, sys
s = json.load(open(sys.argv[1]))
n = 0
def walk(x, key=None):
    global n
    if isinstance(x, dict):
        if key == "jobs" and "maxItems" in x:
            del x["maxItems"]; n += 1
        for k, v in x.items(): walk(v, k)
    elif isinstance(x, list):
        for v in x: walk(v)
walk(s)
if not n:
    sys.exit("backup-copy's schema has no jobs.maxItems: the control would prove nothing")
json.dump(s, open(sys.argv[2], "w"))
P
  pack planted "$ROOT/backup-copy" "$WORK/planted-schema.json"
  set +e; out="$(check planted.tgz 2>&1)"; rc=$?; set -e
  [ "$rc" -eq 1 ] || { echo "$out"; die "planted control exited $rc, not 1: the check cannot see an unbounded CEL rule"; }
  echo "planted control refused (exit 1)"
  echo "== planted control 2: a chart that does not exist (must exit 2, and must count as a failure)"
  set +e; out="$(check does-not-exist.tgz 2>&1)"; rc=$?; set -e
  [ "$rc" -eq 2 ] || { echo "$out"; die "a missing chart exited $rc, not 2"; }
  echo "missing chart: exit 2, not valid"
fi

[ "$fail" -eq 0 ] || die "$fail chart(s) would generate a CRD that is refused"
echo "PASS  every chart's CRD would be accepted"
