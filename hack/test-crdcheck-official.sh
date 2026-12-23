#!/usr/bin/env bash
# Self-test of hack/crdcheck-official.sh with a stubbed docker (no docker needed): the real run is in CI only.
# The stub behaves like crdcheck on what it is given: a chart file that is not there exits 2; the planted chart (backup-copy without
# jobs.maxItems) exits 1 unless the mode is "blind"; every other chart exits as the mode says. It also checks that the packaged chart
# carries a real version, never CHART_VERSION, and that the CompositionDefinition is passed.
set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/docker" <<'S'
#!/usr/bin/env bash
# docker run --rm -v DIR:/w:ro IMAGE crdcheck --chart /w/X [--definition /w/Y] --output json
# Behaves like crdcheck as the image's own user (UID 65532): it prints the JSON result on stdout and exits as crdcheck does. The JSON texts
# are the tool's: "error" is "reading chart: stat ...: permission denied" (exit 2: an input error, by crdcheck.go) or "...: no such file or directory" (exit 2), or
# the API server's CEL cost refusal (exit 1).
mount="" chart="" def=""
while [ $# -gt 0 ]; do case "$1" in -v) mount="${2%%:*}"; shift;; --chart) chart="${2#/w/}"; shift;; --definition) def="${2#/w/}"; shift;; esac; shift; done
out() { printf '{\n  "coreProviderVersion": "2.13.186",\n  "error": "%s"\n}\n' "$1"; }
cost='spec.versions[0].schema.openAPIV3Schema.properties[spec].properties[jobs].x-kubernetes-validations[0].rule: Forbidden: estimated rule cost exceeds budget by factor of 1.9x (try simplifying the rule, or adding maxItems, maxProperties, and maxLength where arrays, maps, and strings are used)'
denied() { out "reading chart: stat /w/$1: permission denied"; exit 2; }
# the image's user is neither the owner nor in the group: the directory and the file need the "other" read bit
python3 -I - "$mount" "$mount/$chart" <<'P' || { [ -f "$mount/$chart" ] && denied "$chart"; }
import os, stat, sys
d = os.stat(sys.argv[1]).st_mode
if not (d & stat.S_IROTH and d & stat.S_IXOTH): sys.exit(1)
if os.path.exists(sys.argv[2]) and not os.stat(sys.argv[2]).st_mode & stat.S_IROTH: sys.exit(1)
P
[ "$STUB_MODE" = unreadable ] && denied "$chart"
[ -f "$mount/$chart" ] || { out "reading chart: stat /w/$chart: no such file or directory"; exit 2; }
if tar -xzOf "$mount/$chart" --wildcards '*/Chart.yaml' | grep -q CHART_VERSION; then out "CHART_VERSION left in the package"; exit 2; fi
case "$chart" in planted.tgz)
  case "$STUB_MODE" in blind) echo '{"coreProviderVersion":"2.13.186","crd":"x"}'; exit 0;; unreadable-planted) denied "$chart";; wrong-reason) out "getting spec schema: something else"; exit 1;; *) out "$cost"; exit 1;; esac;; esac
[ -n "$def" ] && [ ! -f "$mount/$def" ] && { out "reading definition: no such file"; exit 2; }
case "$STUB_MODE" in good|blind|unreadable-planted|wrong-reason) echo '{"coreProviderVersion":"2.13.186","crd":"x"}'; exit 0;; refuse) out "$cost"; exit 1;; usage) out "deriving GVK from chart: no values.schema.json"; exit 2;; esac
S
chmod +x "$tmp/docker"
fails=0
run() { # mode, want (0 pass / 1 fail), a text the output must carry (the reason), a text it must not
  STUB_MODE="$1" CRDCHECK_DOCKER="$tmp/docker" bash "$here/crdcheck-official.sh" > "$tmp/out" 2>&1; rc=$?
  if { [ "$2" = 0 ] && [ "$rc" -eq 0 ]; } || { [ "$2" = 1 ] && [ "$rc" -ne 0 ]; } && { [ -z "${3:-}" ] || grep -q "$3" "$tmp/out"; } && { [ -z "${4:-}" ] || ! grep -q "$4" "$tmp/out"; }; then echo "ok: mode $1 -> exit $rc"; else echo "FAIL: mode $1 -> exit $rc"; sed 's/^/   /' "$tmp/out" | tail -8; fails=$((fails+1)); fi
}
run good 0 'PASS'
run refuse 1 'would be refused' 'could not be read'      # a chart whose CRD would be refused fails the step
run usage 1 'usage or input error'       # exit 2 on a real chart is not valid either
run blind 1       # the planted control exiting 0 means the check is blind: fail
run unreadable 1 'could not be read' 'would be refused'  # an unreadable package exits 1 like a refused CRD: it must fail and must say so
run unreadable-planted 1 'proves nothing'   # the planted control exiting 1 because its package could not be read proves nothing: fail
run wrong-reason 1 'not for CEL cost'         # the planted control refused for another reason than the CEL cost: fail
grep -q 'could not be read' "$tmp/out" || true
# the list: every chart but the fixtures, so a real run covers many charts (the stub passes them all)
STUB_MODE=good CRDCHECK_DOCKER="$tmp/docker" bash "$here/crdcheck-official.sh" > "$tmp/out" 2>&1
n=$(grep -c '^ok  ' "$tmp/out"); if [ "$n" -ge 20 ] && ! grep -q 'fixture' "$tmp/out"; then echo "ok: $n charts checked, no fixture"; else echo "FAIL: $n charts checked or a fixture listed"; fails=$((fails+1)); fi
# a new chart with no schema and no exception fails; named in no-schema.txt it is skipped; an empty tree is vacuous
root="$tmp/root"; mkdir -p "$root/hack/crdgen" "$root/newchart"; cp "$here/crdgen/crdcheck.image" "$root/hack/crdgen/"
cp -R "$here/../backup-copy" "$root/backup-copy"; printf 'apiVersion: v2\nname: newchart\nversion: CHART_VERSION\n' > "$root/newchart/Chart.yaml"
CRDCHECK_ROOT="$root" STUB_MODE=good CRDCHECK_DOCKER="$tmp/docker" bash "$here/crdcheck-official.sh" > "$tmp/out" 2>&1; rc=$?
if [ "$rc" -ne 0 ] && grep -q "newchart has a Chart.yaml and no values.schema.json" "$tmp/out"; then echo "ok: an unlisted chart without a schema fails"; else echo "FAIL: unlisted chart rc=$rc"; fails=$((fails+1)); fi
echo "newchart  no schema yet" > "$root/hack/crdgen/no-schema.txt"
CRDCHECK_ROOT="$root" STUB_MODE=good CRDCHECK_DOCKER="$tmp/docker" bash "$here/crdcheck-official.sh" > "$tmp/out" 2>&1; rc=$?
if [ "$rc" -eq 0 ] && grep -q "skip  newchart" "$tmp/out"; then echo "ok: a named exception is skipped"; else echo "FAIL: exception rc=$rc"; fails=$((fails+1)); fi
rm -rf "$root/backup-copy" "$root/newchart"
CRDCHECK_ROOT="$root" STUB_MODE=good CRDCHECK_NO_CONTROL=1 CRDCHECK_DOCKER="$tmp/docker" bash "$here/crdcheck-official.sh" > "$tmp/out" 2>&1; rc=$?
if [ "$rc" -ne 0 ] && grep -q "vacuous" "$tmp/out"; then echo "ok: an empty list fails"; else echo "FAIL: empty list rc=$rc"; fails=$((fails+1)); fi
[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
